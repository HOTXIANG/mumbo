//! Shared protocol types, hierarchical channel tree logic, and C ABI boundary
//! for Mumbo native desktop clients (Linux GTK4/libadwaita and Windows WinUI 3).

use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

pub mod attachments;
pub mod audio_mix;
pub mod channel_switch;
pub mod credentials;
pub mod mcp;
pub mod mcp_http;
pub mod mentions;
pub mod model_registry;
pub mod preset_v2;
pub mod recovery;
pub mod update;
pub mod vad;

pub use attachments::*;
pub use audio_mix::{
    clamp_speaker_volume, is_mixer_identity, mix_track_name_for, validate_speaker_identity,
    validate_speaker_preferences, AudioMixPreferences, AudioMixPreferencesUpdate, AudioMixReason,
    AudioMixSyncState, AudioMixValidationError, DownlinkAudioMode, ServerCapabilities,
    SpeakerMixPreference, TokenAudioMixConfig, DEFAULT_AUDIO_MIX_CHANNELS,
    DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ, DEFAULT_MIXER_IDENTITY, DEFAULT_SPEAKER_VOLUME,
    MAX_SPEAKER_IDENTITY_BYTES, MAX_SPEAKER_PREFERENCES, MAX_SPEAKER_VOLUME, MIN_SPEAKER_VOLUME,
    MIX_TRACK_NAME_PREFIX,
};
pub use mentions::*;
pub use model_registry::{
    constant_time_eq, is_valid_https_mirror_url, is_valid_model_family, is_valid_model_id,
    is_valid_semver, is_valid_sha256_hex, parse_and_validate_manifest_json, sha256_bytes,
    sha256_hex, validate_manifest, validate_model_entry, verify_sha256_file, verify_sha256_hex,
    DownloadProgress, ModelByteFetcher, ModelCapabilities, ModelEntry, ModelFormat, ModelManifest,
    ModelRegistry, ModelRegistryError, ModelRuntime, ModelState, ModelStatus, ModelTier, Sha256,
};
pub use preset_v2::*;
pub use update::{
    compare_semver, evaluate_update, is_valid_update_filename,
    parse_and_validate_update_manifest_json, parse_semver, resolve_manifest_url, select_artifact,
    validate_update_manifest, verify_artifact_bytes, verify_artifact_file, SemVer, UpdateArch,
    UpdateArtifact, UpdateChannel, UpdateCheckOutcome, UpdateCheckResult, UpdateFormat,
    UpdateInstallMode, UpdateManifest, UpdateManifestError, UpdatePlatform, MAX_RELEASE_NOTES_LEN,
    MAX_UPDATE_ARTIFACTS, MAX_UPDATE_ARTIFACT_BYTES, MAX_UPDATE_MIRROR_URLS,
    UPDATE_MANIFEST_SCHEMA_VERSION,
};

/// Response payload from `GET /healthz`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HealthResponse {
    pub status: String,
}

/// Response payload from `GET /api/v1/server`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerInfo {
    pub name: String,
    pub version: String,
    pub protocol_version: String,
    pub livekit_url: String,
    pub root_channel_id: String,
    pub channel_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mcp_endpoint: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capabilities: Option<ServerCapabilities>,
}

/// Response payload from `GET /api/v1/status`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PublicStatusResponse {
    pub status: String,
    pub version: String,
    pub channel_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_users: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_users: Option<u32>,
    pub allow_anonymous: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_loopback_enabled: Option<bool>,
    pub server_time: String,
}

impl PublicStatusResponse {
    /// Returns `true` only when both `active_users` and `max_users` are present,
    /// `max_users > 0`, and `active_users >= max_users`.
    pub fn is_full(&self) -> bool {
        matches!(
            (self.active_users, self.max_users),
            (Some(active), Some(max)) if max > 0 && active >= max
        )
    }

    /// Formats the online user count for display.
    ///
    /// Returns `None` when `active_users` is omitted for privacy,
    /// `Some("{active}/{max}")` when `max_users` is `Some(max)` with `max > 0`,
    /// and `Some("{active}")` (including `Some("0")`) otherwise.
    pub fn format_user_count(&self) -> Option<String> {
        let active = self.active_users?;
        match self.max_users {
            Some(max) if max > 0 => Some(format!("{active}/{max}")),
            _ => Some(active.to_string()),
        }
    }
}

fn default_e2ee_mode() -> String {
    "none".to_string()
}

/// Caller effective permissions summary aligned with `protocol/openapi.yaml`.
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
    #[serde(default)]
    pub manage_messages: bool,
    #[serde(default)]
    pub create_invite: bool,
}

/// Channel model matching `protocol/openapi.yaml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Channel {
    pub id: String,
    pub parent_id: Option<String>,
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub position: i32,
    #[serde(default)]
    pub max_users: i32,
    #[serde(default)]
    pub temporary: bool,
    #[serde(default)]
    pub has_password: bool,
    #[serde(default)]
    pub allow_screen_share: bool,
    #[serde(default)]
    pub allow_video: bool,
    pub room_name: String,
    #[serde(default)]
    pub e2ee_enabled: bool,
    #[serde(default = "default_e2ee_mode")]
    pub e2ee_mode: String,
    #[serde(default)]
    pub created_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub my_permissions: Option<EffectivePermissions>,
}

/// Response payload from `GET /api/v1/channels`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelsResponse {
    pub channels: Vec<Channel>,
}

/// Request payload for `POST /api/v1/channels`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreateChannelRequest {
    pub parent_id: String,
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub position: i32,
    #[serde(default)]
    pub max_users: i32,
    #[serde(default)]
    pub temporary: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
    #[serde(default)]
    pub allow_screen_share: bool,
    #[serde(default)]
    pub allow_video: bool,
    #[serde(default)]
    pub e2ee_enabled: bool,
    #[serde(default = "default_e2ee_mode")]
    pub e2ee_mode: String,
}

/// Request payload for `PATCH /api/v1/channels/{id}`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct UpdateChannelRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub description: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub position: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_users: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub temporary: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub clear_password: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_profile: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub allow_screen_share: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub allow_video: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub e2ee_enabled: Option<bool>,
}

/// Request payload for `POST /api/v1/channels/{id}/token`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JoinTokenRequest {
    pub identity: String,
    #[serde(default)]
    pub display_name: String,
    #[serde(default)]
    pub metadata: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub passphrase: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preferred_audio_mix_mode: Option<DownlinkAudioMode>,
}

/// Encoding policy delivered alongside a join token. Capture preferences stay local.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JoinAudioPreset {
    pub profile: String,
    pub max_bitrate_bps: u64,
    pub stereo: bool,
    pub dtx: bool,
    pub red: bool,
    pub in_band_fec: bool,
    pub sample_rate_hz: u32,
}

/// Response payload from `POST /api/v1/channels/{id}/token`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct JoinTokenResponse {
    pub url: String,
    pub token: String,
    pub channel_id: String,
    pub room_name: String,
    pub identity: String,
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_profile: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_preset: Option<JoinAudioPreset>,
    #[serde(default)]
    pub allow_screen_share: bool,
    #[serde(default)]
    pub allow_video: bool,
    #[serde(default)]
    pub e2ee_enabled: bool,
    #[serde(default = "default_e2ee_mode")]
    pub e2ee_mode: String,
    pub expires_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_mix: Option<TokenAudioMixConfig>,
}

/// Active participant entry from `GET /api/v1/presence`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PresenceParticipant {
    pub identity: String,
    pub display_name: String,
    pub channel_id: String,
    pub room_name: String,
    pub is_muted: bool,
    #[serde(default)]
    pub server_muted: bool,
    #[serde(default)]
    pub server_deafened: bool,
    pub joined_at: String,
}

/// Response payload from `GET /api/v1/presence`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PresenceResponse {
    pub participants: Vec<PresenceParticipant>,
}

/// Error detail inside [`ApiErrorEnvelope`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ApiErrorDetail {
    pub code: String,
    pub message: String,
}

/// Standard control-plane error envelope.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ApiErrorEnvelope {
    pub error: ApiErrorDetail,
}

/// Delivery and visibility scope of a control-plane text message.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MessageScope {
    Channel,
    Direct,
    Tree,
}

/// Safe text rendering format of a control-plane message body.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MessageFormat {
    Plain,
    Markdown,
}

fn default_message_format() -> MessageFormat {
    MessageFormat::Plain
}

fn is_false(b: &bool) -> bool {
    !*b
}

/// SSE event type name for public channel message edits.
pub const MESSAGE_UPDATED_EVENT_TYPE: &str = "message_updated";

/// SSE event type name for public channel message deletions.
pub const MESSAGE_DELETED_EVENT_TYPE: &str = "message_deleted";

/// SSE event type name for ephemeral private direct-message delivery.
pub const DIRECT_MESSAGE_CREATED_EVENT_TYPE: &str = "direct_message_created";

/// SSE event type name for ephemeral private direct-message edits.
pub const DIRECT_MESSAGE_UPDATED_EVENT_TYPE: &str = "direct_message_updated";

/// SSE event type name for ephemeral private direct-message deletions.
pub const DIRECT_MESSAGE_DELETED_EVENT_TYPE: &str = "direct_message_deleted";

/// SSE event type name for ephemeral typing-indicator updates.
pub const TYPING_UPDATED_EVENT_TYPE: &str = "typing_updated";

/// SSE event type name for message emoji reaction updates.
pub const MESSAGE_REACTIONS_UPDATED_EVENT_TYPE: &str = "message_reactions_updated";

/// Aggregated emoji reaction summary attached to a message response.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReactionSummary {
    pub emoji: String,
    pub count: usize,
    pub reacted_by_me: bool,
}

/// Response payload from `PUT` / `DELETE` message reaction endpoints.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageReactionResponse {
    pub message_id: String,
    pub scope: MessageScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    pub emoji: String,
    pub count: usize,
    pub action: String,
    pub changed: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub reactions: Vec<ReactionSummary>,
}

/// Real-time SSE payload for `message_reactions_updated` events.
/// Intentionally omits `reacted_by_me`, which differs per viewer.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageReactionsUpdatedPayload {
    pub message_id: String,
    pub scope: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_identity: Option<String>,
    pub emoji: String,
    pub count: usize,
    pub actor: String,
    pub action: String,
    pub updated_at: String,
}

/// Persisted control-plane chat message aligned with `protocol/openapi.yaml`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatMessage {
    pub id: String,
    pub seq: u64,
    pub client_msg_id: String,
    pub scope: MessageScope,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    pub sender_identity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sender_display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recipient_identity: Option<String>,
    pub body: String,
    #[serde(default = "default_message_format")]
    pub format: MessageFormat,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reply_to_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub tree_root_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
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
    pub reactions: Vec<ReactionSummary>,
}

/// Request payload for `PATCH` edit routes on channel and direct messages.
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

/// Response payload from `DELETE` message tombstone routes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageDeleteResponse {
    pub message: ChatMessage,
    pub deleted: bool,
    pub already_deleted: bool,
}

/// Request payload for channel, tree broadcast, and direct message POST routes.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CreateMessageRequest {
    pub client_msg_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sender_identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub sender_display_name: Option<String>,
    pub body: String,
    #[serde(default = "default_message_format")]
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

/// Summary of a caller's active direct-message thread with a peer.
///
/// Implements a privacy-safe [`std::fmt::Debug`] that redacts peer identity,
/// peer profile metadata, sender identity, and message preview text.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirectConversation {
    pub peer_identity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_has_avatar: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_avatar_etag: Option<String>,
    pub last_message_id: String,
    pub last_message_seq: u64,
    pub last_message_preview: String,
    pub last_message_sender_identity: String,
    pub last_message_at: String,
    pub unread_count: usize,
}

impl std::fmt::Debug for DirectConversation {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DirectConversation")
            .field("peer_identity", &"<redacted>")
            .field(
                "peer_display_name",
                &self.peer_display_name.as_ref().map(|_| "<redacted>"),
            )
            .field("peer_has_avatar", &self.peer_has_avatar)
            .field(
                "peer_avatar_etag",
                &self.peer_avatar_etag.as_ref().map(|_| "<redacted>"),
            )
            .field("last_message_id", &self.last_message_id)
            .field("last_message_seq", &self.last_message_seq)
            .field("last_message_preview", &"<redacted>")
            .field("last_message_sender_identity", &"<redacted>")
            .field("last_message_at", &self.last_message_at)
            .field("unread_count", &self.unread_count)
            .finish()
    }
}

/// Response payload from `GET /api/v1/direct-messages/conversations`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirectConversationListResponse {
    pub conversations: Vec<DirectConversation>,
}

/// Ephemeral private SSE event delivered exclusively to DM participants.
///
/// Always carries `id == 0` (SSE `id:` line omitted) and redacts `identity` and
/// `message` details in [`std::fmt::Debug`].
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DirectMessageCreatedEvent {
    pub id: u64,
    pub timestamp: String,
    #[serde(rename = "type")]
    pub event_type: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    pub message: ChatMessage,
}

impl std::fmt::Debug for DirectMessageCreatedEvent {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DirectMessageCreatedEvent")
            .field("id", &self.id)
            .field("timestamp", &self.timestamp)
            .field("event_type", &self.event_type)
            .field("identity", &self.identity.as_ref().map(|_| "<redacted>"))
            .field("message", &"<redacted>")
            .finish()
    }
}

/// Response payload from posting a channel or direct message.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageMutationResponse {
    pub message: ChatMessage,
    pub deduplicated: bool,
}

/// Response payload from `POST /api/v1/channels/{id}/messages/tree`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TreeBroadcastResponse {
    pub root_channel_id: String,
    pub channel_ids: Vec<String>,
    pub messages: Vec<ChatMessage>,
    pub count: usize,
    pub deduplicated: bool,
}

/// Per-user channel read cursor and unread message count.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadCursor {
    pub identity: String,
    pub channel_id: String,
    pub last_read_message_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_read_seq: Option<u64>,
    pub unread_count: usize,
    pub updated_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_avatar: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_etag: Option<String>,
}

/// Peer's direct-message read position; intentionally omits `unread_count`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PeerReadReceipt {
    pub identity: String,
    pub last_read_message_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_read_seq: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_avatar: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_etag: Option<String>,
}

/// Read-cursor SSE update payload; intentionally omits `unread_count`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReadCursorUpdatedPayload {
    pub scope: String,
    pub identity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_identity: Option<String>,
    pub last_read_message_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_read_seq: Option<u64>,
    pub updated_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_avatar: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_etag: Option<String>,
}

fn effective_reader_display_name(cursor: &ReadCursor) -> &str {
    cursor
        .display_name
        .as_deref()
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .unwrap_or(cursor.identity.as_str())
}

fn rfc3339_submillis_frac(raw: &str) -> &str {
    let s = raw.trim();
    let Some(dot_idx) = s.find('.') else {
        return "";
    };
    let frac = &s[dot_idx + 1..];
    let digit_len = frac.bytes().take_while(|b| b.is_ascii_digit()).count();
    if digit_len <= 3 {
        return "";
    }
    frac[3..digit_len].trim_end_matches('0')
}

fn compare_updated_at_desc(a: &str, b: &str) -> std::cmp::Ordering {
    match (
        channel_switch::parse_rfc3339_millis(a),
        channel_switch::parse_rfc3339_millis(b),
    ) {
        (Some(ta), Some(tb)) => tb
            .cmp(&ta)
            .then_with(|| rfc3339_submillis_frac(b).cmp(rfc3339_submillis_frac(a))),
        (Some(_), None) => std::cmp::Ordering::Less,
        (None, Some(_)) => std::cmp::Ordering::Greater,
        (None, None) => b.cmp(a),
    }
}

fn cmp_reader_cursors(a: &ReadCursor, b: &ReadCursor) -> std::cmp::Ordering {
    let a_name = effective_reader_display_name(a);
    let b_name = effective_reader_display_name(b);
    compare_updated_at_desc(&a.updated_at, &b.updated_at)
        .then_with(|| {
            a_name
                .chars()
                .flat_map(char::to_lowercase)
                .cmp(b_name.chars().flat_map(char::to_lowercase))
        })
        .then_with(|| a_name.cmp(b_name))
        .then_with(|| a.identity.cmp(&b.identity))
}

fn cursor_covers_message(cursor: &ReadCursor, message: &ChatMessage) -> bool {
    if cursor.last_read_message_id.trim().is_empty() {
        return false;
    }
    match cursor.last_read_seq {
        Some(seq) if seq > 0 => seq >= message.seq,
        None => cursor.last_read_message_id == message.id,
        Some(_) => false,
    }
}

/// Returns all non-sender readers whose cursor covers `message`, sorted
/// deterministically by `updated_at DESC`, effective display name `ASC`,
/// and `identity ASC`.
pub fn readers_for_message<'a>(
    message: &ChatMessage,
    cursors: &'a [ReadCursor],
) -> Vec<&'a ReadCursor> {
    let mut readers: Vec<&'a ReadCursor> = cursors
        .iter()
        .filter(|cursor| {
            cursor.identity != message.sender_identity && cursor_covers_message(cursor, message)
        })
        .collect();
    readers.sort_by(|a, b| cmp_reader_cursors(a, b));
    readers
}

/// Maps each reader to the single highest-sequence visible non-self message
/// covered by their cursor. Message IDs with zero readers are omitted, and
/// each message's reader list is sorted by `updated_at DESC`, effective
/// display name `ASC`, and `identity ASC`.
pub fn watermark_readers_by_message<'a>(
    messages: &[ChatMessage],
    cursors: &'a [ReadCursor],
) -> HashMap<String, Vec<&'a ReadCursor>> {
    let mut by_message: HashMap<String, Vec<&'a ReadCursor>> = HashMap::new();
    for cursor in cursors {
        if cursor.last_read_message_id.trim().is_empty() {
            continue;
        }
        let target = messages
            .iter()
            .filter(|msg| {
                msg.sender_identity != cursor.identity && cursor_covers_message(cursor, msg)
            })
            .max_by_key(|msg| (msg.seq, msg.id.as_str()));
        if let Some(msg) = target {
            by_message.entry(msg.id.clone()).or_default().push(cursor);
        }
    }
    for readers in by_message.values_mut() {
        readers.sort_by(|a, b| cmp_reader_cursors(a, b));
    }
    by_message
}

/// Formats a concise "Read by ..." summary for a pre-ordered list of readers.
///
/// Returns `None` when `readers` is empty, `"Read by N"` when `max_names == 0`,
/// natural prose when `readers.len() <= max_names`, and `"Read by A, B +N"`
/// when overflowing `max_names`.
pub fn format_read_by_summary(readers: &[&ReadCursor], max_names: usize) -> Option<String> {
    if readers.is_empty() {
        return None;
    }
    if max_names == 0 {
        return Some(format!("Read by {}", readers.len()));
    }
    let names: Vec<&str> = readers
        .iter()
        .map(|reader| effective_reader_display_name(reader))
        .collect();
    if names.len() > max_names {
        let overflow = names.len() - max_names;
        return Some(format!(
            "Read by {} +{}",
            names[..max_names].join(", "),
            overflow
        ));
    }
    match names.as_slice() {
        [only] => Some(format!("Read by {only}")),
        [first, second] => Some(format!("Read by {first} and {second}")),
        [head @ .., last] => Some(format!("Read by {}, and {last}", head.join(", "))),
        [] => None,
    }
}

/// Request payload for `PUT /api/v1/channels/{id}/read-cursor`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SetReadCursorRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    pub last_read_message_id: String,
}

/// Default typing-indicator TTL in milliseconds (6 seconds).
pub const DEFAULT_TYPING_TTL_MS: i64 = 6_000;
/// Minimum allowed typing-indicator TTL in milliseconds (2 seconds).
pub const MIN_TYPING_TTL_MS: i64 = 2_000;
/// Maximum allowed typing-indicator TTL in milliseconds (10 seconds).
pub const MAX_TYPING_TTL_MS: i64 = 10_000;

/// Request payload for `POST /api/v1/channels/{id}/typing` and
/// `POST /api/v1/direct-messages/{identity}/typing`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SetTypingRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub is_typing: Option<bool>,
}

impl Default for SetTypingRequest {
    fn default() -> Self {
        Self {
            is_typing: Some(true),
        }
    }
}

impl SetTypingRequest {
    /// Creates a request starting or refreshing a typing indicator.
    pub fn start() -> Self {
        Self {
            is_typing: Some(true),
        }
    }

    /// Creates a request explicitly stopping a typing indicator.
    pub fn stop() -> Self {
        Self {
            is_typing: Some(false),
        }
    }
}

/// Response payload from `POST /api/v1/channels/{id}/typing` and
/// `POST /api/v1/direct-messages/{identity}/typing`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TypingStatusResponse {
    pub scope: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_identity: Option<String>,
    pub identity: String,
    pub is_typing: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<String>,
}

/// Ephemeral typing-indicator SSE update payload.
///
/// Implements a privacy-safe [`std::fmt::Debug`] that redacts `identity`,
/// `peer_identity`, `display_name`, and `avatar_etag` when `scope == "direct"`.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TypingUpdatedPayload {
    pub scope: String,
    pub identity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub peer_identity: Option<String>,
    pub is_typing: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<String>,
    pub updated_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_avatar: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub avatar_etag: Option<String>,
}

impl std::fmt::Debug for TypingUpdatedPayload {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let mut ds = f.debug_struct("TypingUpdatedPayload");
        if self.scope == "direct" {
            ds.field("scope", &self.scope)
                .field("identity", &"<redacted>")
                .field("channel_id", &self.channel_id)
                .field(
                    "peer_identity",
                    &self.peer_identity.as_ref().map(|_| "<redacted>"),
                )
                .field("is_typing", &self.is_typing)
                .field("expires_at", &self.expires_at)
                .field("updated_at", &self.updated_at)
                .field(
                    "display_name",
                    &self.display_name.as_ref().map(|_| "<redacted>"),
                )
                .field("has_avatar", &self.has_avatar)
                .field(
                    "avatar_etag",
                    &self.avatar_etag.as_ref().map(|_| "<redacted>"),
                )
                .finish()
        } else {
            ds.field("scope", &self.scope)
                .field("identity", &self.identity)
                .field("channel_id", &self.channel_id)
                .field("peer_identity", &self.peer_identity)
                .field("is_typing", &self.is_typing)
                .field("expires_at", &self.expires_at)
                .field("updated_at", &self.updated_at)
                .field("display_name", &self.display_name)
                .field("has_avatar", &self.has_avatar)
                .field("avatar_etag", &self.avatar_etag)
                .finish()
        }
    }
}

/// Ephemeral SSE event envelope for `typing_updated` notifications.
///
/// Always carries `id == 0` (SSE `id:` line omitted). When
/// `typing.scope == "direct"`, [`std::fmt::Debug`] redacts `identity` and
/// delegates `typing` to its redacted formatter.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TypingUpdatedEvent {
    pub id: u64,
    pub timestamp: String,
    #[serde(rename = "type")]
    pub event_type: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub room_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    pub typing: TypingUpdatedPayload,
}

impl std::fmt::Debug for TypingUpdatedEvent {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let mut ds = f.debug_struct("TypingUpdatedEvent");
        ds.field("id", &self.id)
            .field("timestamp", &self.timestamp)
            .field("event_type", &self.event_type)
            .field("channel_id", &self.channel_id)
            .field("room_name", &self.room_name);
        if self.typing.scope == "direct" {
            ds.field("identity", &self.identity.as_ref().map(|_| "<redacted>"));
        } else {
            ds.field("identity", &self.identity);
        }
        ds.field("typing", &self.typing).finish()
    }
}

#[derive(Debug, Clone)]
struct TypingEntry {
    payload: TypingUpdatedPayload,
    expires_at_ms: i64,
}

fn effective_typer_display_name(payload: &TypingUpdatedPayload) -> &str {
    payload
        .display_name
        .as_deref()
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .unwrap_or(payload.identity.as_str())
}

fn cmp_typing_payloads(a: &TypingUpdatedPayload, b: &TypingUpdatedPayload) -> std::cmp::Ordering {
    let a_name = effective_typer_display_name(a);
    let b_name = effective_typer_display_name(b);
    compare_updated_at_desc(&a.updated_at, &b.updated_at)
        .then_with(|| {
            a_name
                .chars()
                .flat_map(char::to_lowercase)
                .cmp(b_name.chars().flat_map(char::to_lowercase))
        })
        .then_with(|| a_name.cmp(b_name))
        .then_with(|| a.identity.cmp(&b.identity))
}

fn prune_typing_map_expired(
    buckets: &mut HashMap<String, HashMap<String, TypingEntry>>,
    now_ms: i64,
) -> usize {
    let mut removed = 0;
    buckets.retain(|_, entries| {
        let before = entries.len();
        entries.retain(|_, entry| entry.expires_at_ms > now_ms);
        removed += before - entries.len();
        !entries.is_empty()
    });
    removed
}

fn remove_typing_entry(
    buckets: &mut HashMap<String, HashMap<String, TypingEntry>>,
    bucket_key: &str,
    identity: &str,
) -> bool {
    let Some(entries) = buckets.get_mut(bucket_key) else {
        return false;
    };
    let removed = entries.remove(identity).is_some();
    if entries.is_empty() {
        buckets.remove(bucket_key);
    }
    removed
}

/// Pure in-memory TTL tracker for active channel and direct-message typers.
#[derive(Debug, Clone)]
pub struct TypingTracker {
    default_ttl_ms: i64,
    channels: HashMap<String, HashMap<String, TypingEntry>>,
    direct: HashMap<String, HashMap<String, TypingEntry>>,
}

impl Default for TypingTracker {
    fn default() -> Self {
        Self::new(DEFAULT_TYPING_TTL_MS)
    }
}

impl TypingTracker {
    /// Creates a new tracker with `default_ttl_ms` clamped to
    /// `[MIN_TYPING_TTL_MS, MAX_TYPING_TTL_MS]`.
    pub fn new(default_ttl_ms: i64) -> Self {
        Self {
            default_ttl_ms: default_ttl_ms.clamp(MIN_TYPING_TTL_MS, MAX_TYPING_TTL_MS),
            channels: HashMap::new(),
            direct: HashMap::new(),
        }
    }

    fn resolve_expires_at_ms(&self, expires_at: Option<&str>, now_ms: i64) -> Option<i64> {
        match expires_at.and_then(channel_switch::parse_rfc3339_millis) {
            Some(parsed_ms) if parsed_ms <= now_ms => None,
            Some(parsed_ms) => {
                let remaining = parsed_ms
                    .saturating_sub(now_ms)
                    .clamp(MIN_TYPING_TTL_MS, MAX_TYPING_TTL_MS);
                Some(now_ms.saturating_add(remaining))
            }
            None => Some(now_ms.saturating_add(self.default_ttl_ms)),
        }
    }

    /// Applies a `typing_updated` payload deterministically relative to `now_ms`.
    ///
    /// Returns `true` when an active entry was inserted/refreshed or when an
    /// existing entry was removed by an explicit stop or already-expired event.
    pub fn apply_event(
        &mut self,
        payload: TypingUpdatedPayload,
        self_identity: &str,
        ignored_identities: &HashSet<String>,
        now_ms: i64,
    ) -> bool {
        let is_self_or_ignored = payload.identity.trim().is_empty()
            || (!self_identity.is_empty() && payload.identity == self_identity)
            || ignored_identities.contains(&payload.identity);

        match payload.scope.as_str() {
            "channel" => {
                prune_typing_map_expired(&mut self.channels, now_ms);
                let Some(channel_id) = payload
                    .channel_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    return false;
                };
                if is_self_or_ignored {
                    return false;
                }
                if !payload.is_typing {
                    return remove_typing_entry(&mut self.channels, channel_id, &payload.identity);
                }
                let Some(expires_at_ms) =
                    self.resolve_expires_at_ms(payload.expires_at.as_deref(), now_ms)
                else {
                    return remove_typing_entry(&mut self.channels, channel_id, &payload.identity);
                };
                let identity = payload.identity.clone();
                self.channels
                    .entry(channel_id.to_string())
                    .or_default()
                    .insert(
                        identity,
                        TypingEntry {
                            payload,
                            expires_at_ms,
                        },
                    );
                true
            }
            "direct" => {
                prune_typing_map_expired(&mut self.direct, now_ms);
                let Some(peer_identity) = payload
                    .peer_identity
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    return false;
                };
                if !self_identity.is_empty()
                    && payload.identity != self_identity
                    && peer_identity != self_identity
                {
                    return false;
                }
                if is_self_or_ignored {
                    return false;
                }
                let identity = payload.identity.clone();
                if !payload.is_typing {
                    return remove_typing_entry(&mut self.direct, &identity, &identity);
                }
                let Some(expires_at_ms) =
                    self.resolve_expires_at_ms(payload.expires_at.as_deref(), now_ms)
                else {
                    return remove_typing_entry(&mut self.direct, &identity, &identity);
                };
                self.direct.entry(identity.clone()).or_default().insert(
                    identity,
                    TypingEntry {
                        payload,
                        expires_at_ms,
                    },
                );
                true
            }
            _ => false,
        }
    }

    /// Immediately clears any active typing entry for `msg.sender_identity` in
    /// the matching channel, tree, or direct-message conversation.
    pub fn clear_on_message(&mut self, msg: &ChatMessage, self_identity: &str) -> bool {
        if msg.sender_identity.trim().is_empty()
            || (!self_identity.is_empty() && msg.sender_identity == self_identity)
        {
            return false;
        }
        match msg.scope {
            MessageScope::Channel | MessageScope::Tree => {
                let Some(channel_id) = msg
                    .channel_id
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    return false;
                };
                remove_typing_entry(&mut self.channels, channel_id, &msg.sender_identity)
            }
            MessageScope::Direct => {
                if !self_identity.is_empty() {
                    if let Some(recipient) = msg
                        .recipient_identity
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        if recipient != self_identity {
                            return false;
                        }
                    }
                }
                remove_typing_entry(&mut self.direct, &msg.sender_identity, &msg.sender_identity)
            }
        }
    }

    /// Removes all expired typing entries and drops empty conversation buckets.
    pub fn prune_expired(&mut self, now_ms: i64) -> usize {
        prune_typing_map_expired(&mut self.channels, now_ms)
            + prune_typing_map_expired(&mut self.direct, now_ms)
    }

    /// Returns active non-self, non-ignored typers for a channel sorted by
    /// `updated_at DESC`, effective display name `ASC`, and `identity ASC`.
    pub fn active_for_channel(
        &mut self,
        channel_id: &str,
        self_identity: &str,
        ignored_identities: &HashSet<String>,
        now_ms: i64,
    ) -> Vec<TypingUpdatedPayload> {
        prune_typing_map_expired(&mut self.channels, now_ms);
        let Some(entries) = self.channels.get(channel_id) else {
            return Vec::new();
        };
        let mut active: Vec<TypingUpdatedPayload> = entries
            .values()
            .filter(|entry| {
                (self_identity.is_empty() || entry.payload.identity != self_identity)
                    && !ignored_identities.contains(&entry.payload.identity)
            })
            .map(|entry| entry.payload.clone())
            .collect();
        active.sort_by(cmp_typing_payloads);
        active
    }

    /// Returns active non-self, non-ignored typers for a direct conversation
    /// sorted by `updated_at DESC`, effective display name `ASC`, and `identity ASC`.
    pub fn active_for_direct(
        &mut self,
        peer_identity: &str,
        self_identity: &str,
        ignored_identities: &HashSet<String>,
        now_ms: i64,
    ) -> Vec<TypingUpdatedPayload> {
        prune_typing_map_expired(&mut self.direct, now_ms);
        let Some(entries) = self.direct.get(peer_identity) else {
            return Vec::new();
        };
        let mut active: Vec<TypingUpdatedPayload> = entries
            .values()
            .filter(|entry| {
                (self_identity.is_empty() || entry.payload.identity != self_identity)
                    && !ignored_identities.contains(&entry.payload.identity)
            })
            .map(|entry| entry.payload.clone())
            .collect();
        active.sort_by(cmp_typing_payloads);
        active
    }

    /// Clears all tracked typing entries for `channel_id`.
    pub fn clear_channel(&mut self, channel_id: &str) {
        self.channels.remove(channel_id);
    }

    /// Clears all tracked channel and direct-message typing entries.
    pub fn clear_all(&mut self) {
        self.channels.clear();
        self.direct.clear();
    }
}

/// Formats a concise typing-indicator summary for a pre-ordered list of active
/// typers.
///
/// Returns `None` when `typers` is empty, `"1 person is typing…"` /
/// `"{n} people are typing…"` when `max_names == 0`, natural prose when
/// `typers.len() <= max_names`, and `"{names}, and {overflow} more are typing…"`
/// when overflowing `max_names`.
pub fn format_typing_summary(typers: &[TypingUpdatedPayload], max_names: usize) -> Option<String> {
    if typers.is_empty() {
        return None;
    }
    if max_names == 0 {
        return if typers.len() == 1 {
            Some("1 person is typing…".to_string())
        } else {
            Some(format!("{} people are typing…", typers.len()))
        };
    }
    let names: Vec<&str> = typers.iter().map(effective_typer_display_name).collect();
    if names.len() > max_names {
        let overflow = names.len() - max_names;
        return Some(format!(
            "{}, and {overflow} more are typing…",
            names[..max_names].join(", ")
        ));
    }
    match names.as_slice() {
        [only] => Some(format!("{only} is typing…")),
        [first, second] => Some(format!("{first} and {second} are typing…")),
        [head @ .., last] => Some(format!("{}, and {last} are typing…", head.join(", "))),
        [] => None,
    }
}

/// Paginated response payload for channel and direct-message history endpoints.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MessageListResponse {
    pub messages: Vec<ChatMessage>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
    pub has_more: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub read_cursor: Option<ReadCursor>,
}

/// Identity provider classification aligned with `protocol/openapi.yaml`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AuthIdentityProvider {
    Guest,
    Passphrase,
    Invite,
    Local,
    Oidc,
    Passkey,
}

/// Reserved external federation identity binding (Phase 2 OIDC/Passkey).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuthExternalIdentity {
    pub provider: AuthIdentityProvider,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub issuer: Option<String>,
    pub subject: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verified_at: Option<String>,
}

/// Secret-free user identity payload returned by auth endpoints.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuthUser {
    pub user_id: String,
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    pub provider: AuthIdentityProvider,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub external_identities: Vec<AuthExternalIdentity>,
    pub created_at: String,
    pub updated_at: String,
    pub last_seen_at: String,
}

/// Request payload for `POST /api/v1/auth/session`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuthSessionRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub passphrase: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invite_code: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub username: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub password: Option<String>,
}

/// Response payload from `POST /api/v1/auth/session` and `POST /api/v1/auth/refresh`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuthSessionResponse {
    pub user: AuthUser,
    pub access_token: String,
    pub access_expires_at: String,
    pub refresh_token: String,
    pub refresh_expires_at: String,
    pub family_id: String,
    pub auth_method: String,
}

/// Request payload for `POST /api/v1/auth/refresh`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuthRefreshRequest {
    pub refresh_token: String,
}

/// Request payload for `POST /api/v1/auth/logout`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuthLogoutRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub refresh_token: Option<String>,
}

/// Response payload from `GET /api/v1/auth/me`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AuthMeResponse {
    pub user: AuthUser,
    pub family_id: String,
    pub access_expires_at: String,
    pub auth_method: String,
}

/// Secret-free invite metadata returned by `/api/v1/admin/invites`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdminInvite {
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    pub max_uses: i32,
    pub uses: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_by: Option<String>,
    pub created_at: String,
    #[serde(default)]
    pub expires_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub revoked_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub revoked_by: Option<String>,
    pub updated_at: String,
    pub version: i64,
    pub active: bool,
}

/// Response payload from `GET /api/v1/admin/invites`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdminInviteListResponse {
    pub invites: Vec<AdminInvite>,
}

/// Request payload for `POST /api/v1/admin/invites`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdminCreateInviteRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default)]
    pub max_uses: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<String>,
}

/// Response payload from `POST /api/v1/admin/invites`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdminCreateInviteResponse {
    pub invite: AdminInvite,
    pub code: String,
}

/// Request payload for `PATCH /api/v1/admin/invites/{id}`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AdminUpdateInviteRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub note: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_uses: Option<i32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub version: Option<i64>,
}

/// Recursive channel tree node derived from a flat channel list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelNode {
    pub channel: Channel,
    pub children: Vec<ChannelNode>,
}

/// Flattened channel entry paired with its tree depth (0 for root-level nodes).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FlatChannelEntry {
    pub channel: Channel,
    pub depth: usize,
}

/// Deterministic ordered channel sections separating local pinned channels
/// from the remaining hierarchy (mirroring Apple `MumboChannelNode.orderWithPinAndHide`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OrderedChannelSections {
    pub pinned: Vec<Channel>,
    pub tree: Vec<ChannelNode>,
}

fn compare_channels(a: &Channel, b: &Channel) -> std::cmp::Ordering {
    a.position
        .cmp(&b.position)
        .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        .then_with(|| a.id.cmp(&b.id))
}

/// Deterministically orders visible channels into top-level `pinned` and remaining `tree` sections.
///
/// Mirrors Apple `MumboCore.MumboChannelNode.orderWithPinAndHide`:
/// - When `show_hidden` is `false`, channels in `hidden_ids` (and their subtrees) are omitted.
/// - Visible channels in `pinned_ids` appear exactly once in `pinned`, sorted by
///   `(position, lower(name).utf8, id.utf8)`.
/// - Pinned channels are removed from `tree` without duplication; their visible non-pinned
///   children are promoted upward so no visible channel is ever lost.
pub fn order_channels_with_pin_hide(
    channels: &[Channel],
    pinned_ids: &HashSet<String>,
    hidden_ids: &HashSet<String>,
    show_hidden: bool,
) -> OrderedChannelSections {
    fn prune(
        nodes: &[ChannelNode],
        pinned_ids: &HashSet<String>,
        hidden_ids: &HashSet<String>,
        show_hidden: bool,
        pinned_out: &mut Vec<Channel>,
    ) -> Vec<ChannelNode> {
        let mut remaining = Vec::new();
        for node in nodes {
            if !show_hidden && hidden_ids.contains(&node.channel.id) {
                continue;
            }
            let pruned_children = prune(
                &node.children,
                pinned_ids,
                hidden_ids,
                show_hidden,
                pinned_out,
            );
            if pinned_ids.contains(&node.channel.id) {
                pinned_out.push(node.channel.clone());
                remaining.extend(pruned_children);
            } else {
                remaining.push(ChannelNode {
                    channel: node.channel.clone(),
                    children: pruned_children,
                });
            }
        }
        remaining.sort_by(|a, b| compare_channels(&a.channel, &b.channel));
        remaining
    }

    let full_tree = build_channel_tree(channels);
    let mut pinned = Vec::new();
    let tree = prune(&full_tree, pinned_ids, hidden_ids, show_hidden, &mut pinned);
    pinned.sort_by(compare_channels);
    OrderedChannelSections { pinned, tree }
}

/// Builds a deterministic hierarchical channel tree sorted by `(position, lower(name), id)`.
/// Channels whose `parent_id` is `None` or missing from `channels` become top-level roots.
/// Cyclic parent graphs (including self-parenting) are not dropped: after building normal
/// roots, remaining unplaced cycle members are deterministically promoted as fallback roots
/// in `(position, lower(name), id)` order without duplicating channel IDs.
pub fn build_channel_tree(channels: &[Channel]) -> Vec<ChannelNode> {
    let known_ids: HashSet<&str> = channels.iter().map(|c| c.id.as_str()).collect();
    let mut grouped: HashMap<Option<&str>, Vec<&Channel>> = HashMap::new();

    for channel in channels {
        let parent_key = channel
            .parent_id
            .as_deref()
            .filter(|pid| known_ids.contains(pid));
        grouped.entry(parent_key).or_default().push(channel);
    }

    fn cmp_channels(a: &Channel, b: &Channel) -> std::cmp::Ordering {
        a.position
            .cmp(&b.position)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            .then_with(|| a.id.cmp(&b.id))
    }

    fn build_subtree<'a>(
        ch: &'a Channel,
        grouped: &HashMap<Option<&'a str>, Vec<&'a Channel>>,
        placed: &mut HashSet<&'a str>,
    ) -> Option<ChannelNode> {
        if !placed.insert(ch.id.as_str()) {
            return None;
        }
        let children = build_children(Some(ch.id.as_str()), grouped, placed);
        Some(ChannelNode {
            channel: ch.clone(),
            children,
        })
    }

    fn build_children<'a>(
        parent_id: Option<&str>,
        grouped: &HashMap<Option<&'a str>, Vec<&'a Channel>>,
        placed: &mut HashSet<&'a str>,
    ) -> Vec<ChannelNode> {
        let Some(items) = grouped.get(&parent_id) else {
            return Vec::new();
        };

        let mut sorted = items.clone();
        sorted.sort_by(|a, b| cmp_channels(a, b));

        let mut nodes = Vec::with_capacity(sorted.len());
        for ch in sorted {
            if let Some(node) = build_subtree(ch, grouped, placed) {
                nodes.push(node);
            }
        }
        nodes
    }

    let mut placed = HashSet::new();
    let mut roots = build_children(None, &grouped, &mut placed);

    let mut remaining: Vec<&Channel> = channels
        .iter()
        .filter(|ch| !placed.contains(ch.id.as_str()))
        .collect();
    remaining.sort_by(|a, b| cmp_channels(a, b));
    for ch in remaining {
        if let Some(node) = build_subtree(ch, &grouped, &mut placed) {
            roots.push(node);
        }
    }

    roots
}

/// Filters a channel tree case-insensitively by channel name, description, or
/// participant terms keyed by channel id.
/// Ancestor channels are preserved whenever any descendant channel or participant matches.
/// Returns a cloned copy of `nodes` unchanged when `query` is empty or whitespace-only.
pub fn filter_channel_tree(
    nodes: &[ChannelNode],
    query: &str,
    participant_terms_by_channel: &HashMap<String, Vec<String>>,
) -> Vec<ChannelNode> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return nodes.to_vec();
    }
    let needle = trimmed.to_lowercase();

    fn filter_node(
        node: &ChannelNode,
        needle: &str,
        participant_terms_by_channel: &HashMap<String, Vec<String>>,
    ) -> Option<ChannelNode> {
        let filtered_children: Vec<ChannelNode> = node
            .children
            .iter()
            .filter_map(|child| filter_node(child, needle, participant_terms_by_channel))
            .collect();

        let channel_matches = node.channel.name.to_lowercase().contains(needle)
            || node.channel.description.to_lowercase().contains(needle);
        let participant_matches = participant_terms_by_channel
            .get(&node.channel.id)
            .is_some_and(|terms| {
                terms
                    .iter()
                    .any(|term| term.to_lowercase().contains(needle))
            });

        if channel_matches || participant_matches || !filtered_children.is_empty() {
            Some(ChannelNode {
                channel: node.channel.clone(),
                children: filtered_children,
            })
        } else {
            None
        }
    }

    nodes
        .iter()
        .filter_map(|node| filter_node(node, &needle, participant_terms_by_channel))
        .collect()
}

/// Forbidden credential parameter names rejected case-insensitively across
/// query strings, nested `server` URLs, and fragments.
pub const FORBIDDEN_DEEP_LINK_PARAMS: &[&str] = &[
    "password",
    "token",
    "jwt",
    "secret",
    "api_key",
    "api_secret",
    "access_token",
    "refresh_token",
    "id_token",
    "client_secret",
];

/// Parsed, validated dual-track Mumbo deep link containing only non-sensitive metadata.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeepLink {
    pub server_url: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invite: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
}

/// Redacted validation error produced by [`parse_deep_link`] and [`normalize_server_url`].
/// Error messages never echo raw URLs, credentials, or rejected secret values.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DeepLinkError {
    InvalidUrl,
    UnsupportedScheme,
    MissingServerUrl,
    InvalidPort,
    EmbeddedUserInfo,
    ForbiddenCredentialParameter(String),
}

impl DeepLinkError {
    pub fn code(&self) -> &'static str {
        match self {
            Self::InvalidUrl => "invalid_url",
            Self::UnsupportedScheme => "unsupported_scheme",
            Self::MissingServerUrl => "missing_server_url",
            Self::InvalidPort => "invalid_port",
            Self::EmbeddedUserInfo => "embedded_userinfo",
            Self::ForbiddenCredentialParameter(_) => "forbidden_credential_parameter",
        }
    }
}

impl std::fmt::Display for DeepLinkError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidUrl => f.write_str("Deep link URL is malformed"),
            Self::UnsupportedScheme => {
                f.write_str("Deep link must use the mumbo:// scheme or an https://.../join URL")
            }
            Self::MissingServerUrl => f.write_str("Deep link is missing a target server URL"),
            Self::InvalidPort => f.write_str("Server URL contains an invalid port"),
            Self::EmbeddedUserInfo => {
                f.write_str("Deep link must not contain embedded URL userinfo or credentials")
            }
            Self::ForbiddenCredentialParameter(name) => {
                write!(
                    f,
                    "Deep link must not contain credential parameter '{name}'"
                )
            }
        }
    }
}

impl std::error::Error for DeepLinkError {}

/// JSON envelope returned by the C ABI function `mumbo_core_parse_deep_link_json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DeepLinkParseResult {
    pub ok: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub channel_path: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub invite: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error_code: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}

fn has_control_chars(s: &str) -> bool {
    s.chars().any(|c| (c as u32) <= 0x1F || (c as u32) == 0x7F)
}

fn decode_percent_component(raw: &str, plus_as_space: bool) -> String {
    let bytes = raw.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'+' if plus_as_space => {
                out.push(b' ');
                i += 1;
            }
            b'%' if i + 2 < bytes.len() => {
                let h1 = (bytes[i + 1] as char).to_digit(16);
                let h2 = (bytes[i + 2] as char).to_digit(16);
                if let (Some(a), Some(b)) = (h1, h2) {
                    out.push((a * 16 + b) as u8);
                    i += 3;
                } else {
                    out.push(b'%');
                    i += 1;
                }
            }
            b => {
                out.push(b);
                i += 1;
            }
        }
    }
    String::from_utf8(out).unwrap_or_else(|_| raw.to_string())
}

fn split_url_parts(raw: &str) -> Option<(&str, &str, &str, &str, &str)> {
    let sep = raw.find("://")?;
    let scheme = &raw[..sep];
    if scheme.is_empty()
        || !scheme
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'+' || b == b'-' || b == b'.')
    {
        return None;
    }
    let rest = &raw[sep + 3..];
    let (without_frag, fragment) = match rest.find('#') {
        Some(idx) => (&rest[..idx], &rest[idx + 1..]),
        None => (rest, ""),
    };
    let (without_query, query) = match without_frag.find('?') {
        Some(idx) => (&without_frag[..idx], &without_frag[idx + 1..]),
        None => (without_frag, ""),
    };
    let (authority, path) = match without_query.find('/') {
        Some(idx) => (&without_query[..idx], &without_query[idx..]),
        None => (without_query, ""),
    };
    Some((scheme, authority, path, query, fragment))
}

fn parse_authority_host_port(authority: &str) -> Result<(String, Option<u16>), DeepLinkError> {
    if authority.contains('@') {
        return Err(DeepLinkError::EmbeddedUserInfo);
    }
    if authority.is_empty() {
        return Err(DeepLinkError::MissingServerUrl);
    }
    if let Some(after_open) = authority.strip_prefix('[') {
        let close = after_open.find(']').ok_or(DeepLinkError::InvalidUrl)?;
        let ipv6 = &after_open[..close];
        if ipv6.is_empty() || ipv6.contains(char::is_whitespace) {
            return Err(DeepLinkError::MissingServerUrl);
        }
        let remainder = &after_open[close + 1..];
        let port = if remainder.is_empty() {
            None
        } else if let Some(port_str) = remainder.strip_prefix(':') {
            Some(parse_port(port_str)?)
        } else {
            return Err(DeepLinkError::InvalidUrl);
        };
        Ok((format!("[{}]", ipv6.to_ascii_lowercase()), port))
    } else if let Some(colon) = authority.rfind(':') {
        let host = &authority[..colon];
        let port_str = &authority[colon + 1..];
        if host.is_empty() || host.contains(char::is_whitespace) || host.contains(':') {
            return Err(DeepLinkError::InvalidUrl);
        }
        Ok((host.to_ascii_lowercase(), Some(parse_port(port_str)?)))
    } else {
        if authority.contains(char::is_whitespace) {
            return Err(DeepLinkError::InvalidUrl);
        }
        Ok((authority.to_ascii_lowercase(), None))
    }
}

fn parse_port(raw: &str) -> Result<u16, DeepLinkError> {
    if raw.is_empty() || !raw.bytes().all(|b| b.is_ascii_digit()) {
        return Err(DeepLinkError::InvalidPort);
    }
    let port = raw.parse::<u16>().map_err(|_| DeepLinkError::InvalidPort)?;
    if port == 0 {
        return Err(DeepLinkError::InvalidPort);
    }
    Ok(port)
}

fn trim_trailing_slashes(path: &str) -> String {
    let trimmed = path.trim_end_matches('/');
    if trimmed.is_empty() {
        String::new()
    } else if trimmed.starts_with('/') {
        trimmed.to_string()
    } else {
        format!("/{trimmed}")
    }
}

fn is_forbidden_param(key: &str) -> bool {
    FORBIDDEN_DEEP_LINK_PARAMS.contains(&key)
}

fn reject_forbidden_delimited(raw: &str) -> Result<(), DeepLinkError> {
    if raw.is_empty() {
        return Ok(());
    }
    for part in raw.split(['?', '&', ';']) {
        if part.is_empty() {
            continue;
        }
        let raw_key = part.split('=').next().unwrap_or("").trim();
        if raw_key.is_empty() {
            continue;
        }
        let decoded = decode_percent_component(raw_key, true);
        let key = decoded.trim().to_ascii_lowercase();
        if is_forbidden_param(&key) {
            return Err(DeepLinkError::ForbiddenCredentialParameter(key));
        }
    }
    Ok(())
}

fn reject_forbidden_fragment(raw: &str) -> Result<(), DeepLinkError> {
    if raw.is_empty() {
        return Ok(());
    }
    reject_forbidden_delimited(raw)?;
    let decoded = decode_percent_component(raw, false);
    reject_forbidden_delimited(&decoded)
}

fn parse_query_map(query: &str) -> HashMap<String, String> {
    let mut map = HashMap::new();
    for pair in query.split('&') {
        if pair.is_empty() {
            continue;
        }
        let mut iter = pair.splitn(2, '=');
        let raw_key = iter.next().unwrap_or("");
        let raw_val = iter.next().unwrap_or("");
        let key = decode_percent_component(raw_key, true)
            .trim()
            .to_ascii_lowercase();
        if key.is_empty() {
            continue;
        }
        let val = decode_percent_component(raw_val, true);
        map.entry(key).or_insert(val);
    }
    map
}

fn non_empty_trimmed(opt: Option<&String>) -> Option<String> {
    opt.map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .map(str::to_owned)
}

/// Validates and canonicalizes an `http`/`https` control-plane base URL.
/// Lowercases scheme and host, removes default ports (`80`/`443`), trims trailing
/// slashes, strips query/fragment, and rejects embedded userinfo.
pub fn normalize_server_url(raw_url: &str) -> Result<String, DeepLinkError> {
    let trimmed = raw_url.trim();
    if trimmed.is_empty() || has_control_chars(trimmed) {
        return Err(DeepLinkError::InvalidUrl);
    }
    let (raw_scheme, authority, path, _query, _fragment) =
        split_url_parts(trimmed).ok_or(DeepLinkError::UnsupportedScheme)?;
    let scheme = raw_scheme.to_ascii_lowercase();
    if scheme != "http" && scheme != "https" {
        return Err(DeepLinkError::UnsupportedScheme);
    }
    let (host, port) = parse_authority_host_port(authority)?;
    let port_part = match port {
        Some(p) if (scheme == "http" && p == 80) || (scheme == "https" && p == 443) => {
            String::new()
        }
        Some(p) => format!(":{p}"),
        None => String::new(),
    };
    let normalized_path = trim_trailing_slashes(path);
    Ok(format!("{scheme}://{host}{port_part}{normalized_path}"))
}

/// Parses and validates a dual-track Mumbo deep link:
/// - `mumbo://join?server=<url>&channel=<id>[&invite=<code>]` (also accepts `connect`/`open` and shorthand `mumbo://<host>[:<port>][/<path>]`)
/// - `https://<host>[:<port>][/<prefix>]/join?channel=<id>[&invite=<code>]` (and `http://`)
///
/// Accepts `channel` with backward-compatible alias `channel_id`, and strictly
/// rejects embedded userinfo and forbidden credential parameters without echoing secret values.
pub fn parse_deep_link(raw_url: &str) -> Result<DeepLink, DeepLinkError> {
    let trimmed = raw_url.trim();
    if trimmed.is_empty() || has_control_chars(trimmed) {
        return Err(DeepLinkError::InvalidUrl);
    }
    let (raw_scheme, authority, path, query, fragment) =
        split_url_parts(trimmed).ok_or(DeepLinkError::InvalidUrl)?;
    let scheme = raw_scheme.to_ascii_lowercase();
    if scheme != "mumbo" && scheme != "http" && scheme != "https" {
        return Err(DeepLinkError::UnsupportedScheme);
    }
    if authority.contains('@') {
        return Err(DeepLinkError::EmbeddedUserInfo);
    }

    reject_forbidden_delimited(query)?;
    reject_forbidden_fragment(fragment)?;

    let query_map = parse_query_map(query);
    let explicit_server = non_empty_trimmed(query_map.get("server"));

    let raw_server_candidate = if let Some(server_param) = explicit_server {
        if has_control_chars(&server_param) {
            return Err(DeepLinkError::InvalidUrl);
        }
        if let Some((_s, s_auth, _s_path, s_query, s_frag)) = split_url_parts(&server_param) {
            if s_auth.contains('@') {
                return Err(DeepLinkError::EmbeddedUserInfo);
            }
            reject_forbidden_delimited(s_query)?;
            reject_forbidden_fragment(s_frag)?;
        }
        server_param
    } else if scheme == "mumbo" {
        let (host, port) = parse_authority_host_port(authority)?;
        let is_action_host = matches!(host.as_str(), "connect" | "open" | "join");
        if is_action_host && port.is_none() && (path.is_empty() || path == "/") {
            return Err(DeepLinkError::MissingServerUrl);
        }
        let port_part = port.map(|p| format!(":{p}")).unwrap_or_default();
        format!("https://{host}{port_part}{path}")
    } else {
        let trimmed_path = path.trim_end_matches('/');
        let bytes = trimmed_path.as_bytes();
        if bytes.len() < 5 || !bytes[bytes.len() - 5..].eq_ignore_ascii_case(b"/join") {
            return Err(DeepLinkError::UnsupportedScheme);
        }
        let prefix = &trimmed_path[..bytes.len() - 5];
        let (host, port) = parse_authority_host_port(authority)?;
        let port_part = port.map(|p| format!(":{p}")).unwrap_or_default();
        format!("{scheme}://{host}{port_part}{prefix}")
    };

    let server_url = normalize_server_url(&raw_server_candidate)?;
    let channel_id = non_empty_trimmed(query_map.get("channel"))
        .or_else(|| non_empty_trimmed(query_map.get("channel_id")));
    let channel_path = non_empty_trimmed(query_map.get("channel_path"));
    let invite = non_empty_trimmed(query_map.get("invite"));
    let display_name = non_empty_trimmed(query_map.get("display_name"))
        .or_else(|| non_empty_trimmed(query_map.get("name")));

    Ok(DeepLink {
        server_url,
        channel_id,
        channel_path,
        invite,
        display_name,
    })
}

/// Flattens a channel tree in pre-order traversal with depth information.
pub fn flatten_channel_tree(nodes: &[ChannelNode]) -> Vec<FlatChannelEntry> {
    fn walk(nodes: &[ChannelNode], depth: usize, out: &mut Vec<FlatChannelEntry>) {
        for node in nodes {
            out.push(FlatChannelEntry {
                channel: node.channel.clone(),
                depth,
            });
            walk(&node.children, depth + 1, out);
        }
    }

    let mut out = Vec::new();
    walk(nodes, 0, &mut out);
    out
}

/// C ABI boundary for Windows WinUI 3 P/Invoke and other foreign callers.
#[cfg(feature = "ffi")]
pub mod ffi {
    use super::*;
    use std::ffi::{CStr, CString};
    use std::os::raw::c_char;
    use std::sync::Mutex;

    fn into_raw_json<T: Serialize>(value: &T) -> *mut c_char {
        match serde_json::to_string(value)
            .ok()
            .and_then(|s| CString::new(s).ok())
        {
            Some(cstr) => cstr.into_raw(),
            None => std::ptr::null_mut(),
        }
    }

    /// Returns the static crate version string as a NUL-terminated UTF-8 pointer.
    /// The caller must NOT free the returned pointer.
    #[no_mangle]
    pub extern "C" fn mumbo_core_version() -> *const c_char {
        c"0.1.0".as_ptr()
    }

    /// Parses a JSON [`ChannelsResponse`] string, builds the hierarchical tree,
    /// and returns a heap-allocated JSON array of [`ChannelNode`] objects.
    ///
    /// Returns null on invalid UTF-8 or malformed JSON. Free non-null results
    /// with [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// `channels_response_json` must be either null or a valid pointer to a
    /// NUL-terminated UTF-8 C string for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_build_channel_tree_json(
        channels_response_json: *const c_char,
    ) -> *mut c_char {
        if channels_response_json.is_null() {
            return std::ptr::null_mut();
        }
        let Ok(raw) = CStr::from_ptr(channels_response_json).to_str() else {
            return std::ptr::null_mut();
        };
        let Ok(payload) = serde_json::from_str::<ChannelsResponse>(raw) else {
            return std::ptr::null_mut();
        };
        let tree = build_channel_tree(&payload.channels);
        into_raw_json(&tree)
    }

    /// Parses a JSON [`ChannelsResponse`] string, builds the hierarchical tree,
    /// flattens it in pre-order traversal with depth information, and returns a
    /// heap-allocated JSON array of [`FlatChannelEntry`] objects.
    ///
    /// Returns null on invalid UTF-8 or malformed JSON. Free non-null results
    /// with [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// `channels_response_json` must be either null or a valid pointer to a
    /// NUL-terminated UTF-8 C string for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_flatten_channel_tree_json(
        channels_response_json: *const c_char,
    ) -> *mut c_char {
        if channels_response_json.is_null() {
            return std::ptr::null_mut();
        }
        let Ok(raw) = CStr::from_ptr(channels_response_json).to_str() else {
            return std::ptr::null_mut();
        };
        let Ok(payload) = serde_json::from_str::<ChannelsResponse>(raw) else {
            return std::ptr::null_mut();
        };
        let tree = build_channel_tree(&payload.channels);
        let flat = flatten_channel_tree(&tree);
        into_raw_json(&flat)
    }

    /// Parses a JSON [`ChannelsResponse`] string, builds the hierarchical tree,
    /// filters it case-insensitively by channel name, description, or participant
    /// terms (preserving matching ancestor paths), and returns a heap-allocated
    /// JSON array of [`ChannelNode`] objects.
    ///
    /// Null or empty `query_utf8` returns the full tree. Null or empty
    /// `participant_terms_json` treats the participant map as empty; otherwise it
    /// must be a JSON object mapping channel IDs to string arrays.
    ///
    /// Returns null on null/invalid `channels_response_json`, invalid UTF-8 in
    /// any argument, or malformed JSON. Free non-null results with
    /// [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// Each non-null pointer argument must be a valid pointer to a NUL-terminated
    /// C string for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_filter_channel_tree_json(
        channels_response_json: *const c_char,
        query_utf8: *const c_char,
        participant_terms_json: *const c_char,
    ) -> *mut c_char {
        if channels_response_json.is_null() {
            return std::ptr::null_mut();
        }
        let Ok(raw_channels) = CStr::from_ptr(channels_response_json).to_str() else {
            return std::ptr::null_mut();
        };
        let Ok(payload) = serde_json::from_str::<ChannelsResponse>(raw_channels) else {
            return std::ptr::null_mut();
        };

        let query = if query_utf8.is_null() {
            ""
        } else {
            let Ok(raw_query) = CStr::from_ptr(query_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            raw_query
        };

        let participant_terms: HashMap<String, Vec<String>> = if participant_terms_json.is_null() {
            HashMap::new()
        } else {
            let Ok(raw_terms) = CStr::from_ptr(participant_terms_json).to_str() else {
                return std::ptr::null_mut();
            };
            if raw_terms.trim().is_empty() {
                HashMap::new()
            } else {
                let Ok(parsed) = serde_json::from_str::<HashMap<String, Vec<String>>>(raw_terms)
                else {
                    return std::ptr::null_mut();
                };
                parsed
            }
        };

        let tree = build_channel_tree(&payload.channels);
        let filtered = filter_channel_tree(&tree, query, &participant_terms);
        into_raw_json(&filtered)
    }

    /// Frees a string previously returned by a `mumbo_core_*` function.
    ///
    /// # Safety
    ///
    /// `ptr` must be either null or a pointer returned by a `mumbo_core_*`
    /// allocating function, and must not be freed more than once.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_free_string(ptr: *mut c_char) {
        if !ptr.is_null() {
            drop(CString::from_raw(ptr));
        }
    }

    /// Opaque handle owning a thread-safe [`mcp::ClientMcpServer`] instance.
    pub struct ClientMcpHandle(Mutex<mcp::ClientMcpServer>);

    /// Creates a new client MCP debug bridge handle for the given platform label.
    ///
    /// Returns a heap-allocated handle that must be destroyed with
    /// [`mumbo_core_mcp_destroy`].
    ///
    /// # Safety
    ///
    /// `platform` must be either null (defaults to `"desktop"`) or a valid
    /// pointer to a NUL-terminated UTF-8 C string for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_mcp_create(
        platform: *const c_char,
    ) -> *mut ClientMcpHandle {
        let label = if platform.is_null() {
            "desktop"
        } else {
            match CStr::from_ptr(platform).to_str() {
                Ok(s) if !s.trim().is_empty() => s.trim(),
                _ => "desktop",
            }
        };
        let handle = Box::new(ClientMcpHandle(Mutex::new(mcp::ClientMcpServer::new(
            label,
        ))));
        Box::into_raw(handle)
    }

    /// Dispatches a JSON-RPC 2.0 MCP request string against `handle`.
    ///
    /// Returns null for null pointers, invalid UTF-8, or JSON-RPC notifications
    /// that require no reply. Free non-null results with [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// `handle` must be null or a live pointer returned by [`mumbo_core_mcp_create`].
    /// `request_json` must be null or a valid pointer to a NUL-terminated UTF-8
    /// C string for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_mcp_handle_json(
        handle: *mut ClientMcpHandle,
        request_json: *const c_char,
    ) -> *mut c_char {
        if handle.is_null() || request_json.is_null() {
            return std::ptr::null_mut();
        }
        let Ok(raw) = CStr::from_ptr(request_json).to_str() else {
            return std::ptr::null_mut();
        };
        let Ok(mut guard) = (*handle).0.lock() else {
            return std::ptr::null_mut();
        };
        let Some(response) = guard.handle_json(raw) else {
            return std::ptr::null_mut();
        };
        match CString::new(response) {
            Ok(cstr) => cstr.into_raw(),
            Err(_) => std::ptr::null_mut(),
        }
    }

    /// Status code indicating success for `mumbo_core_next_reconnect_delay_ms`.
    pub const MUMBO_CORE_OK: i32 = 0;
    /// Status code indicating a required pointer argument was null.
    pub const MUMBO_CORE_ERR_NULL: i32 = -1;
    /// Status code indicating `attempt` is 0 or exceeds `max_attempts`.
    pub const MUMBO_CORE_ERR_EXHAUSTED: i32 = -2;
    /// Status code indicating an internal panic was caught at the FFI boundary.
    pub const MUMBO_CORE_ERR_INTERNAL: i32 = -5;
    /// Status code indicating platform secure storage is temporarily locked
    /// (aligned with Apple Keychain `errSecInteractionNotAllowed`).
    pub const MUMBO_CRED_ERR_LOCKED: i32 = -10;

    /// C callback table allowing native desktop hosts (Windows Credential Manager,
    /// Linux Secret Service) to back [`credentials::SecureCredentialStore`].
    #[repr(C)]
    pub struct MumboCredentialStoreCallbacks {
        pub context: *mut std::ffi::c_void,
        pub save: Option<
            unsafe extern "C" fn(
                ctx: *mut std::ffi::c_void,
                account_key: *const c_char,
                data: *const u8,
                len: usize,
            ) -> i32,
        >,
        pub load: Option<
            unsafe extern "C" fn(
                ctx: *mut std::ffi::c_void,
                account_key: *const c_char,
                out_data: *mut *mut u8,
                out_len: *mut usize,
            ) -> i32,
        >,
        pub delete: Option<
            unsafe extern "C" fn(ctx: *mut std::ffi::c_void, account_key: *const c_char) -> i32,
        >,
        pub free_bytes:
            Option<unsafe extern "C" fn(ctx: *mut std::ffi::c_void, data: *mut u8, len: usize)>,
    }

    /// Opaque handle owning a thread-safe [`credentials::ResolvedIdentityCache`].
    pub struct ResolvedIdentityCacheHandle(Mutex<credentials::ResolvedIdentityCache>);

    /// Builds a canonical, collision-free credential account key
    /// (`scheme://host[:port][/path]#<kind>`) for the given server URL and kind.
    ///
    /// Returns null on invalid URL, unknown kind, null pointer, invalid UTF-8, or panic.
    /// Free non-null results with [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// `server_url_utf8` and `kind_utf8` must be null or valid pointers to
    /// NUL-terminated UTF-8 C strings for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_credential_account_key(
        server_url_utf8: *const c_char,
        kind_utf8: *const c_char,
    ) -> *mut c_char {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if server_url_utf8.is_null() || kind_utf8.is_null() {
                return std::ptr::null_mut();
            }
            let Ok(raw_url) = CStr::from_ptr(server_url_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let Ok(raw_kind) = CStr::from_ptr(kind_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let Some(kind) = credentials::CredentialKind::parse(raw_kind) else {
                return std::ptr::null_mut();
            };
            let Ok(key) = credentials::CredentialKey::new(raw_url, kind) else {
                return std::ptr::null_mut();
            };
            match CString::new(key.account_string()) {
                Ok(cstr) => cstr.into_raw(),
                Err(_) => std::ptr::null_mut(),
            }
        }));
        result.unwrap_or(std::ptr::null_mut())
    }

    /// Creates a new session-scoped [`credentials::ResolvedIdentityCache`] handle.
    /// Free with [`mumbo_core_identity_cache_destroy`].
    #[no_mangle]
    pub extern "C" fn mumbo_core_identity_cache_create() -> *mut ResolvedIdentityCacheHandle {
        std::panic::catch_unwind(|| {
            Box::into_raw(Box::new(ResolvedIdentityCacheHandle(Mutex::new(
                credentials::ResolvedIdentityCache::new(),
            ))))
        })
        .unwrap_or(std::ptr::null_mut())
    }

    /// Stores a secret-free JSON [`credentials::ResolvedIdentitySummary`] inside `handle`.
    ///
    /// # Safety
    ///
    /// `handle` must be null or returned by [`mumbo_core_identity_cache_create`].
    /// `summary_json` must be null or a valid NUL-terminated UTF-8 C string.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_identity_cache_store_json(
        handle: *mut ResolvedIdentityCacheHandle,
        summary_json: *const c_char,
    ) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if handle.is_null() || summary_json.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let Ok(raw) = CStr::from_ptr(summary_json).to_str() else {
                return MUMBO_CORE_ERR_EXHAUSTED;
            };
            let Ok(summary) = serde_json::from_str::<credentials::ResolvedIdentitySummary>(raw)
            else {
                return MUMBO_CORE_ERR_EXHAUSTED;
            };
            let Ok(mut guard) = (*handle).0.lock() else {
                return MUMBO_CORE_ERR_INTERNAL;
            };
            if guard.store(summary) {
                MUMBO_CORE_OK
            } else {
                MUMBO_CORE_ERR_EXHAUSTED
            }
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }

    /// Returns the cached secret-free JSON [`credentials::ResolvedIdentitySummary`]
    /// for `server_url_utf8`, or null if absent/invalid.
    /// Free non-null results with [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// `handle` must be null or returned by [`mumbo_core_identity_cache_create`].
    /// `server_url_utf8` must be null or a valid NUL-terminated UTF-8 C string.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_identity_cache_get_json(
        handle: *mut ResolvedIdentityCacheHandle,
        server_url_utf8: *const c_char,
    ) -> *mut c_char {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if handle.is_null() || server_url_utf8.is_null() {
                return std::ptr::null_mut();
            }
            let Ok(raw_url) = CStr::from_ptr(server_url_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let Ok(guard) = (*handle).0.lock() else {
                return std::ptr::null_mut();
            };
            let Some(summary) = guard.get(raw_url) else {
                return std::ptr::null_mut();
            };
            into_raw_json(summary)
        }));
        result.unwrap_or(std::ptr::null_mut())
    }

    /// Marks the cached identity for `server_url_utf8` as waiting on a locked vault.
    ///
    /// # Safety
    ///
    /// `handle` must be null or returned by [`mumbo_core_identity_cache_create`].
    /// `server_url_utf8` must be null or a valid NUL-terminated UTF-8 C string.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_identity_cache_set_locked(
        handle: *mut ResolvedIdentityCacheHandle,
        server_url_utf8: *const c_char,
        locked: bool,
    ) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if handle.is_null() || server_url_utf8.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let Ok(raw_url) = CStr::from_ptr(server_url_utf8).to_str() else {
                return MUMBO_CORE_ERR_EXHAUSTED;
            };
            let Ok(mut guard) = (*handle).0.lock() else {
                return MUMBO_CORE_ERR_INTERNAL;
            };
            if guard.set_locked(raw_url, locked) {
                MUMBO_CORE_OK
            } else {
                MUMBO_CORE_ERR_EXHAUSTED
            }
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }

    /// Removes the cached identity for `server_url_utf8`.
    ///
    /// # Safety
    ///
    /// `handle` must be null or returned by [`mumbo_core_identity_cache_create`].
    /// `server_url_utf8` must be null or a valid NUL-terminated UTF-8 C string.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_identity_cache_remove(
        handle: *mut ResolvedIdentityCacheHandle,
        server_url_utf8: *const c_char,
    ) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if handle.is_null() || server_url_utf8.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let Ok(raw_url) = CStr::from_ptr(server_url_utf8).to_str() else {
                return MUMBO_CORE_ERR_EXHAUSTED;
            };
            let Ok(mut guard) = (*handle).0.lock() else {
                return MUMBO_CORE_ERR_INTERNAL;
            };
            guard.remove(raw_url);
            MUMBO_CORE_OK
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }

    /// Destroys a handle returned by [`mumbo_core_identity_cache_create`].
    ///
    /// # Safety
    ///
    /// `handle` must be null or a live pointer returned by
    /// [`mumbo_core_identity_cache_create`], and must not be freed more than once.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_identity_cache_destroy(
        handle: *mut ResolvedIdentityCacheHandle,
    ) {
        if !handle.is_null() {
            drop(Box::from_raw(handle));
        }
    }

    /// Computes the deterministic reconnect backoff delay in milliseconds for a
    /// 1-based retry `attempt` using bounded exponential backoff with symmetric jitter.
    ///
    /// Returns `0` on success (writing the delay to `*out_delay_ms`), `-1` if
    /// `out_delay_ms` is null, `-2` if `attempt == 0` or `attempt > max_attempts`,
    /// or `-5` if an internal panic is caught.
    ///
    /// # Safety
    ///
    /// `out_delay_ms` must be either null or a valid, aligned, writable pointer
    /// to a `u64` for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_next_reconnect_delay_ms(
        base_delay_ms: f64,
        multiplier: f64,
        max_delay_ms: f64,
        max_attempts: u32,
        jitter_fraction: f64,
        attempt: u32,
        jitter_unit: f64,
        out_delay_ms: *mut u64,
    ) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if out_delay_ms.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let policy = recovery::ReconnectPolicy::new(
                base_delay_ms,
                multiplier,
                max_delay_ms,
                max_attempts,
                jitter_fraction,
            );
            match policy.checked_delay_ms(attempt, jitter_unit) {
                Some(delay) => {
                    *out_delay_ms = delay;
                    MUMBO_CORE_OK
                }
                None => MUMBO_CORE_ERR_EXHAUSTED,
            }
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }

    /// Validates a JSON `mumbo.channel.switch` RPC payload and returns a
    /// heap-allocated JSON [`channel_switch::ChannelSwitchAck`] string.
    ///
    /// The returned JSON never contains the raw JWT token.
    /// Returns null on null `payload_json`, invalid UTF-8 in any non-null string
    /// argument, malformed `seen_request_ids_json`, or internal panic.
    /// Free non-null results with [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// Each non-null pointer argument must be a valid pointer to a NUL-terminated
    /// C string for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_validate_channel_switch_json(
        payload_json: *const c_char,
        active_room_name: *const c_char,
        active_server_url: *const c_char,
        now_unix_ms: i64,
        seen_request_ids_json: *const c_char,
    ) -> *mut c_char {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if payload_json.is_null() {
                return std::ptr::null_mut();
            }
            let Ok(raw_payload) = CStr::from_ptr(payload_json).to_str() else {
                return std::ptr::null_mut();
            };

            let room = if active_room_name.is_null() {
                None
            } else {
                let Ok(s) = CStr::from_ptr(active_room_name).to_str() else {
                    return std::ptr::null_mut();
                };
                if s.trim().is_empty() {
                    None
                } else {
                    Some(s)
                }
            };

            let server_url = if active_server_url.is_null() {
                None
            } else {
                let Ok(s) = CStr::from_ptr(active_server_url).to_str() else {
                    return std::ptr::null_mut();
                };
                if s.trim().is_empty() {
                    None
                } else {
                    Some(s)
                }
            };

            let seen_ids: Vec<String> = if seen_request_ids_json.is_null() {
                Vec::new()
            } else {
                let Ok(s) = CStr::from_ptr(seen_request_ids_json).to_str() else {
                    return std::ptr::null_mut();
                };
                if s.trim().is_empty() {
                    Vec::new()
                } else {
                    let Ok(parsed) = serde_json::from_str::<Vec<String>>(s) else {
                        return std::ptr::null_mut();
                    };
                    parsed
                }
            };

            let capacity = seen_ids
                .len()
                .saturating_add(1)
                .max(channel_switch::DEFAULT_MAX_REMEMBERED_REQUESTS);
            let mut validator = channel_switch::ChannelSwitchValidator::new(
                channel_switch::MAX_CHANNEL_SWITCH_TTL_MS,
                channel_switch::DEFAULT_MAX_CLOCK_SKEW_MS,
                capacity,
            );
            for id in seen_ids {
                validator.remember_request_id(id);
            }

            let ack = match validator.validate(raw_payload, room, server_url, now_unix_ms) {
                Ok(cmd) => channel_switch::ChannelSwitchAck::accepted(&cmd),
                Err(err) => {
                    let req_id = serde_json::from_str::<serde_json::Value>(raw_payload)
                        .ok()
                        .and_then(|v| v.get("request_id")?.as_str().map(str::to_owned))
                        .unwrap_or_default();
                    channel_switch::ChannelSwitchAck::rejected(req_id, &err)
                }
            };
            into_raw_json(&ack)
        }));
        result.unwrap_or(std::ptr::null_mut())
    }

    /// Parses and validates a dual-track Mumbo deep link (`mumbo://join?...` or
    /// `https://<host>/join?...`) and returns a heap-allocated JSON
    /// [`DeepLinkParseResult`] string (strictly redacted; never echoes rejected
    /// secret values or raw URLs).
    ///
    /// Returns null on null pointer, invalid UTF-8, or internal panic.
    /// Free non-null results with [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// `raw_url_utf8` must be either null or a valid pointer to a NUL-terminated
    /// C string for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_parse_deep_link_json(
        raw_url_utf8: *const c_char,
    ) -> *mut c_char {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if raw_url_utf8.is_null() {
                return std::ptr::null_mut();
            }
            let Ok(raw_url) = CStr::from_ptr(raw_url_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let payload = match parse_deep_link(raw_url) {
                Ok(link) => DeepLinkParseResult {
                    ok: true,
                    server_url: Some(link.server_url),
                    channel_id: link.channel_id,
                    channel_path: link.channel_path,
                    invite: link.invite,
                    display_name: link.display_name,
                    error_code: None,
                    message: None,
                },
                Err(err) => DeepLinkParseResult {
                    ok: false,
                    server_url: None,
                    channel_id: None,
                    channel_path: None,
                    invite: None,
                    display_name: None,
                    error_code: Some(err.code().to_string()),
                    message: Some(err.to_string()),
                },
            };
            into_raw_json(&payload)
        }));
        result.unwrap_or(std::ptr::null_mut())
    }

    /// Validates whether `id_utf8` matches the canonical attachment ID format
    /// (`^att_[0-9a-f]{32}$`, lowercase hex only).
    ///
    /// Returns `false` on null pointers, invalid UTF-8, malformed IDs, or internal panic.
    ///
    /// # Safety
    ///
    /// `id_utf8` must be either null or a valid pointer to a NUL-terminated
    /// UTF-8 C string for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_validate_attachment_id(id_utf8: *const c_char) -> bool {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if id_utf8.is_null() {
                return false;
            }
            let Ok(raw_id) = CStr::from_ptr(id_utf8).to_str() else {
                return false;
            };
            attachments::is_valid_attachment_id(raw_id)
        }));
        result.unwrap_or(false)
    }

    /// Sniffs the image MIME type from raw magic bytes and returns a static
    /// NUL-terminated UTF-8 string (`"image/png"`, `"image/jpeg"`, `"image/webp"`,
    /// or `"image/gif"`).
    ///
    /// Returns null for null pointers, empty/truncated/unrecognized buffers,
    /// lengths exceeding `isize::MAX`, SVG/HTML/executables, or internal panic.
    /// The caller must NOT free the returned pointer.
    ///
    /// # Safety
    ///
    /// If `data` is non-null and `0 < len <= isize::MAX`, `data` must point to
    /// at least `len` contiguous, initialized, readable bytes for the duration
    /// of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_sniff_image_mime(
        data: *const u8,
        len: usize,
    ) -> *const c_char {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if data.is_null() || len == 0 || len > isize::MAX as usize {
                return std::ptr::null();
            }
            let bytes = std::slice::from_raw_parts(data, len);
            match attachments::sniff_image_mime(bytes) {
                Some("image/png") => c"image/png".as_ptr(),
                Some("image/jpeg") => c"image/jpeg".as_ptr(),
                Some("image/webp") => c"image/webp".as_ptr(),
                Some("image/gif") => c"image/gif".as_ptr(),
                _ => std::ptr::null(),
            }
        }));
        result.unwrap_or(std::ptr::null())
    }

    /// Destroys a handle previously returned by [`mumbo_core_mcp_create`].
    ///
    /// # Safety
    ///
    /// `handle` must be null or a valid pointer returned by
    /// [`mumbo_core_mcp_create`], and must not be destroyed more than once.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_mcp_destroy(handle: *mut ClientMcpHandle) {
        if !handle.is_null() {
            drop(Box::from_raw(handle));
        }
    }

    /// Status code indicating invalid UTF-8, malformed manifest, or rejected path/identifier.
    pub const MUMBO_CORE_ERR_INVALID_INPUT: i32 = -10;
    /// Status code indicating the requested model or file was not found.
    pub const MUMBO_CORE_ERR_NOT_FOUND: i32 = -11;
    /// Status code indicating a SHA-256 digest or byte-length verification failure.
    pub const MUMBO_CORE_ERR_CHECKSUM: i32 = -12;
    /// Status code indicating the cache byte quota was exceeded.
    pub const MUMBO_CORE_ERR_QUOTA: i32 = -13;
    /// Status code indicating the model is actively pinned and cannot be uninstalled.
    pub const MUMBO_CORE_ERR_IN_USE: i32 = -14;
    /// Status code indicating a filesystem or transport I/O error.
    pub const MUMBO_CORE_ERR_IO: i32 = -15;

    /// Opaque handle owning a thread-safe [`model_registry::ModelRegistry`] instance.
    pub struct ModelRegistryHandle(Mutex<model_registry::ModelRegistry>);

    fn map_model_registry_error(err: &model_registry::ModelRegistryError) -> i32 {
        match err {
            model_registry::ModelRegistryError::InvalidManifest(_)
            | model_registry::ModelRegistryError::PathTraversal => MUMBO_CORE_ERR_INVALID_INPUT,
            model_registry::ModelRegistryError::NotFound => MUMBO_CORE_ERR_NOT_FOUND,
            model_registry::ModelRegistryError::ChecksumMismatch
            | model_registry::ModelRegistryError::SizeMismatch => MUMBO_CORE_ERR_CHECKSUM,
            model_registry::ModelRegistryError::CacheQuotaExceeded => MUMBO_CORE_ERR_QUOTA,
            model_registry::ModelRegistryError::ModelInUse => MUMBO_CORE_ERR_IN_USE,
            model_registry::ModelRegistryError::MirrorExhausted
            | model_registry::ModelRegistryError::Cancelled
            | model_registry::ModelRegistryError::IoError(_) => MUMBO_CORE_ERR_IO,
        }
    }

    /// Creates a new [`model_registry::ModelRegistry`] handle backed by `cache_dir_utf8`
    /// with a byte quota of `max_cache_bytes`.
    ///
    /// Returns null on null pointer, invalid UTF-8, invalid directory, I/O error, or panic.
    /// Free non-null handles with [`mumbo_core_model_registry_destroy`].
    ///
    /// # Safety
    ///
    /// `cache_dir_utf8` must be null or a valid pointer to a NUL-terminated UTF-8 C string.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_model_registry_create(
        cache_dir_utf8: *const c_char,
        max_cache_bytes: u64,
    ) -> *mut ModelRegistryHandle {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if cache_dir_utf8.is_null() {
                return std::ptr::null_mut();
            }
            let Ok(cache_dir) = CStr::from_ptr(cache_dir_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let Ok(registry) = model_registry::ModelRegistry::new(cache_dir, max_cache_bytes)
            else {
                return std::ptr::null_mut();
            };
            Box::into_raw(Box::new(ModelRegistryHandle(Mutex::new(registry))))
        }));
        result.unwrap_or(std::ptr::null_mut())
    }

    /// Destroys a handle previously returned by [`mumbo_core_model_registry_create`].
    ///
    /// # Safety
    ///
    /// `handle` must be null or a live pointer returned by
    /// [`mumbo_core_model_registry_create`], and must not be destroyed more than once.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_model_registry_destroy(handle: *mut ModelRegistryHandle) {
        let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if !handle.is_null() {
                drop(Box::from_raw(handle));
            }
        }));
    }

    /// Parses, validates, and activates a voice model manifest JSON string on `handle`.
    ///
    /// # Safety
    ///
    /// `handle` must be null or returned by [`mumbo_core_model_registry_create`].
    /// `manifest_json` must be null or a valid NUL-terminated UTF-8 C string.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_model_registry_load_manifest_json(
        handle: *mut ModelRegistryHandle,
        manifest_json: *const c_char,
    ) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if handle.is_null() || manifest_json.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let Ok(raw_json) = CStr::from_ptr(manifest_json).to_str() else {
                return MUMBO_CORE_ERR_INVALID_INPUT;
            };
            let Ok(mut guard) = (*handle).0.lock() else {
                return MUMBO_CORE_ERR_INTERNAL;
            };
            match guard.load_manifest_json(raw_json) {
                Ok(()) => MUMBO_CORE_OK,
                Err(err) => map_model_registry_error(&err),
            }
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }

    /// Returns a heap-allocated JSON array of [`model_registry::ModelStatus`] objects
    /// for all models in the currently loaded manifest.
    ///
    /// Returns null on null handle, poisoned mutex, or internal panic.
    /// Free non-null results with [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// `handle` must be null or returned by [`mumbo_core_model_registry_create`].
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_model_registry_list_json(
        handle: *const ModelRegistryHandle,
    ) -> *mut c_char {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if handle.is_null() {
                return std::ptr::null_mut();
            }
            let Ok(guard) = (*handle).0.lock() else {
                return std::ptr::null_mut();
            };
            let list = guard.list_statuses();
            into_raw_json(&list)
        }));
        result.unwrap_or(std::ptr::null_mut())
    }

    /// Returns a heap-allocated JSON [`model_registry::ModelStatus`] object for
    /// `model_id_utf8`, or null if absent/invalid.
    ///
    /// Free non-null results with [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// `handle` must be null or returned by [`mumbo_core_model_registry_create`].
    /// `model_id_utf8` must be null or a valid NUL-terminated UTF-8 C string.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_model_registry_get_status_json(
        handle: *const ModelRegistryHandle,
        model_id_utf8: *const c_char,
    ) -> *mut c_char {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if handle.is_null() || model_id_utf8.is_null() {
                return std::ptr::null_mut();
            }
            let Ok(model_id) = CStr::from_ptr(model_id_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let Ok(guard) = (*handle).0.lock() else {
                return std::ptr::null_mut();
            };
            let Ok(status) = guard.get_status(model_id) else {
                return std::ptr::null_mut();
            };
            into_raw_json(&status)
        }));
        result.unwrap_or(std::ptr::null_mut())
    }

    /// Verifies the SHA-256 digest of the file at `path_utf8` in constant time
    /// against `expected_sha256_hex` (64 lowercase hex characters).
    ///
    /// # Safety
    ///
    /// `path_utf8` and `expected_sha256_hex` must be null or valid NUL-terminated
    /// UTF-8 C strings.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_model_registry_verify_sha256_file(
        path_utf8: *const c_char,
        expected_sha256_hex: *const c_char,
    ) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if path_utf8.is_null() || expected_sha256_hex.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let Ok(path_str) = CStr::from_ptr(path_utf8).to_str() else {
                return MUMBO_CORE_ERR_INVALID_INPUT;
            };
            let Ok(expected) = CStr::from_ptr(expected_sha256_hex).to_str() else {
                return MUMBO_CORE_ERR_INVALID_INPUT;
            };
            match model_registry::verify_sha256_file(std::path::Path::new(path_str), expected) {
                Ok(()) => MUMBO_CORE_OK,
                Err(err) => map_model_registry_error(&err),
            }
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }

    /// Atomically installs `model_id_utf8` from a pre-downloaded local file at
    /// `source_path_utf8`, verifying exact size, SHA-256 digest, and cache quota.
    ///
    /// # Safety
    ///
    /// `handle` must be null or returned by [`mumbo_core_model_registry_create`].
    /// `model_id_utf8` and `source_path_utf8` must be null or valid NUL-terminated
    /// UTF-8 C strings.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_model_registry_install_from_file(
        handle: *mut ModelRegistryHandle,
        model_id_utf8: *const c_char,
        source_path_utf8: *const c_char,
    ) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if handle.is_null() || model_id_utf8.is_null() || source_path_utf8.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let Ok(model_id) = CStr::from_ptr(model_id_utf8).to_str() else {
                return MUMBO_CORE_ERR_INVALID_INPUT;
            };
            let Ok(source_path) = CStr::from_ptr(source_path_utf8).to_str() else {
                return MUMBO_CORE_ERR_INVALID_INPUT;
            };
            let Ok(mut guard) = (*handle).0.lock() else {
                return MUMBO_CORE_ERR_INTERNAL;
            };
            match guard.install_from_file(model_id, std::path::Path::new(source_path)) {
                Ok(_) => MUMBO_CORE_OK,
                Err(err) => map_model_registry_error(&err),
            }
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }

    /// Uninstalls `model_id_utf8` if it is installed and not actively pinned.
    ///
    /// # Safety
    ///
    /// `handle` must be null or returned by [`mumbo_core_model_registry_create`].
    /// `model_id_utf8` must be null or a valid NUL-terminated UTF-8 C string.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_model_registry_uninstall(
        handle: *mut ModelRegistryHandle,
        model_id_utf8: *const c_char,
    ) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if handle.is_null() || model_id_utf8.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let Ok(model_id) = CStr::from_ptr(model_id_utf8).to_str() else {
                return MUMBO_CORE_ERR_INVALID_INPUT;
            };
            let Ok(mut guard) = (*handle).0.lock() else {
                return MUMBO_CORE_ERR_INTERNAL;
            };
            match guard.uninstall(model_id) {
                Ok(()) => MUMBO_CORE_OK,
                Err(err) => map_model_registry_error(&err),
            }
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }

    /// Updates the cache byte limit and evicts unpinned installed models in LRU order.
    ///
    /// # Safety
    ///
    /// `handle` must be null or returned by [`mumbo_core_model_registry_create`].
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_model_registry_set_cache_limit(
        handle: *mut ModelRegistryHandle,
        max_cache_bytes: u64,
    ) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if handle.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let Ok(mut guard) = (*handle).0.lock() else {
                return MUMBO_CORE_ERR_INTERNAL;
            };
            match guard.set_cache_limit(max_cache_bytes) {
                Ok(_) => MUMBO_CORE_OK,
                Err(err) => map_model_registry_error(&err),
            }
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }

    /// Resolves and verifies the local filesystem path for an installed model.
    ///
    /// Returns null on null pointers, invalid UTF-8, missing/tampered file, or panic.
    /// Free non-null results with [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// `handle` must be null or returned by [`mumbo_core_model_registry_create`].
    /// `model_id_utf8` must be null or a valid NUL-terminated UTF-8 C string.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_model_registry_get_resolved_path(
        handle: *const ModelRegistryHandle,
        model_id_utf8: *const c_char,
    ) -> *mut c_char {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if handle.is_null() || model_id_utf8.is_null() {
                return std::ptr::null_mut();
            }
            let Ok(model_id) = CStr::from_ptr(model_id_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let Ok(guard) = (*handle).0.lock() else {
                return std::ptr::null_mut();
            };
            let Ok(path) = guard.resolved_model_path_readonly(model_id, true) else {
                return std::ptr::null_mut();
            };
            let Some(path_str) = path.to_str() else {
                return std::ptr::null_mut();
            };
            match CString::new(path_str) {
                Ok(cstr) => cstr.into_raw(),
                Err(_) => std::ptr::null_mut(),
            }
        }));
        result.unwrap_or(std::ptr::null_mut())
    }

    fn map_update_manifest_error(err: &update::UpdateManifestError) -> i32 {
        match err {
            update::UpdateManifestError::NotFound => MUMBO_CORE_ERR_NOT_FOUND,
            update::UpdateManifestError::SizeMismatch
            | update::UpdateManifestError::ChecksumMismatch => MUMBO_CORE_ERR_CHECKSUM,
            update::UpdateManifestError::IoError(_) => MUMBO_CORE_ERR_IO,
            update::UpdateManifestError::InvalidJson(_)
            | update::UpdateManifestError::InvalidSchema(_)
            | update::UpdateManifestError::InvalidSemVer(_)
            | update::UpdateManifestError::InvalidUrl(_)
            | update::UpdateManifestError::InvalidFilename(_)
            | update::UpdateManifestError::InvalidChecksum(_)
            | update::UpdateManifestError::InvalidSize(_)
            | update::UpdateManifestError::DuplicateArtifact
            | update::UpdateManifestError::DuplicateMirrorUrl
            | update::UpdateManifestError::PathTraversal => MUMBO_CORE_ERR_INVALID_INPUT,
        }
    }

    /// Parses and validates `manifest_json`, evaluates it against
    /// `(current_version_utf8, channel_utf8, platform_utf8, arch_utf8)`, and
    /// returns a heap-allocated JSON [`update::UpdateCheckResult`] string.
    ///
    /// Returns null on null pointers, invalid UTF-8, invalid manifest/enums/version,
    /// or internal panic. Free non-null results with [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// Each non-null pointer argument must be a valid pointer to a NUL-terminated
    /// UTF-8 C string for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_update_check_json(
        manifest_json: *const c_char,
        current_version_utf8: *const c_char,
        channel_utf8: *const c_char,
        platform_utf8: *const c_char,
        arch_utf8: *const c_char,
    ) -> *mut c_char {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if manifest_json.is_null()
                || current_version_utf8.is_null()
                || channel_utf8.is_null()
                || platform_utf8.is_null()
                || arch_utf8.is_null()
            {
                return std::ptr::null_mut();
            }
            let Ok(raw_manifest) = CStr::from_ptr(manifest_json).to_str() else {
                return std::ptr::null_mut();
            };
            let Ok(current_version) = CStr::from_ptr(current_version_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let Ok(raw_channel) = CStr::from_ptr(channel_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let Ok(raw_platform) = CStr::from_ptr(platform_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let Ok(raw_arch) = CStr::from_ptr(arch_utf8).to_str() else {
                return std::ptr::null_mut();
            };

            let Some(channel) = update::UpdateChannel::parse(raw_channel) else {
                return std::ptr::null_mut();
            };
            let Some(platform) = update::UpdatePlatform::parse(raw_platform) else {
                return std::ptr::null_mut();
            };
            let Some(arch) = update::UpdateArch::parse(raw_arch) else {
                return std::ptr::null_mut();
            };
            let Ok(manifest) = update::parse_and_validate_update_manifest_json(raw_manifest) else {
                return std::ptr::null_mut();
            };
            let Ok(check) =
                update::evaluate_update(&manifest, current_version, channel, platform, arch)
            else {
                return std::ptr::null_mut();
            };
            into_raw_json(&check)
        }));
        result.unwrap_or(std::ptr::null_mut())
    }

    /// Compares two SemVer 2.0.0 strings and writes `-1`, `0`, or `1` to `*out_cmp`.
    ///
    /// Returns `MUMBO_CORE_OK` on success, `MUMBO_CORE_ERR_NULL` if any pointer is null,
    /// `MUMBO_CORE_ERR_INVALID_INPUT` on invalid UTF-8 or SemVer syntax, or
    /// `MUMBO_CORE_ERR_INTERNAL` if an internal panic is caught.
    ///
    /// # Safety
    ///
    /// `lhs_utf8` and `rhs_utf8` must be null or valid pointers to NUL-terminated
    /// UTF-8 C strings. `out_cmp` must be null or a valid, aligned, writable pointer
    /// to an `i32` for the duration of the call.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_update_compare_semver(
        lhs_utf8: *const c_char,
        rhs_utf8: *const c_char,
        out_cmp: *mut i32,
    ) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if lhs_utf8.is_null() || rhs_utf8.is_null() || out_cmp.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let Ok(lhs) = CStr::from_ptr(lhs_utf8).to_str() else {
                return MUMBO_CORE_ERR_INVALID_INPUT;
            };
            let Ok(rhs) = CStr::from_ptr(rhs_utf8).to_str() else {
                return MUMBO_CORE_ERR_INVALID_INPUT;
            };
            match update::compare_semver(lhs, rhs) {
                Ok(std::cmp::Ordering::Less) => {
                    *out_cmp = -1;
                    MUMBO_CORE_OK
                }
                Ok(std::cmp::Ordering::Equal) => {
                    *out_cmp = 0;
                    MUMBO_CORE_OK
                }
                Ok(std::cmp::Ordering::Greater) => {
                    *out_cmp = 1;
                    MUMBO_CORE_OK
                }
                Err(err) => map_update_manifest_error(&err),
            }
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }

    /// Validates that `url_utf8` is a canonical HTTPS-only URL without embedded
    /// userinfo, whitespace, or control characters.
    ///
    /// Returns `MUMBO_CORE_OK`, `MUMBO_CORE_ERR_NULL`, `MUMBO_CORE_ERR_INVALID_INPUT`,
    /// or `MUMBO_CORE_ERR_INTERNAL`.
    ///
    /// # Safety
    ///
    /// `url_utf8` must be null or a valid pointer to a NUL-terminated UTF-8 C string.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_update_validate_url(url_utf8: *const c_char) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if url_utf8.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let Ok(url) = CStr::from_ptr(url_utf8).to_str() else {
                return MUMBO_CORE_ERR_INVALID_INPUT;
            };
            if is_valid_https_mirror_url(url) {
                MUMBO_CORE_OK
            } else {
                MUMBO_CORE_ERR_INVALID_INPUT
            }
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }

    /// Resolves the update manifest HTTPS URL for `channel_utf8`, honoring a
    /// non-empty `custom_override_url_utf8` if valid.
    ///
    /// Returns a heap-allocated NUL-terminated UTF-8 URL string, or null on
    /// invalid input or internal panic. Free non-null results with
    /// [`mumbo_core_free_string`].
    ///
    /// # Safety
    ///
    /// Each non-null pointer argument must be a valid pointer to a NUL-terminated
    /// UTF-8 C string for the duration of the call. `custom_override_url_utf8` may
    /// be null or empty.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_update_resolve_manifest_url(
        default_base_url_utf8: *const c_char,
        channel_utf8: *const c_char,
        custom_override_url_utf8: *const c_char,
    ) -> *mut c_char {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if default_base_url_utf8.is_null() || channel_utf8.is_null() {
                return std::ptr::null_mut();
            }
            let Ok(default_base_url) = CStr::from_ptr(default_base_url_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let Ok(raw_channel) = CStr::from_ptr(channel_utf8).to_str() else {
                return std::ptr::null_mut();
            };
            let Some(channel) = update::UpdateChannel::parse(raw_channel) else {
                return std::ptr::null_mut();
            };
            let custom_override = if custom_override_url_utf8.is_null() {
                None
            } else {
                let Ok(s) = CStr::from_ptr(custom_override_url_utf8).to_str() else {
                    return std::ptr::null_mut();
                };
                Some(s)
            };
            let Ok(resolved) =
                update::resolve_manifest_url(default_base_url, channel, custom_override)
            else {
                return std::ptr::null_mut();
            };
            match CString::new(resolved) {
                Ok(cstr) => cstr.into_raw(),
                Err(_) => std::ptr::null_mut(),
            }
        }));
        result.unwrap_or(std::ptr::null_mut())
    }

    /// Verifies that the regular (non-symlink) file at `path_utf8` matches
    /// `expected_size_bytes` and `expected_sha256_hex` in constant time.
    ///
    /// Returns `MUMBO_CORE_OK`, `MUMBO_CORE_ERR_NULL`, `MUMBO_CORE_ERR_INVALID_INPUT`,
    /// `MUMBO_CORE_ERR_NOT_FOUND`, `MUMBO_CORE_ERR_CHECKSUM`, `MUMBO_CORE_ERR_IO`,
    /// or `MUMBO_CORE_ERR_INTERNAL`.
    ///
    /// # Safety
    ///
    /// `path_utf8` and `expected_sha256_hex` must be null or valid pointers to
    /// NUL-terminated UTF-8 C strings.
    #[no_mangle]
    pub unsafe extern "C" fn mumbo_core_update_verify_artifact_file(
        path_utf8: *const c_char,
        expected_size_bytes: u64,
        expected_sha256_hex: *const c_char,
    ) -> i32 {
        let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            if path_utf8.is_null() || expected_sha256_hex.is_null() {
                return MUMBO_CORE_ERR_NULL;
            }
            let Ok(path_str) = CStr::from_ptr(path_utf8).to_str() else {
                return MUMBO_CORE_ERR_INVALID_INPUT;
            };
            let Ok(expected_hex) = CStr::from_ptr(expected_sha256_hex).to_str() else {
                return MUMBO_CORE_ERR_INVALID_INPUT;
            };
            match update::verify_artifact_file(
                std::path::Path::new(path_str),
                expected_size_bytes,
                expected_hex,
            ) {
                Ok(()) => MUMBO_CORE_OK,
                Err(err) => map_update_manifest_error(&err),
            }
        }));
        result.unwrap_or(MUMBO_CORE_ERR_INTERNAL)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_channel(id: &str, parent_id: Option<&str>, name: &str, position: i32) -> Channel {
        Channel {
            id: id.to_string(),
            parent_id: parent_id.map(str::to_string),
            name: name.to_string(),
            description: String::new(),
            position,
            max_users: 0,
            temporary: false,
            has_password: false,
            allow_screen_share: false,
            allow_video: false,
            room_name: format!("mumbo-{id}"),
            e2ee_enabled: false,
            e2ee_mode: default_e2ee_mode(),
            created_at: "2026-01-01T00:00:00Z".to_string(),
            my_permissions: None,
        }
    }

    #[test]
    fn deserializes_control_plane_dtos() {
        let server_json = r#"{
            "name": "Mumbo",
            "version": "0.1.0",
            "protocol_version": "1",
            "livekit_url": "ws://localhost:7880",
            "root_channel_id": "root",
            "channel_count": 2
        }"#;
        let info: ServerInfo = serde_json::from_str(server_json).expect("valid ServerInfo");
        assert_eq!(info.root_channel_id, "root");
        assert_eq!(info.channel_count, 2);

        let token_json = r#"{
            "url": "ws://localhost:7880",
            "token": "jwt-token",
            "channel_id": "root",
            "room_name": "mumbo-root",
            "identity": "alice",
            "display_name": "Alice",
            "expires_at": "2026-12-25T00:00:00Z"
        }"#;
        let token: JoinTokenResponse =
            serde_json::from_str(token_json).expect("valid JoinTokenResponse");
        assert_eq!(token.room_name, "mumbo-root");
        assert_eq!(token.identity, "alice");

        let presence_json = r#"{
            "participants": [
                {
                    "identity": "alice",
                    "display_name": "Alice",
                    "channel_id": "root",
                    "room_name": "mumbo-root",
                    "is_muted": false,
                    "joined_at": "2026-12-24T12:00:00Z"
                }
            ]
        }"#;
        let presence: PresenceResponse =
            serde_json::from_str(presence_json).expect("valid PresenceResponse");
        assert_eq!(presence.participants.len(), 1);
        assert_eq!(presence.participants[0].identity, "alice");
        assert_eq!(presence.participants[0].display_name, "Alice");
        assert_eq!(presence.participants[0].channel_id, "root");
        assert_eq!(presence.participants[0].room_name, "mumbo-root");
        assert!(!presence.participants[0].is_muted);
        assert!(!presence.participants[0].server_muted);
        assert!(!presence.participants[0].server_deafened);
        assert_eq!(presence.participants[0].joined_at, "2026-12-24T12:00:00Z");

        let moderated_presence: PresenceResponse = serde_json::from_str(
            r#"{
                "participants": [
                    {
                        "identity": "bob",
                        "display_name": "Bob",
                        "channel_id": "root",
                        "room_name": "mumbo-root",
                        "is_muted": true,
                        "server_muted": true,
                        "server_deafened": true,
                        "joined_at": "2026-12-24T12:00:00Z"
                    }
                ]
            }"#,
        )
        .expect("valid moderated PresenceResponse");
        assert!(moderated_presence.participants[0].is_muted);
        assert!(moderated_presence.participants[0].server_muted);
        assert!(moderated_presence.participants[0].server_deafened);

        let empty_presence: PresenceResponse =
            serde_json::from_str(r#"{"participants":[]}"#).expect("valid empty PresenceResponse");
        assert!(empty_presence.participants.is_empty());
    }

    #[test]
    fn order_channels_with_pin_hide_promotes_without_duplication() {
        let channels = vec![
            sample_channel("root", None, "Root", 0),
            sample_channel("general", Some("root"), "General", 1),
            sample_channel("music", Some("root"), "Music", 2),
            sample_channel("lofi", Some("music"), "Lo-Fi", 0),
            sample_channel("secret", Some("root"), "Secret", 3),
            sample_channel("secret-sub", Some("secret"), "Secret Sub", 0),
            sample_channel("alpha-pin", Some("root"), "Alpha Pin", 2),
            sample_channel("b-pin", Some("root"), "alpha pin", 2),
        ];

        let pinned: HashSet<String> = ["music", "alpha-pin", "b-pin", "secret"]
            .into_iter()
            .map(str::to_string)
            .collect();
        let hidden: HashSet<String> = ["secret"].into_iter().map(str::to_string).collect();

        // show_hidden = false: secret (and its subtree) excluded from both pinned and tree;
        // music promoted to pinned without duplicating in tree, and its child `lofi` promoted under root.
        let sections = order_channels_with_pin_hide(&channels, &pinned, &hidden, false);
        let pinned_ids: Vec<&str> = sections.pinned.iter().map(|c| c.id.as_str()).collect();
        assert_eq!(pinned_ids, vec!["alpha-pin", "b-pin", "music"]);

        let tree_flat_entries = flatten_channel_tree(&sections.tree);
        let tree_flat: Vec<(&str, usize)> = tree_flat_entries
            .iter()
            .map(|e| (e.channel.id.as_str(), e.depth))
            .collect();
        assert_eq!(tree_flat, vec![("root", 0), ("lofi", 1), ("general", 1)]);

        // show_hidden = true: secret appears once in pinned and secret-sub under root.
        let with_hidden = order_channels_with_pin_hide(&channels, &pinned, &hidden, true);
        let hidden_pinned_ids: Vec<&str> =
            with_hidden.pinned.iter().map(|c| c.id.as_str()).collect();
        assert_eq!(
            hidden_pinned_ids,
            vec!["alpha-pin", "b-pin", "music", "secret"]
        );
        let hidden_tree_entries = flatten_channel_tree(&with_hidden.tree);
        let hidden_tree_ids: Vec<&str> = hidden_tree_entries
            .iter()
            .map(|e| e.channel.id.as_str())
            .collect();
        assert_eq!(
            hidden_tree_ids,
            vec!["root", "lofi", "secret-sub", "general"]
        );

        // Ensure zero duplicate IDs across pinned + tree.
        let mut seen = HashSet::new();
        for ch in with_hidden
            .pinned
            .iter()
            .chain(hidden_tree_entries.iter().map(|e| &e.channel))
        {
            assert!(
                seen.insert(ch.id.as_str()),
                "duplicate channel id {}",
                ch.id
            );
        }
    }

    #[test]
    fn builds_and_flattens_sorted_channel_tree() {
        let channels = vec![
            sample_channel("music", Some("root"), "Music", 2),
            sample_channel("general", Some("root"), "General", 1),
            sample_channel("lofi", Some("music"), "Lo-Fi", 0),
            sample_channel("root", None, "Root", 0),
            sample_channel("orphan", Some("missing"), "Orphan", 1),
        ];

        let tree = build_channel_tree(&channels);
        let top_ids: Vec<&str> = tree.iter().map(|n| n.channel.id.as_str()).collect();
        assert_eq!(top_ids, vec!["root", "orphan"]);

        let root_children: Vec<&str> = tree[0]
            .children
            .iter()
            .map(|n| n.channel.id.as_str())
            .collect();
        assert_eq!(root_children, vec!["general", "music"]);
        assert_eq!(tree[0].children[1].children[0].channel.id, "lofi");

        let flat = flatten_channel_tree(&tree);
        let flat_pairs: Vec<(&str, usize)> = flat
            .iter()
            .map(|e| (e.channel.id.as_str(), e.depth))
            .collect();
        assert_eq!(
            flat_pairs,
            vec![
                ("root", 0),
                ("general", 1),
                ("music", 1),
                ("lofi", 2),
                ("orphan", 0),
            ]
        );
    }

    #[test]
    fn build_channel_tree_breaks_ties_by_id_deterministically() {
        let channels = vec![
            sample_channel("root", None, "Root", 0),
            sample_channel("z", Some("root"), "Zulu", 1),
            sample_channel("b", Some("root"), "alpha", 1),
            sample_channel("a", Some("root"), "Alpha", 1),
            sample_channel("dup-2", Some("root"), "Alpha", 1),
            sample_channel("dup-1", Some("root"), "Alpha", 1),
            sample_channel("first", Some("root"), "Lobby", 0),
        ];

        let tree = build_channel_tree(&channels);
        let root_children: Vec<&str> = tree[0]
            .children
            .iter()
            .map(|n| n.channel.id.as_str())
            .collect();
        assert_eq!(
            root_children,
            vec!["first", "a", "b", "dup-1", "dup-2", "z"]
        );
    }

    #[test]
    fn build_channel_tree_promotes_cyclic_parents_deterministically() {
        let self_cycle = vec![sample_channel("self", Some("self"), "Self", 0)];
        let self_tree = build_channel_tree(&self_cycle);
        assert_eq!(
            flatten_channel_tree(&self_tree)
                .iter()
                .map(|e| (e.channel.id.as_str(), e.depth))
                .collect::<Vec<_>>(),
            vec![("self", 0)]
        );

        let pure_cycle = vec![
            sample_channel("cyc-b", Some("cyc-a"), "Beta", 0),
            sample_channel("cyc-a", Some("cyc-b"), "Alpha", 0),
        ];
        let pure_tree = build_channel_tree(&pure_cycle);
        assert_eq!(
            flatten_channel_tree(&pure_tree)
                .iter()
                .map(|e| (e.channel.id.as_str(), e.depth))
                .collect::<Vec<_>>(),
            vec![("cyc-a", 0), ("cyc-b", 1)]
        );

        let reachable_cycle = vec![
            sample_channel("root", None, "Root", 0),
            sample_channel("a", Some("root"), "A", 0),
            sample_channel("b", Some("a"), "B", 0),
            sample_channel("a", Some("b"), "A-dup", 1),
        ];
        let tree = build_channel_tree(&reachable_cycle);
        let flat = flatten_channel_tree(&tree);
        let pairs: Vec<(&str, usize)> = flat
            .iter()
            .map(|e| (e.channel.id.as_str(), e.depth))
            .collect();
        assert_eq!(pairs, vec![("root", 0), ("a", 1), ("b", 2)]);
    }

    #[test]
    fn filter_channel_tree_matches_channel_description_participants_and_ancestors() {
        let mut games = sample_channel("games", Some("root"), "Games", 0);
        games.description = "Casual evening play".to_string();

        let tree = build_channel_tree(&[
            sample_channel("root", None, "Root", 0),
            games,
            sample_channel("raid", Some("games"), "Raid Night", 0),
            sample_channel("work", Some("root"), "Work", 1),
        ]);
        let empty_terms = HashMap::new();

        assert_eq!(filter_channel_tree(&tree, "", &empty_terms), tree);
        assert_eq!(filter_channel_tree(&tree, "   \t  ", &empty_terms), tree);

        let flat_ids = |nodes: &[ChannelNode]| -> Vec<String> {
            flatten_channel_tree(nodes)
                .into_iter()
                .map(|e| e.channel.id)
                .collect()
        };

        let by_name = filter_channel_tree(&tree, "RAID", &empty_terms);
        assert_eq!(flat_ids(&by_name), vec!["root", "games", "raid"]);

        let by_desc = filter_channel_tree(&tree, "evening", &empty_terms);
        assert_eq!(flat_ids(&by_desc), vec!["root", "games"]);

        let mut terms = HashMap::new();
        terms.insert(
            "work".to_string(),
            vec!["Alice Smith".to_string(), "alice".to_string()],
        );
        let by_participant = filter_channel_tree(&tree, "  AlIcE  ", &terms);
        assert_eq!(flat_ids(&by_participant), vec!["root", "work"]);

        assert!(filter_channel_tree(&tree, "nonexistent", &terms).is_empty());
    }

    #[cfg(feature = "ffi")]
    #[test]
    fn ffi_filter_channel_tree_roundtrip_and_error_handling() {
        use std::ffi::{CStr, CString};
        use std::os::raw::c_char;
        let mut games = sample_channel("games", Some("root"), "Games", 0);
        games.description = "Casual play".to_string();
        let payload = ChannelsResponse {
            channels: vec![
                sample_channel("root", None, "Root", 0),
                games,
                sample_channel("raid", Some("games"), "Raid Night", 0),
                sample_channel("work", Some("root"), "Work", 1),
            ],
        };
        let input = CString::new(serde_json::to_string(&payload).unwrap()).unwrap();
        let empty = CString::new("").unwrap();
        let bad_json = CString::new("{invalid").unwrap();
        let bad_utf8 = CString::new(vec![0xff, 0xfe]).unwrap();
        let query_raid = CString::new("raid").unwrap();
        let query_alice = CString::new("alice").unwrap();
        let terms_json = CString::new(r#"{"work":["Alice Smith","alice"]}"#).unwrap();

        unsafe {
            let call_and_parse = |channels: *const c_char,
                                  query: *const c_char,
                                  terms: *const c_char|
             -> Option<Vec<ChannelNode>> {
                let ptr = ffi::mumbo_core_filter_channel_tree_json(channels, query, terms);
                if ptr.is_null() {
                    return None;
                }
                let s = CStr::from_ptr(ptr).to_str().unwrap().to_owned();
                ffi::mumbo_core_free_string(ptr);
                Some(serde_json::from_str(&s).unwrap())
            };

            // Null / invalid required channels_response_json.
            assert!(call_and_parse(std::ptr::null(), std::ptr::null(), std::ptr::null()).is_none());
            assert!(
                call_and_parse(bad_json.as_ptr(), std::ptr::null(), std::ptr::null()).is_none()
            );
            assert!(
                call_and_parse(bad_utf8.as_ptr(), std::ptr::null(), std::ptr::null()).is_none()
            );

            // Invalid UTF-8 in optional args and malformed participant_terms_json.
            assert!(call_and_parse(input.as_ptr(), bad_utf8.as_ptr(), std::ptr::null()).is_none());
            assert!(call_and_parse(input.as_ptr(), std::ptr::null(), bad_utf8.as_ptr()).is_none());
            assert!(call_and_parse(input.as_ptr(), std::ptr::null(), bad_json.as_ptr()).is_none());

            let flat_ids = |nodes: &[ChannelNode]| -> Vec<String> {
                flatten_channel_tree(nodes)
                    .into_iter()
                    .map(|e| e.channel.id)
                    .collect()
            };

            // Null or empty optional args return full tree.
            let full_null =
                call_and_parse(input.as_ptr(), std::ptr::null(), std::ptr::null()).unwrap();
            let full_empty =
                call_and_parse(input.as_ptr(), empty.as_ptr(), empty.as_ptr()).unwrap();
            assert_eq!(full_null, full_empty);
            assert_eq!(flat_ids(&full_null), vec!["root", "games", "raid", "work"]);

            // Filter by channel name with null participant terms.
            let filtered_name =
                call_and_parse(input.as_ptr(), query_raid.as_ptr(), std::ptr::null()).unwrap();
            assert_eq!(flat_ids(&filtered_name), vec!["root", "games", "raid"]);

            // Filter by participant terms JSON.
            let filtered_participant =
                call_and_parse(input.as_ptr(), query_alice.as_ptr(), terms_json.as_ptr()).unwrap();
            assert_eq!(flat_ids(&filtered_participant), vec!["root", "work"]);
        }
    }

    #[cfg(feature = "ffi")]
    #[test]
    fn ffi_channel_tree_roundtrip_and_null_safety() {
        use std::ffi::{CStr, CString};
        let payload = ChannelsResponse {
            channels: vec![
                sample_channel("root", None, "Root", 0),
                sample_channel("general", Some("root"), "General", 1),
            ],
        };
        let input = CString::new(serde_json::to_string(&payload).unwrap()).unwrap();

        unsafe {
            assert!(ffi::mumbo_core_build_channel_tree_json(std::ptr::null()).is_null());

            let out_ptr = ffi::mumbo_core_build_channel_tree_json(input.as_ptr());
            assert!(!out_ptr.is_null());
            let out_str = CStr::from_ptr(out_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(out_ptr);

            let parsed: Vec<ChannelNode> = serde_json::from_str(&out_str).unwrap();
            assert_eq!(parsed.len(), 1);
            assert_eq!(parsed[0].channel.id, "root");
            assert_eq!(parsed[0].children[0].channel.id, "general");

            let version = CStr::from_ptr(ffi::mumbo_core_version()).to_str().unwrap();
            assert_eq!(version, "0.1.0");

            assert!(ffi::mumbo_core_flatten_channel_tree_json(std::ptr::null()).is_null());
            let bad_json = CString::new("{invalid").unwrap();
            assert!(ffi::mumbo_core_flatten_channel_tree_json(bad_json.as_ptr()).is_null());

            let flat_ptr = ffi::mumbo_core_flatten_channel_tree_json(input.as_ptr());
            assert!(!flat_ptr.is_null());
            let flat_str = CStr::from_ptr(flat_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(flat_ptr);

            let flat_entries: Vec<FlatChannelEntry> = serde_json::from_str(&flat_str).unwrap();
            assert_eq!(flat_entries.len(), 2);
            assert_eq!(flat_entries[0].channel.id, "root");
            assert_eq!(flat_entries[0].depth, 0);
            assert_eq!(flat_entries[1].channel.id, "general");
            assert_eq!(flat_entries[1].depth, 1);
        }
    }

    #[cfg(feature = "ffi")]
    #[test]
    fn ffi_mcp_handle_roundtrip_and_null_safety() {
        use std::ffi::{CStr, CString};
        unsafe {
            assert!(
                ffi::mumbo_core_mcp_handle_json(std::ptr::null_mut(), std::ptr::null()).is_null()
            );
            ffi::mumbo_core_mcp_destroy(std::ptr::null_mut());

            let platform = CString::new("windows").unwrap();
            let handle = ffi::mumbo_core_mcp_create(platform.as_ptr());
            assert!(!handle.is_null());

            // Notification returns null.
            let notif =
                CString::new(r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#).unwrap();
            assert!(ffi::mumbo_core_mcp_handle_json(handle, notif.as_ptr()).is_null());

            // Request returns JSON-RPC response containing platform label.
            let req = CString::new(
                r#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"client_get_state","arguments":{}}}"#,
            )
            .unwrap();
            let out_ptr = ffi::mumbo_core_mcp_handle_json(handle, req.as_ptr());
            assert!(!out_ptr.is_null());
            let out_str = CStr::from_ptr(out_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(out_ptr);
            assert!(out_str.contains("windows"));

            ffi::mumbo_core_mcp_destroy(handle);
        }
    }

    #[test]
    fn deserializes_server_info_with_optional_mcp_endpoint() {
        let with_mcp = r#"{
            "name": "Mumbo",
            "version": "0.1.0",
            "protocol_version": "1",
            "livekit_url": "ws://localhost:7880",
            "root_channel_id": "root",
            "channel_count": 1,
            "mcp_endpoint": "/mcp"
        }"#;
        let info: ServerInfo = serde_json::from_str(with_mcp).expect("valid ServerInfo with mcp");
        assert_eq!(info.mcp_endpoint.as_deref(), Some("/mcp"));
    }

    #[test]
    fn deserializes_legacy_and_extended_channel_dtos() {
        let legacy_channel = r#"{
            "id": "general",
            "parent_id": "root",
            "name": "General",
            "room_name": "mumbo-general",
            "created_at": "2026-01-01T00:00:00Z"
        }"#;
        let ch: Channel = serde_json::from_str(legacy_channel).expect("valid legacy Channel");
        assert!(!ch.e2ee_enabled);
        assert_eq!(ch.e2ee_mode, "none");
        assert!(!ch.allow_screen_share);
        assert!(!ch.allow_video);

        let extended_channel = r#"{
            "id": "secure",
            "parent_id": "root",
            "name": "Secure",
            "allow_screen_share": true,
            "allow_video": true,
            "room_name": "mumbo-secure",
            "e2ee_enabled": true,
            "e2ee_mode": "sframe_shared_key",
            "created_at": "2026-01-01T00:00:00Z"
        }"#;
        let ch_ext: Channel =
            serde_json::from_str(extended_channel).expect("valid extended Channel");
        assert!(ch_ext.e2ee_enabled);
        assert_eq!(ch_ext.e2ee_mode, "sframe_shared_key");
        assert!(ch_ext.allow_screen_share);
        assert!(ch_ext.allow_video);

        let legacy_create = r#"{
            "parent_id": "root",
            "name": "Lobby"
        }"#;
        let req: CreateChannelRequest =
            serde_json::from_str(legacy_create).expect("valid legacy CreateChannelRequest");
        assert!(!req.e2ee_enabled);
        assert_eq!(req.e2ee_mode, "none");
        assert!(!req.allow_screen_share);
        assert!(!req.allow_video);

        let legacy_token = r#"{
            "url": "ws://localhost:7880",
            "token": "jwt",
            "channel_id": "root",
            "room_name": "mumbo-root",
            "identity": "bob",
            "display_name": "Bob",
            "expires_at": "2026-12-25T00:00:00Z"
        }"#;
        let token: JoinTokenResponse =
            serde_json::from_str(legacy_token).expect("valid legacy JoinTokenResponse");
        assert!(!token.e2ee_enabled);
        assert_eq!(token.e2ee_mode, "none");
        assert!(!token.allow_screen_share);
        assert!(!token.allow_video);

        let extended_token = r#"{
            "url": "ws://localhost:7880",
            "token": "jwt",
            "channel_id": "secure",
            "room_name": "mumbo-secure",
            "identity": "bob",
            "display_name": "Bob",
            "allow_screen_share": true,
            "allow_video": false,
            "e2ee_enabled": true,
            "e2ee_mode": "sframe_ratchet",
            "expires_at": "2026-12-25T00:00:00Z"
        }"#;
        let token_ext: JoinTokenResponse =
            serde_json::from_str(extended_token).expect("valid extended JoinTokenResponse");
        assert!(token_ext.e2ee_enabled);
        assert_eq!(token_ext.e2ee_mode, "sframe_ratchet");
        assert!(token_ext.allow_screen_share);
        assert!(!token_ext.allow_video);
    }

    #[cfg(feature = "ffi")]
    #[test]
    fn ffi_reconnect_delay_handles_bounds_nan_null_and_exhaustion() {
        unsafe {
            assert_eq!(
                ffi::mumbo_core_next_reconnect_delay_ms(
                    500.0,
                    2.0,
                    10_000.0,
                    3,
                    0.2,
                    1,
                    0.5,
                    std::ptr::null_mut(),
                ),
                ffi::MUMBO_CORE_ERR_NULL
            );

            let mut out: u64 = 999;
            assert_eq!(
                ffi::mumbo_core_next_reconnect_delay_ms(
                    500.0, 2.0, 10_000.0, 3, 0.0, 0, 0.5, &mut out
                ),
                ffi::MUMBO_CORE_ERR_EXHAUSTED
            );
            assert_eq!(
                ffi::mumbo_core_next_reconnect_delay_ms(
                    500.0, 2.0, 10_000.0, 3, 0.0, 4, 0.5, &mut out
                ),
                ffi::MUMBO_CORE_ERR_EXHAUSTED
            );
            assert_eq!(
                ffi::mumbo_core_next_reconnect_delay_ms(
                    500.0, 2.0, 10_000.0, 0, 0.0, 1, 0.5, &mut out
                ),
                ffi::MUMBO_CORE_ERR_EXHAUSTED
            );

            assert_eq!(
                ffi::mumbo_core_next_reconnect_delay_ms(
                    1_000.0, 2.0, 3_000.0, 5, 0.2, 2, 0.5, &mut out
                ),
                ffi::MUMBO_CORE_OK
            );
            assert_eq!(out, 2_000);

            assert_eq!(
                ffi::mumbo_core_next_reconnect_delay_ms(
                    1_000.0,
                    f64::NAN,
                    f64::INFINITY,
                    5,
                    f64::NAN,
                    u32::MAX,
                    f64::NAN,
                    &mut out,
                ),
                ffi::MUMBO_CORE_ERR_EXHAUSTED
            );
            assert_eq!(
                ffi::mumbo_core_next_reconnect_delay_ms(
                    f64::NAN,
                    f64::INFINITY,
                    f64::NEG_INFINITY,
                    5,
                    f64::NAN,
                    1,
                    f64::NAN,
                    &mut out,
                ),
                ffi::MUMBO_CORE_OK
            );
            assert_eq!(out, 0);
        }
    }

    #[cfg(feature = "ffi")]
    #[test]
    fn ffi_validate_channel_switch_redacts_jwt_and_checks_null_utf8_and_replay() {
        use std::ffi::{CStr, CString};
        let sentinel_jwt = "eyJhbGciOiJIUzI1NiJ9.super-secret-ffi-jwt.signature";
        let now_ms: i64 = 1_760_000_000_000;
        let payload = CString::new(
            serde_json::json!({
                "request_id": "sw_ffi_1",
                "source_room": "mumbo-root",
                "target_channel_id": "team",
                "target_room_name": "mumbo-team",
                "url": "ws://localhost:7880",
                "token": sentinel_jwt,
                "issued_at": "2025-10-09T08:53:20Z",
                "expires_at": "2025-10-09T08:54:05Z"
            })
            .to_string(),
        )
        .unwrap();
        let expired = CString::new(
            serde_json::json!({
                "request_id": "sw_ffi_exp",
                "source_room": "mumbo-root",
                "target_channel_id": "team",
                "target_room_name": "mumbo-team",
                "url": "ws://localhost:7880",
                "token": sentinel_jwt,
                "issued_at": "2025-10-09T08:51:20Z",
                "expires_at": "2025-10-09T08:52:20Z"
            })
            .to_string(),
        )
        .unwrap();
        let room = CString::new("mumbo-root").unwrap();
        let url = CString::new("ws://localhost:7880").unwrap();
        let seen = CString::new(r#"["sw_ffi_1"]"#).unwrap();
        let bad_utf8 = CString::new(vec![0xff, 0xfe]).unwrap();
        let bad_seen = CString::new("{invalid").unwrap();

        unsafe {
            // Null payload / invalid UTF-8 / malformed seen list return NULL.
            assert!(ffi::mumbo_core_validate_channel_switch_json(
                std::ptr::null(),
                room.as_ptr(),
                url.as_ptr(),
                now_ms,
                std::ptr::null(),
            )
            .is_null());
            assert!(ffi::mumbo_core_validate_channel_switch_json(
                bad_utf8.as_ptr(),
                room.as_ptr(),
                url.as_ptr(),
                now_ms,
                std::ptr::null(),
            )
            .is_null());
            assert!(ffi::mumbo_core_validate_channel_switch_json(
                payload.as_ptr(),
                bad_utf8.as_ptr(),
                url.as_ptr(),
                now_ms,
                std::ptr::null(),
            )
            .is_null());
            assert!(ffi::mumbo_core_validate_channel_switch_json(
                payload.as_ptr(),
                room.as_ptr(),
                bad_utf8.as_ptr(),
                now_ms,
                std::ptr::null(),
            )
            .is_null());
            assert!(ffi::mumbo_core_validate_channel_switch_json(
                payload.as_ptr(),
                room.as_ptr(),
                url.as_ptr(),
                now_ms,
                bad_utf8.as_ptr(),
            )
            .is_null());
            assert!(ffi::mumbo_core_validate_channel_switch_json(
                payload.as_ptr(),
                room.as_ptr(),
                url.as_ptr(),
                now_ms,
                bad_seen.as_ptr(),
            )
            .is_null());

            // Valid payload accepted and redacted.
            let ok_ptr = ffi::mumbo_core_validate_channel_switch_json(
                payload.as_ptr(),
                room.as_ptr(),
                url.as_ptr(),
                now_ms,
                std::ptr::null(),
            );
            assert!(!ok_ptr.is_null());
            let ok_str = CStr::from_ptr(ok_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(ok_ptr);
            assert!(!ok_str.contains(sentinel_jwt));
            let ok_json: serde_json::Value = serde_json::from_str(&ok_str).unwrap();
            assert_eq!(ok_json["accepted"], true);
            assert_eq!(ok_json["request_id"], "sw_ffi_1");

            // Replay rejected and redacted.
            let dup_ptr = ffi::mumbo_core_validate_channel_switch_json(
                payload.as_ptr(),
                room.as_ptr(),
                url.as_ptr(),
                now_ms,
                seen.as_ptr(),
            );
            assert!(!dup_ptr.is_null());
            let dup_str = CStr::from_ptr(dup_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(dup_ptr);
            assert!(!dup_str.contains(sentinel_jwt));
            let dup_json: serde_json::Value = serde_json::from_str(&dup_str).unwrap();
            assert_eq!(dup_json["accepted"], false);
            assert_eq!(dup_json["error_code"], "duplicate_request");

            // Expired rejected and redacted.
            let exp_ptr = ffi::mumbo_core_validate_channel_switch_json(
                expired.as_ptr(),
                room.as_ptr(),
                url.as_ptr(),
                now_ms,
                std::ptr::null(),
            );
            assert!(!exp_ptr.is_null());
            let exp_str = CStr::from_ptr(exp_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(exp_ptr);
            assert!(!exp_str.contains(sentinel_jwt));
            let exp_json: serde_json::Value = serde_json::from_str(&exp_str).unwrap();
            assert_eq!(exp_json["accepted"], false);
            assert_eq!(exp_json["error_code"], "expired");

            // Multibyte UTF-8 timestamps must return redacted invalid_timestamp ack, not panic/NULL.
            for bad_ts in ["202é0-10-09T08:53:20Z", "€€00-01-01T00:00:00Z"] {
                let mb_payload = CString::new(
                    serde_json::json!({
                        "request_id": "sw_ffi_utf8_ts",
                        "source_room": "mumbo-root",
                        "target_channel_id": "team",
                        "target_room_name": "mumbo-team",
                        "url": "ws://localhost:7880",
                        "token": sentinel_jwt,
                        "issued_at": bad_ts,
                        "expires_at": "2025-10-09T08:54:05Z"
                    })
                    .to_string(),
                )
                .unwrap();
                let mb_ptr = ffi::mumbo_core_validate_channel_switch_json(
                    mb_payload.as_ptr(),
                    room.as_ptr(),
                    url.as_ptr(),
                    now_ms,
                    std::ptr::null(),
                );
                assert!(
                    !mb_ptr.is_null(),
                    "multibyte timestamp must not panic/return NULL: {bad_ts}"
                );
                let mb_str = CStr::from_ptr(mb_ptr).to_str().unwrap().to_owned();
                ffi::mumbo_core_free_string(mb_ptr);
                assert!(!mb_str.contains(sentinel_jwt));
                let mb_json: serde_json::Value = serde_json::from_str(&mb_str).unwrap();
                assert_eq!(mb_json["accepted"], false);
                assert_eq!(mb_json["error_code"], "invalid_timestamp");
            }
        }
    }

    #[test]
    fn channel_password_fields_default_and_update_request_skips_none() {
        let legacy_channel = r#"{
            "id": "root",
            "parent_id": null,
            "name": "Root",
            "room_name": "mumbo-root"
        }"#;
        let ch: Channel = serde_json::from_str(legacy_channel).expect("valid legacy Channel");
        assert!(!ch.has_password);
        assert!(!ch.temporary);

        let locked_channel = r#"{
            "id": "vault",
            "parent_id": "root",
            "name": "Vault",
            "temporary": true,
            "has_password": true,
            "room_name": "mumbo-vault"
        }"#;
        let ch_locked: Channel =
            serde_json::from_str(locked_channel).expect("valid locked Channel");
        assert!(ch_locked.has_password);
        assert!(ch_locked.temporary);

        let patch = UpdateChannelRequest {
            description: Some("Updated".to_string()),
            clear_password: Some(true),
            ..Default::default()
        };
        let encoded = serde_json::to_value(&patch).expect("serialize UpdateChannelRequest");
        assert_eq!(encoded["description"], "Updated");
        assert_eq!(encoded["clear_password"], true);
        assert!(encoded.get("password").is_none());
        assert!(encoded.get("name").is_none());
    }

    #[test]
    fn deserializes_message_and_read_cursor_dtos() {
        let list_json = r#"{
            "messages": [
                {
                    "id": "msg-000000000001-abcd1234",
                    "seq": 1,
                    "client_msg_id": "11111111-2222-4333-8444-555555555555",
                    "scope": "channel",
                    "channel_id": "root",
                    "sender_identity": "alice",
                    "body": "hello",
                    "format": "markdown",
                    "created_at": "2026-12-25T00:00:00Z"
                }
            ],
            "next_cursor": "msg-000000000001-abcd1234",
            "has_more": true,
            "read_cursor": {
                "identity": "alice",
                "channel_id": "root",
                "last_read_message_id": "msg-000000000001-abcd1234",
                "unread_count": 0,
                "updated_at": "2026-12-25T00:00:01Z"
            }
        }"#;
        let list: MessageListResponse =
            serde_json::from_str(list_json).expect("valid MessageListResponse");
        assert!(list.has_more);
        assert_eq!(list.messages.len(), 1);
        assert_eq!(list.messages[0].scope, MessageScope::Channel);
        assert_eq!(list.messages[0].format, MessageFormat::Markdown);
        assert_eq!(list.read_cursor.unwrap().unread_count, 0);

        let req = CreateMessageRequest {
            client_msg_id: "11111111-2222-4333-8444-555555555555".to_string(),
            sender_identity: None,
            sender_display_name: None,
            body: "hi".to_string(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: false,
        };
        let v = serde_json::to_value(&req).expect("serialize CreateMessageRequest");
        assert_eq!(v["format"], "plain");
        assert!(v.get("sender_identity").is_none());
        assert!(v.get("attachment_ids").is_none());
        assert!(v.get("mention_identities").is_none());
        assert!(v.get("mention_all").is_none());
    }

    #[test]
    fn message_mention_fields_and_dm_dtos_round_trip_and_redact_debug() {
        let legacy_msg: ChatMessage = serde_json::from_str(
            r#"{
                "id": "msg-legacy",
                "seq": 1,
                "client_msg_id": "11111111-2222-4333-8444-555555555555",
                "scope": "channel",
                "channel_id": "root",
                "sender_identity": "alice",
                "body": "hello",
                "created_at": "2026-12-26T00:00:00Z"
            }"#,
        )
        .expect("legacy ChatMessage");
        assert!(legacy_msg.mention_identities.is_empty());
        assert!(!legacy_msg.mention_all);
        let legacy_val = serde_json::to_value(&legacy_msg).expect("serialize legacy ChatMessage");
        assert!(legacy_val.get("mention_identities").is_none());
        assert!(legacy_val.get("mention_all").is_none());

        let mut mentioned = legacy_msg.clone();
        mentioned.mention_identities = vec!["bob".to_string(), "carol".to_string()];
        mentioned.mention_all = true;
        let mentioned_val = serde_json::to_value(&mentioned).expect("serialize mentioned");
        assert_eq!(
            mentioned_val["mention_identities"],
            serde_json::json!(["bob", "carol"])
        );
        assert_eq!(mentioned_val["mention_all"], true);
        let mentioned_rt: ChatMessage =
            serde_json::from_value(mentioned_val).expect("round-trip ChatMessage");
        assert_eq!(mentioned_rt, mentioned);

        let req_with_mentions = CreateMessageRequest {
            client_msg_id: "11111111-2222-4333-8444-555555555559".to_string(),
            sender_identity: None,
            sender_display_name: None,
            body: "hi @bob @all".to_string(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            attachment_ids: Vec::new(),
            mention_identities: vec!["bob".to_string()],
            mention_all: true,
        };
        let req_val = serde_json::to_value(&req_with_mentions).expect("serialize req");
        assert_eq!(req_val["mention_identities"], serde_json::json!(["bob"]));
        assert_eq!(req_val["mention_all"], true);
        let req_rt: CreateMessageRequest =
            serde_json::from_value(req_val).expect("round-trip CreateMessageRequest");
        assert_eq!(req_rt, req_with_mentions);

        let min_conv: DirectConversation = serde_json::from_str(
            r#"{
                "peer_identity": "secret-peer-id",
                "last_message_id": "dm-001",
                "last_message_seq": 7,
                "last_message_preview": "top secret preview text",
                "last_message_sender_identity": "secret-sender-id",
                "last_message_at": "2026-12-26T01:00:00Z",
                "unread_count": 2
            }"#,
        )
        .expect("minimal DirectConversation");
        assert_eq!(min_conv.peer_display_name, None);
        assert_eq!(min_conv.peer_has_avatar, None);
        assert_eq!(min_conv.peer_avatar_etag, None);
        let min_conv_val = serde_json::to_value(&min_conv).expect("serialize min conv");
        assert!(min_conv_val.get("peer_display_name").is_none());
        assert!(min_conv_val.get("peer_has_avatar").is_none());
        assert!(min_conv_val.get("peer_avatar_etag").is_none());

        let conv_dbg = format!("{min_conv:?}");
        assert!(!conv_dbg.contains("secret-peer-id"));
        assert!(!conv_dbg.contains("top secret preview text"));
        assert!(!conv_dbg.contains("secret-sender-id"));
        assert!(conv_dbg.contains("<redacted>"));

        let enriched_conv = DirectConversation {
            peer_identity: "peer-alice".to_string(),
            peer_display_name: Some("Alice SecretName".to_string()),
            peer_has_avatar: Some(true),
            peer_avatar_etag: Some("deadbeef01234567".to_string()),
            last_message_id: "dm-002".to_string(),
            last_message_seq: 8,
            last_message_preview: "private DM preview".to_string(),
            last_message_sender_identity: "peer-alice".to_string(),
            last_message_at: "2026-12-26T01:05:00Z".to_string(),
            unread_count: 1,
        };
        let enriched_dbg = format!("{enriched_conv:?}");
        assert!(!enriched_dbg.contains("peer-alice"));
        assert!(!enriched_dbg.contains("Alice SecretName"));
        assert!(!enriched_dbg.contains("deadbeef01234567"));
        assert!(!enriched_dbg.contains("private DM preview"));

        let list = DirectConversationListResponse {
            conversations: vec![enriched_conv.clone()],
        };
        let list_json = serde_json::to_string(&list).expect("serialize list");
        let list_rt: DirectConversationListResponse =
            serde_json::from_str(&list_json).expect("deserialize list");
        assert_eq!(list_rt, list);

        let dm_event = DirectMessageCreatedEvent {
            id: 0,
            timestamp: "2026-12-26T01:05:00Z".to_string(),
            event_type: DIRECT_MESSAGE_CREATED_EVENT_TYPE.to_string(),
            identity: Some("secret-event-sender".to_string()),
            message: ChatMessage {
                id: "dm-003".to_string(),
                seq: 9,
                client_msg_id: "11111111-2222-4333-8444-555555555560".to_string(),
                scope: MessageScope::Direct,
                channel_id: None,
                sender_identity: "secret-event-sender".to_string(),
                sender_display_name: Some("Secret Sender".to_string()),
                recipient_identity: Some("secret-event-recipient".to_string()),
                body: "ultra private DM body".to_string(),
                format: MessageFormat::Plain,
                reply_to_id: None,
                tree_root_id: None,
                attachment_ids: Vec::new(),
                mention_identities: Vec::new(),
                mention_all: false,
                created_at: "2026-12-26T01:05:00Z".to_string(),
                edited_at: None,
                deleted_at: None,
                reactions: Vec::new(),
            },
        };
        let ev_val = serde_json::to_value(&dm_event).expect("serialize dm_event");
        assert_eq!(ev_val["id"], 0);
        assert_eq!(ev_val["type"], "direct_message_created");
        let ev_rt: DirectMessageCreatedEvent =
            serde_json::from_value(ev_val).expect("round-trip dm_event");
        assert_eq!(ev_rt, dm_event);

        let ev_dbg = format!("{dm_event:?}");
        assert!(!ev_dbg.contains("secret-event-sender"));
        assert!(!ev_dbg.contains("secret-event-recipient"));
        assert!(!ev_dbg.contains("Secret Sender"));
        assert!(!ev_dbg.contains("ultra private DM body"));
        assert!(ev_dbg.contains("<redacted>"));
    }

    #[test]
    fn message_reactions_dtos_round_trip_and_omit_empty() {
        let mut msg = test_message("msg-rx", 10, "alice");
        let empty_val = serde_json::to_value(&msg).expect("serialize msg without reactions");
        assert!(empty_val.get("reactions").is_none());

        msg.reactions = vec![ReactionSummary {
            emoji: "👍".to_string(),
            count: 2,
            reacted_by_me: true,
        }];
        let with_rx = serde_json::to_value(&msg).expect("serialize msg with reactions");
        let decoded: ChatMessage = serde_json::from_value(with_rx).expect("deserialize msg");
        assert_eq!(decoded, msg);

        let rx_event: MessageReactionsUpdatedPayload = serde_json::from_value(serde_json::json!({
            "message_id": "msg-rx",
            "scope": "channel",
            "channel_id": "general",
            "emoji": "👍",
            "count": 2,
            "actor": "bob",
            "action": "added",
            "updated_at": "2026-12-27T03:05:00Z"
        }))
        .expect("deserialize reaction updated payload");
        assert_eq!(rx_event.count, 2);
        let rx_event_json = serde_json::to_string(&rx_event).expect("serialize reaction payload");
        assert!(!rx_event_json.contains("reacted_by_me"));

        let rx_resp: MessageReactionResponse = serde_json::from_value(serde_json::json!({
            "message_id": "msg-rx",
            "scope": "channel",
            "channel_id": "general",
            "emoji": "👍",
            "count": 2,
            "action": "added",
            "changed": true,
            "reactions": [{"emoji": "👍", "count": 2, "reacted_by_me": true}]
        }))
        .expect("deserialize reaction response");
        assert!(rx_resp.changed);
        assert_eq!(rx_resp.reactions.len(), 1);
    }

    fn test_message(id: &str, seq: u64, sender_identity: &str) -> ChatMessage {
        ChatMessage {
            id: id.to_string(),
            seq,
            client_msg_id: format!("cid-{id}"),
            scope: MessageScope::Channel,
            channel_id: Some("root".to_string()),
            sender_identity: sender_identity.to_string(),
            sender_display_name: None,
            recipient_identity: None,
            body: format!("body-{id}"),
            format: MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: false,
            created_at: "2026-12-25T00:00:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        }
    }

    fn test_cursor(
        identity: &str,
        last_read_message_id: &str,
        last_read_seq: Option<u64>,
        updated_at: &str,
        display_name: Option<&str>,
    ) -> ReadCursor {
        ReadCursor {
            identity: identity.to_string(),
            channel_id: "root".to_string(),
            last_read_message_id: last_read_message_id.to_string(),
            last_read_seq,
            unread_count: 0,
            updated_at: updated_at.to_string(),
            display_name: display_name.map(str::to_string),
            has_avatar: None,
            avatar_etag: None,
        }
    }

    #[test]
    fn read_cursor_profile_fields_and_receipt_dtos_round_trip_without_unread_leak() {
        let legacy_json = r#"{
            "identity": "bob",
            "channel_id": "root",
            "last_read_message_id": "msg-1",
            "unread_count": 3,
            "updated_at": "2026-12-25T00:00:01Z"
        }"#;
        let legacy: ReadCursor = serde_json::from_str(legacy_json).expect("legacy ReadCursor");
        assert_eq!(legacy.last_read_seq, None);
        assert_eq!(legacy.display_name, None);
        assert_eq!(legacy.has_avatar, None);
        assert_eq!(legacy.avatar_etag, None);
        let legacy_val = serde_json::to_value(&legacy).expect("serialize legacy ReadCursor");
        assert!(legacy_val.get("last_read_seq").is_none());
        assert!(legacy_val.get("display_name").is_none());
        assert!(legacy_val.get("has_avatar").is_none());
        assert!(legacy_val.get("avatar_etag").is_none());

        let enriched = ReadCursor {
            identity: "bob".to_string(),
            channel_id: "root".to_string(),
            last_read_message_id: "msg-2".to_string(),
            last_read_seq: Some(2),
            unread_count: 1,
            updated_at: "2026-12-25T00:00:02Z".to_string(),
            display_name: Some("Bob".to_string()),
            has_avatar: Some(true),
            avatar_etag: Some("abcdef0123456789".to_string()),
        };
        let enriched_json = serde_json::to_string(&enriched).expect("serialize enriched");
        let enriched_back: ReadCursor =
            serde_json::from_str(&enriched_json).expect("deserialize enriched");
        assert_eq!(enriched_back, enriched);

        let min_receipt: PeerReadReceipt = serde_json::from_str(
            r#"{
                "identity": "carol",
                "last_read_message_id": "dm-1",
                "unread_count": 99
            }"#,
        )
        .expect("minimal PeerReadReceipt");
        assert_eq!(min_receipt.last_read_seq, None);
        assert_eq!(min_receipt.updated_at, None);
        assert_eq!(min_receipt.display_name, None);
        assert_eq!(min_receipt.has_avatar, None);
        assert_eq!(min_receipt.avatar_etag, None);
        let min_receipt_val =
            serde_json::to_value(&min_receipt).expect("serialize minimal PeerReadReceipt");
        assert!(min_receipt_val.get("unread_count").is_none());
        assert!(min_receipt_val.get("last_read_seq").is_none());
        assert!(min_receipt_val.get("updated_at").is_none());
        assert!(min_receipt_val.get("display_name").is_none());
        assert!(min_receipt_val.get("has_avatar").is_none());
        assert!(min_receipt_val.get("avatar_etag").is_none());

        let full_receipt = PeerReadReceipt {
            identity: "carol".to_string(),
            last_read_message_id: "dm-5".to_string(),
            last_read_seq: Some(5),
            updated_at: Some("2026-12-25T00:01:00Z".to_string()),
            display_name: Some("Carol".to_string()),
            has_avatar: Some(false),
            avatar_etag: None,
        };
        let full_receipt_val =
            serde_json::to_value(&full_receipt).expect("serialize full PeerReadReceipt");
        assert!(full_receipt_val.get("unread_count").is_none());
        assert!(full_receipt_val.get("avatar_etag").is_none());
        assert_eq!(
            serde_json::from_value::<PeerReadReceipt>(full_receipt_val).expect("round-trip"),
            full_receipt
        );

        let channel_event: ReadCursorUpdatedPayload = serde_json::from_str(
            r#"{
                "scope": "channel",
                "identity": "alice",
                "channel_id": "root",
                "last_read_message_id": "msg-9",
                "last_read_seq": 9,
                "updated_at": "2026-12-25T00:02:00Z",
                "display_name": "Alice",
                "has_avatar": true,
                "avatar_etag": "deadbeef",
                "unread_count": 42
            }"#,
        )
        .expect("channel ReadCursorUpdatedPayload");
        assert_eq!(channel_event.scope, "channel");
        assert_eq!(channel_event.channel_id.as_deref(), Some("root"));
        assert_eq!(channel_event.peer_identity, None);
        let channel_event_val =
            serde_json::to_value(&channel_event).expect("serialize channel event");
        assert!(channel_event_val.get("unread_count").is_none());
        assert!(channel_event_val.get("peer_identity").is_none());
        assert_eq!(channel_event_val["scope"], "channel");

        let direct_event = ReadCursorUpdatedPayload {
            scope: "direct".to_string(),
            identity: "bob".to_string(),
            channel_id: None,
            peer_identity: Some("alice".to_string()),
            last_read_message_id: "dm-3".to_string(),
            last_read_seq: None,
            updated_at: "2026-12-25T00:03:00Z".to_string(),
            display_name: None,
            has_avatar: None,
            avatar_etag: None,
        };
        let direct_event_val = serde_json::to_value(&direct_event).expect("serialize direct event");
        assert_eq!(direct_event_val["scope"], "direct");
        assert!(direct_event_val.get("unread_count").is_none());
        assert!(direct_event_val.get("channel_id").is_none());
        assert!(direct_event_val.get("last_read_seq").is_none());
        assert!(direct_event_val.get("display_name").is_none());
        assert!(direct_event_val.get("has_avatar").is_none());
        assert!(direct_event_val.get("avatar_etag").is_none());
        assert_eq!(
            serde_json::from_value::<ReadCursorUpdatedPayload>(direct_event_val)
                .expect("round-trip direct event"),
            direct_event
        );
    }

    #[test]
    fn readers_for_message_filters_and_sorts_deterministically() {
        let msg = test_message("msg-2", 2, "alice");
        let cursors = vec![
            // Sender must be excluded even with higher seq.
            test_cursor(
                "alice",
                "msg-5",
                Some(5),
                "2026-12-25T00:05:00Z",
                Some("Alice"),
            ),
            // Empty cursor must be omitted.
            test_cursor("ghost", "", Some(99), "2026-12-25T00:09:00Z", Some("Ghost")),
            // Older server cursor (last_read_seq: None) matching exact message ID.
            test_cursor(
                "legacy-match",
                "msg-2",
                None,
                "2026-12-25T00:03:00Z",
                Some("zed"),
            ),
            // Older server cursor (last_read_seq: None) on a different message ID must not match.
            test_cursor(
                "legacy-miss",
                "msg-3",
                None,
                "2026-12-25T00:04:00Z",
                Some("Miss"),
            ),
            // Explicit Some(0) must not match seq 2 or fall back to id matching.
            test_cursor(
                "zero-seq",
                "msg-2",
                Some(0),
                "2026-12-25T00:04:00Z",
                Some("Zero"),
            ),
            // Earlier seq does not cover msg-2.
            test_cursor(
                "behind",
                "msg-1",
                Some(1),
                "2026-12-25T00:04:00Z",
                Some("Behind"),
            ),
            // Same timestamp as legacy-match via timezone offset (+02:00); tie-breaks by display_name ASC.
            test_cursor(
                "bob",
                "msg-4",
                Some(4),
                "2026-12-25T02:03:00+02:00",
                Some("Bob"),
            ),
            // Same display_name & timestamp as bob; tie-breaks by identity ASC.
            test_cursor(
                "adam",
                "msg-4",
                Some(4),
                "2026-12-25T00:03:00Z",
                Some("Bob"),
            ),
            // Blank display_name falls back to identity ("carol") for display-name ordering.
            test_cursor(
                "carol",
                "msg-3",
                Some(3),
                "2026-12-25T00:03:00Z",
                Some("   "),
            ),
            // Newer sub-millisecond timestamp sorts ahead of all others.
            test_cursor(
                "dave",
                "msg-2",
                Some(2),
                "2026-12-25T00:03:00.0002Z",
                Some("Dave"),
            ),
            test_cursor(
                "eve",
                "msg-2",
                Some(2),
                "2026-12-25T00:03:00.00015Z",
                Some("Eve"),
            ),
        ];

        let ids: Vec<&str> = readers_for_message(&msg, &cursors)
            .into_iter()
            .map(|c| c.identity.as_str())
            .collect();
        assert_eq!(
            ids,
            vec!["dave", "eve", "adam", "bob", "carol", "legacy-match"]
        );
    }

    #[test]
    fn readers_for_message_handles_unparseable_timestamps_and_case_tie_break() {
        let msg = test_message("msg-1", 1, "sender");
        let cursors = vec![
            test_cursor("u2", "msg-1", Some(1), "not-a-time-b", Some("B")),
            test_cursor("u1", "msg-1", Some(1), "not-a-time-a", Some("A")),
            test_cursor(
                "v-lower",
                "msg-1",
                Some(1),
                "2026-12-25T00:00:00Z",
                Some("alpha"),
            ),
            test_cursor(
                "v-upper",
                "msg-1",
                Some(1),
                "2026-12-25T00:00:00Z",
                Some("Alpha"),
            ),
        ];
        let ids: Vec<&str> = readers_for_message(&msg, &cursors)
            .into_iter()
            .map(|c| c.identity.as_str())
            .collect();
        assert_eq!(ids, vec!["v-upper", "v-lower", "u2", "u1"]);
    }

    #[test]
    fn watermark_readers_by_message_assigns_each_reader_once_to_latest_non_self_message() {
        // Deliberately newest-first to verify order-independence.
        let messages = vec![
            test_message("msg-4", 4, "bob"),
            test_message("msg-3", 3, "alice"),
            test_message("msg-2", 2, "bob"),
            test_message("msg-1", 1, "alice"),
        ];
        let cursors = vec![
            // Alice read up to msg-4 (from bob): lands on msg-4.
            test_cursor(
                "alice",
                "msg-4",
                Some(4),
                "2026-12-25T00:04:00Z",
                Some("Alice"),
            ),
            // Bob read up to msg-4 (his own message): walks down to msg-3 (from alice).
            test_cursor("bob", "msg-4", Some(4), "2026-12-25T00:04:10Z", Some("Bob")),
            // Carol read up to msg-3; newer timestamp than bob so appears before bob on msg-3.
            test_cursor(
                "carol",
                "msg-3",
                Some(3),
                "2026-12-25T00:04:20Z",
                Some("Carol"),
            ),
            // Dave has legacy cursor (last_read_seq: None) matching msg-1.
            test_cursor("dave", "msg-1", None, "2026-12-25T00:01:00Z", Some("Dave")),
            // Bob has legacy cursor pointing to his own message -> skipped.
            test_cursor(
                "bob",
                "msg-2",
                None,
                "2026-12-25T00:02:00Z",
                Some("Bob Legacy"),
            ),
            // Empty and out-of-range cursors are skipped.
            test_cursor("empty", "", Some(4), "2026-12-25T00:09:00Z", Some("Empty")),
            test_cursor(
                "unseen",
                "msg-99",
                None,
                "2026-12-25T00:09:00Z",
                Some("Unseen"),
            ),
            test_cursor(
                "older-seq",
                "msg-0",
                Some(0),
                "2026-12-25T00:09:00Z",
                Some("Zero Seq"),
            ),
        ];

        let map = watermark_readers_by_message(&messages, &cursors);
        assert_eq!(map.len(), 3);
        assert!(!map.contains_key("msg-2"));

        let ids_on = |msg_id: &str| -> Vec<&str> {
            map[msg_id].iter().map(|c| c.identity.as_str()).collect()
        };
        assert_eq!(ids_on("msg-4"), vec!["alice"]);
        assert_eq!(ids_on("msg-3"), vec!["carol", "bob"]);
        assert_eq!(ids_on("msg-1"), vec!["dave"]);

        // Single-author history yields empty map for that author.
        let single_msg = vec![test_message("solo-1", 1, "alice")];
        let self_only = vec![test_cursor(
            "alice",
            "solo-1",
            Some(1),
            "2026-12-25T00:00:01Z",
            Some("Alice"),
        )];
        assert!(watermark_readers_by_message(&single_msg, &self_only).is_empty());
    }

    #[test]
    fn format_read_by_summary_covers_all_counts_and_fallbacks() {
        let alice = test_cursor(
            "alice_id",
            "msg-1",
            Some(1),
            "2026-12-25T00:00:01Z",
            Some(" Alice "),
        );
        let bob = test_cursor(
            "bob_id",
            "msg-1",
            Some(1),
            "2026-12-25T00:00:02Z",
            Some("   "),
        );
        let carol = test_cursor(
            "carol_id",
            "msg-1",
            Some(1),
            "2026-12-25T00:00:03Z",
            Some("Carol"),
        );
        let dave = test_cursor("dave_id", "msg-1", Some(1), "2026-12-25T00:00:04Z", None);

        assert_eq!(format_read_by_summary(&[], 2), None);
        assert_eq!(
            format_read_by_summary(&[&alice], 0).as_deref(),
            Some("Read by 1")
        );
        assert_eq!(
            format_read_by_summary(&[&alice, &bob, &carol], 0).as_deref(),
            Some("Read by 3")
        );
        assert_eq!(
            format_read_by_summary(&[&alice], 1).as_deref(),
            Some("Read by Alice")
        );
        assert_eq!(
            format_read_by_summary(&[&bob], 2).as_deref(),
            Some("Read by bob_id")
        );
        assert_eq!(
            format_read_by_summary(&[&alice, &bob], 2).as_deref(),
            Some("Read by Alice and bob_id")
        );
        assert_eq!(
            format_read_by_summary(&[&alice, &bob, &carol], 3).as_deref(),
            Some("Read by Alice, bob_id, and Carol")
        );
        assert_eq!(
            format_read_by_summary(&[&alice, &bob, &carol, &dave], 2).as_deref(),
            Some("Read by Alice, bob_id +2")
        );
        assert_eq!(
            format_read_by_summary(&[&alice, &bob, &carol], 1).as_deref(),
            Some("Read by Alice +2")
        );
        assert_eq!(
            format_read_by_summary(&[&dave], 2).as_deref(),
            Some("Read by dave_id")
        );
    }

    #[test]
    fn deserializes_auth_and_invite_dtos() {
        let sess_json = r#"{
            "user": {
                "user_id": "usr_0123456789abcdef",
                "display_name": "Alice",
                "provider": "invite",
                "created_at": "2026-12-25T00:00:00Z",
                "updated_at": "2026-12-25T00:00:00Z",
                "last_seen_at": "2026-12-25T00:00:00Z"
            },
            "access_token": "mbs_example",
            "access_expires_at": "2026-12-25T00:15:00Z",
            "refresh_token": "mbr_example",
            "refresh_expires_at": "2027-01-24T00:00:00Z",
            "family_id": "fam_0123456789abcdef",
            "auth_method": "invite"
        }"#;
        let sess: AuthSessionResponse =
            serde_json::from_str(sess_json).expect("valid AuthSessionResponse");
        assert_eq!(sess.user.provider, AuthIdentityProvider::Invite);
        assert_eq!(sess.user.user_id, "usr_0123456789abcdef");

        let inv_json = r#"{
            "invite": {
                "id": "inv_0123456789abcdef",
                "label": "VIP",
                "max_uses": 1,
                "uses": 0,
                "created_at": "2026-12-25T00:00:00Z",
                "expires_at": null,
                "updated_at": "2026-12-25T00:00:00Z",
                "version": 1,
                "active": true
            },
            "code": "mbi_example"
        }"#;
        let inv: AdminCreateInviteResponse =
            serde_json::from_str(inv_json).expect("valid AdminCreateInviteResponse");
        assert_eq!(inv.invite.max_uses, 1);
        assert!(inv.invite.active);
    }

    #[test]
    fn deep_link_golden_vectors_match_apple_and_web() {
        let sentinel_secret = "super-secret-value-9f8e7d6c";
        let sentinel_jwt = "eyJhbGciOiJIUzI1NiJ9.secret-payload-body.signature-xyz";

        let valid_cases = [
            (
                "mumbo://join?server=https%3A%2F%2Fvoice.mumbo.example%3A443%2F&channel=team&invite=inv-123",
                "https://voice.mumbo.example",
                Some("team"),
                Some("inv-123"),
                None,
            ),
            (
                "mumbo://join?server=https://Mumbo.Example.com:8443/proxy/&channel_id=ops&invite=alpha9",
                "https://mumbo.example.com:8443/proxy",
                Some("ops"),
                Some("alpha9"),
                None,
            ),
            (
                "https://voice.mumbo.example/join?channel=general&invite=code-42",
                "https://voice.mumbo.example",
                Some("general"),
                Some("code-42"),
                None,
            ),
            (
                "https://Mumbo.Example.com:443/join/?channel_id=lobby&display_name=Alice",
                "https://mumbo.example.com",
                Some("lobby"),
                None,
                Some("Alice"),
            ),
            (
                "https://voice.mumbo.example:8443/team/join?channel=raid&invite=r7",
                "https://voice.mumbo.example:8443/team",
                Some("raid"),
                Some("r7"),
                None,
            ),
            (
                "http://127.0.0.1:8080/join?channel=root",
                "http://127.0.0.1:8080",
                Some("root"),
                None,
                None,
            ),
            (
                "https://voice.mumbo.example/join?channel=primary&channel_id=legacy",
                "https://voice.mumbo.example",
                Some("primary"),
                None,
                None,
            ),
            (
                "mumbo://[::1]:8443/api/?display_name=Bob",
                "https://[::1]:8443/api",
                None,
                None,
                Some("Bob"),
            ),
        ];

        for (raw, expected_server, expected_ch, expected_invite, expected_name) in valid_cases {
            let parsed = parse_deep_link(raw).unwrap_or_else(|e| panic!("{raw}: {e}"));
            assert_eq!(parsed.server_url, expected_server, "server for {raw}");
            assert_eq!(
                parsed.channel_id.as_deref(),
                expected_ch,
                "channel for {raw}"
            );
            assert_eq!(
                parsed.invite.as_deref(),
                expected_invite,
                "invite for {raw}"
            );
            assert_eq!(
                parsed.display_name.as_deref(),
                expected_name,
                "display_name for {raw}"
            );
        }

        let rejected_cases = [
            format!("mumbo://join?server=https://voice.mumbo.example&channel=team&password={sentinel_secret}"),
            format!("mumbo://join?server=https://voice.mumbo.example&channel=team&token={sentinel_jwt}"),
            format!("mumbo://join?server=https://voice.mumbo.example&channel=team&jwt={sentinel_jwt}"),
            format!("mumbo://join?server=https://voice.mumbo.example&channel=team&secret={sentinel_secret}"),
            format!("https://voice.mumbo.example/join?channel=team&password={sentinel_secret}"),
            format!("https://voice.mumbo.example/join?channel=team&token={sentinel_jwt}"),
            format!("https://voice.mumbo.example/join?channel=team#jwt={sentinel_jwt}"),
            format!("https://voice.mumbo.example/join?channel=team#/join?%73ecret={sentinel_secret}"),
            format!("https://voice.mumbo.example/join?channel=team&refresh_token={sentinel_secret}"),
            format!("https://voice.mumbo.example/join?channel=team&api_secret={sentinel_secret}"),
            format!("https://voice.mumbo.example/join?channel=team&id_token={sentinel_jwt}"),
            format!("https://voice.mumbo.example/join?channel=team&client_secret={sentinel_secret}"),
            format!("mumbo://user:{sentinel_secret}@voice.mumbo.example/join?channel=team"),
            format!("https://user:{sentinel_secret}@voice.mumbo.example/join?channel=team"),
            "https://@voice.mumbo.example/join?channel=team".to_string(),
            format!("mumbo://join?server=https://user:{sentinel_secret}@voice.mumbo.example&channel=team"),
            "mumbo://join".to_string(),
            "https://voice.mumbo.example/other?channel=team".to_string(),
            "https://voice.mumbo.example/频道?channel=team".to_string(),
            "https://voice.mumbo.example/éé?channel=team".to_string(),
        ];

        for raw in rejected_cases {
            let err = parse_deep_link(&raw).expect_err(&format!("expected rejection for {raw}"));
            let msg = err.to_string();
            assert!(!msg.contains(sentinel_secret), "secret leaked for {raw}");
            assert!(!msg.contains(sentinel_jwt), "jwt leaked for {raw}");
        }

        // Multibyte non-/join path must return UnsupportedScheme without panicking.
        assert_eq!(
            parse_deep_link("https://voice.mumbo.example/频道"),
            Err(DeepLinkError::UnsupportedScheme)
        );
    }

    #[cfg(feature = "ffi")]
    #[test]
    fn ffi_credential_account_key_and_identity_cache_roundtrip() {
        use std::ffi::{CStr, CString};
        unsafe {
            assert!(
                ffi::mumbo_core_credential_account_key(std::ptr::null(), std::ptr::null())
                    .is_null()
            );
            let url1 = CString::new("HTTPS://Voice.Example.COM:443/team/").unwrap();
            let url2 = CString::new("https://voice.example.com:8443/team").unwrap();
            let kind = CString::new("refresh_token").unwrap();
            let bad_kind = CString::new("unknown_kind").unwrap();
            let bad_url = CString::new("https://user:secret@voice.example.com").unwrap();

            assert!(
                ffi::mumbo_core_credential_account_key(url1.as_ptr(), bad_kind.as_ptr()).is_null()
            );
            assert!(
                ffi::mumbo_core_credential_account_key(bad_url.as_ptr(), kind.as_ptr()).is_null()
            );

            let k1_ptr = ffi::mumbo_core_credential_account_key(url1.as_ptr(), kind.as_ptr());
            let k2_ptr = ffi::mumbo_core_credential_account_key(url2.as_ptr(), kind.as_ptr());
            assert!(!k1_ptr.is_null() && !k2_ptr.is_null());
            let k1 = CStr::from_ptr(k1_ptr).to_str().unwrap().to_owned();
            let k2 = CStr::from_ptr(k2_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(k1_ptr);
            ffi::mumbo_core_free_string(k2_ptr);
            assert_eq!(k1, "https://voice.example.com/team#refresh_token");
            assert_eq!(k2, "https://voice.example.com:8443/team#refresh_token");
            assert_ne!(k1, k2);

            let handle = ffi::mumbo_core_identity_cache_create();
            assert!(!handle.is_null());

            let summary_json = CString::new(
                serde_json::json!({
                    "canonical_server_url": "HTTPS://Voice.Example.COM:443/team/",
                    "user_id": "usr_ffi_alice",
                    "display_name": "Alice",
                    "username": "alice",
                    "provider": "local",
                    "auth_method": "local_login",
                    "roles": ["member"],
                    "is_guest": false,
                    "has_stored_credentials": true,
                    "is_credential_store_locked": false
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                ffi::mumbo_core_identity_cache_store_json(
                    std::ptr::null_mut(),
                    summary_json.as_ptr()
                ),
                ffi::MUMBO_CORE_ERR_NULL
            );
            assert_eq!(
                ffi::mumbo_core_identity_cache_store_json(handle, summary_json.as_ptr()),
                ffi::MUMBO_CORE_OK
            );
            assert_eq!(
                ffi::mumbo_core_identity_cache_set_locked(handle, url1.as_ptr(), true),
                ffi::MUMBO_CORE_OK
            );

            let lookup_ptr = ffi::mumbo_core_identity_cache_get_json(handle, url1.as_ptr());
            assert!(!lookup_ptr.is_null());
            let lookup_str = CStr::from_ptr(lookup_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(lookup_ptr);
            let parsed: serde_json::Value = serde_json::from_str(&lookup_str).unwrap();
            assert_eq!(parsed["user_id"], "usr_ffi_alice");
            assert_eq!(
                parsed["canonical_server_url"],
                "https://voice.example.com/team"
            );
            assert_eq!(parsed["is_credential_store_locked"], true);

            // Different port does not collide.
            assert!(ffi::mumbo_core_identity_cache_get_json(handle, url2.as_ptr()).is_null());

            assert_eq!(
                ffi::mumbo_core_identity_cache_remove(handle, url1.as_ptr()),
                ffi::MUMBO_CORE_OK
            );
            assert!(ffi::mumbo_core_identity_cache_get_json(handle, url1.as_ptr()).is_null());

            ffi::mumbo_core_identity_cache_destroy(handle);
            ffi::mumbo_core_identity_cache_destroy(std::ptr::null_mut());
        }
    }

    #[cfg(feature = "ffi")]
    #[test]
    fn ffi_parse_deep_link_json_roundtrip_and_redaction() {
        use std::ffi::{CStr, CString};
        unsafe {
            assert!(ffi::mumbo_core_parse_deep_link_json(std::ptr::null()).is_null());
            let bad_utf8 = CString::new(vec![0xff, 0xfe]).unwrap();
            assert!(ffi::mumbo_core_parse_deep_link_json(bad_utf8.as_ptr()).is_null());

            let valid =
                CString::new("https://voice.mumbo.example/join?channel_id=ops&invite=inv-7")
                    .unwrap();
            let ptr = ffi::mumbo_core_parse_deep_link_json(valid.as_ptr());
            assert!(!ptr.is_null());
            let out = CStr::from_ptr(ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(ptr);
            let json: serde_json::Value = serde_json::from_str(&out).unwrap();
            assert_eq!(json["ok"], true);
            assert_eq!(json["server_url"], "https://voice.mumbo.example");
            assert_eq!(json["channel_id"], "ops");
            assert_eq!(json["invite"], "inv-7");

            let secret = "top-secret-ffi-value-42";
            let bad = CString::new(format!(
                "mumbo://join?server=https://voice.mumbo.example&channel=ops&password={secret}"
            ))
            .unwrap();
            let err_ptr = ffi::mumbo_core_parse_deep_link_json(bad.as_ptr());
            assert!(!err_ptr.is_null());
            let err_out = CStr::from_ptr(err_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(err_ptr);
            assert!(!err_out.contains(secret));
            let err_json: serde_json::Value = serde_json::from_str(&err_out).unwrap();
            assert_eq!(err_json["ok"], false);
            assert_eq!(err_json["error_code"], "forbidden_credential_parameter");

            // Multibyte non-/join path must return structured unsupported_scheme JSON, not NULL.
            let mb = CString::new("https://voice.mumbo.example/频道").unwrap();
            let mb_ptr = ffi::mumbo_core_parse_deep_link_json(mb.as_ptr());
            assert!(!mb_ptr.is_null());
            let mb_out = CStr::from_ptr(mb_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(mb_ptr);
            let mb_json: serde_json::Value = serde_json::from_str(&mb_out).unwrap();
            assert_eq!(mb_json["ok"], false);
            assert_eq!(mb_json["error_code"], "unsupported_scheme");
        }
    }

    #[cfg(feature = "ffi")]
    #[test]
    fn ffi_model_registry_roundtrip_and_null_utf8_safety() {
        use std::ffi::{CStr, CString};

        let temp_dir = std::env::temp_dir().join(format!(
            "mumbo_core_ffi_model_registry_{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&temp_dir);
        std::fs::create_dir_all(&temp_dir).unwrap();

        let payload = b"ffi-verified-voice-model-payload-48k";
        let digest = sha256_hex(payload);
        let source_file = temp_dir.join("source.bin");
        std::fs::write(&source_file, payload).unwrap();

        let manifest_json = serde_json::json!({
            "schema_version": 1,
            "generated_at": "2026-12-25T00:00:00Z",
            "default_mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/"],
            "models": [{
                "id": "deepfilternet3.standard.48k",
                "display_name": "DeepFilterNet3 Standard (48 kHz)",
                "family": "deepfilternet3",
                "tier": "standard",
                "runtime": "tract",
                "format": "tar_gz",
                "license": "MIT OR Apache-2.0",
                "size_bytes": payload.len(),
                "checksum_algorithm": "sha256",
                "sha256": digest,
                "mirror_urls": ["https://models.example.invalid/mumbo/voice/v1/df3.tar.gz"],
                "sample_rate_hz": 48000,
                "hop_samples": 480,
                "lookahead_samples": 960,
                "min_client_version": "0.2.0",
                "capabilities": {
                    "requires_far_end_ref": false,
                    "requires_voiceprint": false,
                    "emits_target_prob": false
                }
            }]
        })
        .to_string();

        let bad_utf8 = CString::new(vec![0xff, 0xfe]).unwrap();
        let cache_dir_c = CString::new(temp_dir.to_str().unwrap()).unwrap();
        let manifest_c = CString::new(manifest_json).unwrap();
        let model_id_c = CString::new("deepfilternet3.standard.48k").unwrap();
        let source_path_c = CString::new(source_file.to_str().unwrap()).unwrap();
        let digest_c = CString::new(digest.clone()).unwrap();
        let wrong_digest_c = CString::new("0".repeat(64)).unwrap();

        unsafe {
            // NULL and bad UTF-8 guards
            assert!(ffi::mumbo_core_model_registry_create(std::ptr::null(), 1024).is_null());
            assert!(ffi::mumbo_core_model_registry_create(bad_utf8.as_ptr(), 1024).is_null());
            ffi::mumbo_core_model_registry_destroy(std::ptr::null_mut());
            assert!(ffi::mumbo_core_model_registry_list_json(std::ptr::null()).is_null());
            assert!(ffi::mumbo_core_model_registry_get_status_json(
                std::ptr::null(),
                std::ptr::null()
            )
            .is_null());
            assert!(ffi::mumbo_core_model_registry_get_resolved_path(
                std::ptr::null(),
                std::ptr::null()
            )
            .is_null());
            assert_eq!(
                ffi::mumbo_core_model_registry_load_manifest_json(
                    std::ptr::null_mut(),
                    manifest_c.as_ptr()
                ),
                ffi::MUMBO_CORE_ERR_NULL
            );
            assert_eq!(
                ffi::mumbo_core_model_registry_verify_sha256_file(
                    std::ptr::null(),
                    digest_c.as_ptr()
                ),
                ffi::MUMBO_CORE_ERR_NULL
            );
            assert_eq!(
                ffi::mumbo_core_model_registry_verify_sha256_file(
                    bad_utf8.as_ptr(),
                    digest_c.as_ptr()
                ),
                ffi::MUMBO_CORE_ERR_INVALID_INPUT
            );
            assert_eq!(
                ffi::mumbo_core_model_registry_verify_sha256_file(
                    source_path_c.as_ptr(),
                    wrong_digest_c.as_ptr()
                ),
                ffi::MUMBO_CORE_ERR_CHECKSUM
            );
            assert_eq!(
                ffi::mumbo_core_model_registry_verify_sha256_file(
                    source_path_c.as_ptr(),
                    digest_c.as_ptr()
                ),
                ffi::MUMBO_CORE_OK
            );

            // Full lifecycle round-trip
            let handle = ffi::mumbo_core_model_registry_create(cache_dir_c.as_ptr(), 1024 * 1024);
            assert!(!handle.is_null());

            assert_eq!(
                ffi::mumbo_core_model_registry_load_manifest_json(handle, bad_utf8.as_ptr()),
                ffi::MUMBO_CORE_ERR_INVALID_INPUT
            );
            assert_eq!(
                ffi::mumbo_core_model_registry_load_manifest_json(handle, manifest_c.as_ptr()),
                ffi::MUMBO_CORE_OK
            );

            let list_ptr = ffi::mumbo_core_model_registry_list_json(handle);
            assert!(!list_ptr.is_null());
            let list_str = CStr::from_ptr(list_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(list_ptr);
            let list_json: serde_json::Value = serde_json::from_str(&list_str).unwrap();
            assert_eq!(list_json.as_array().unwrap().len(), 1);
            assert_eq!(list_json[0]["state"], "not_installed");

            assert_eq!(
                ffi::mumbo_core_model_registry_install_from_file(
                    handle,
                    model_id_c.as_ptr(),
                    source_path_c.as_ptr()
                ),
                ffi::MUMBO_CORE_OK
            );

            let status_ptr =
                ffi::mumbo_core_model_registry_get_status_json(handle, model_id_c.as_ptr());
            assert!(!status_ptr.is_null());
            let status_str = CStr::from_ptr(status_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(status_ptr);
            let status_json: serde_json::Value = serde_json::from_str(&status_str).unwrap();
            assert_eq!(status_json["state"], "installed");

            let path_ptr =
                ffi::mumbo_core_model_registry_get_resolved_path(handle, model_id_c.as_ptr());
            assert!(!path_ptr.is_null());
            let resolved = CStr::from_ptr(path_ptr).to_str().unwrap().to_owned();
            ffi::mumbo_core_free_string(path_ptr);
            assert!(std::path::Path::new(&resolved).exists());

            // Cache limit 0 evicts unpinned installed model
            assert_eq!(
                ffi::mumbo_core_model_registry_set_cache_limit(handle, 0),
                ffi::MUMBO_CORE_OK
            );
            assert!(
                ffi::mumbo_core_model_registry_get_resolved_path(handle, model_id_c.as_ptr())
                    .is_null()
            );

            // Re-install and uninstall
            assert_eq!(
                ffi::mumbo_core_model_registry_set_cache_limit(handle, 1024 * 1024),
                ffi::MUMBO_CORE_OK
            );
            assert_eq!(
                ffi::mumbo_core_model_registry_install_from_file(
                    handle,
                    model_id_c.as_ptr(),
                    source_path_c.as_ptr()
                ),
                ffi::MUMBO_CORE_OK
            );
            assert_eq!(
                ffi::mumbo_core_model_registry_uninstall(handle, model_id_c.as_ptr()),
                ffi::MUMBO_CORE_OK
            );
            assert_eq!(
                ffi::mumbo_core_model_registry_uninstall(handle, model_id_c.as_ptr()),
                ffi::MUMBO_CORE_ERR_NOT_FOUND
            );

            ffi::mumbo_core_model_registry_destroy(handle);
        }

        let _ = std::fs::remove_dir_all(&temp_dir);
    }

    #[allow(clippy::too_many_arguments)]
    fn sample_typing_payload(
        scope: &str,
        identity: &str,
        channel_id: Option<&str>,
        peer_identity: Option<&str>,
        display_name: Option<&str>,
        is_typing: bool,
        updated_at: &str,
        expires_at: Option<&str>,
    ) -> TypingUpdatedPayload {
        TypingUpdatedPayload {
            scope: scope.to_string(),
            identity: identity.to_string(),
            channel_id: channel_id.map(str::to_string),
            peer_identity: peer_identity.map(str::to_string),
            is_typing,
            expires_at: expires_at.map(str::to_string),
            updated_at: updated_at.to_string(),
            display_name: display_name.map(str::to_string),
            has_avatar: Some(false),
            avatar_etag: None,
        }
    }

    fn sample_chat_message(
        scope: MessageScope,
        channel_id: Option<&str>,
        sender_identity: &str,
        recipient_identity: Option<&str>,
    ) -> ChatMessage {
        ChatMessage {
            id: "msg-1".to_string(),
            seq: 1,
            client_msg_id: "cmsg-1".to_string(),
            scope,
            channel_id: channel_id.map(str::to_string),
            sender_identity: sender_identity.to_string(),
            sender_display_name: None,
            recipient_identity: recipient_identity.map(str::to_string),
            body: "hello".to_string(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: false,
            created_at: "2026-12-26T08:00:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        }
    }

    #[test]
    fn typing_dtos_round_trip_and_omit_unset_fields() {
        let omitted_req: SetTypingRequest = serde_json::from_str("{}").expect("empty request");
        assert_eq!(omitted_req.is_typing, None);
        assert_eq!(serde_json::to_string(&omitted_req).unwrap(), "{}");

        assert_eq!(SetTypingRequest::default().is_typing, Some(true));
        let start_req = SetTypingRequest::start();
        let start_json = serde_json::to_string(&start_req).unwrap();
        assert_eq!(start_json, r#"{"is_typing":true}"#);
        assert_eq!(
            serde_json::from_str::<SetTypingRequest>(&start_json).unwrap(),
            start_req
        );

        let stop_req = SetTypingRequest::stop();
        let stop_json = serde_json::to_string(&stop_req).unwrap();
        assert_eq!(stop_json, r#"{"is_typing":false}"#);
        assert_eq!(
            serde_json::from_str::<SetTypingRequest>(&stop_json).unwrap(),
            stop_req
        );

        let channel_resp = TypingStatusResponse {
            scope: "channel".to_string(),
            channel_id: Some("general".to_string()),
            peer_identity: None,
            identity: "alice".to_string(),
            is_typing: true,
            expires_at: Some("2026-12-26T08:00:06Z".to_string()),
        };
        let channel_val = serde_json::to_value(&channel_resp).unwrap();
        assert_eq!(channel_val["scope"], "channel");
        assert_eq!(channel_val["channel_id"], "general");
        assert!(channel_val.get("peer_identity").is_none());
        assert_eq!(channel_val["expires_at"], "2026-12-26T08:00:06Z");
        assert_eq!(
            serde_json::from_value::<TypingStatusResponse>(channel_val).unwrap(),
            channel_resp
        );

        let direct_stop_resp = TypingStatusResponse {
            scope: "direct".to_string(),
            channel_id: None,
            peer_identity: Some("bob".to_string()),
            identity: "alice".to_string(),
            is_typing: false,
            expires_at: None,
        };
        let direct_val = serde_json::to_value(&direct_stop_resp).unwrap();
        assert_eq!(direct_val["scope"], "direct");
        assert!(direct_val.get("channel_id").is_none());
        assert!(direct_val.get("expires_at").is_none());
        assert_eq!(
            serde_json::from_value::<TypingStatusResponse>(direct_val).unwrap(),
            direct_stop_resp
        );

        // Minimal legacy-compatible payload
        let minimal_payload: TypingUpdatedPayload = serde_json::from_str(
            r#"{"scope":"channel","identity":"alice","is_typing":true,"updated_at":"2026-12-26T08:00:00Z"}"#,
        )
        .expect("minimal payload");
        assert_eq!(minimal_payload.channel_id, None);
        assert_eq!(minimal_payload.peer_identity, None);
        assert_eq!(minimal_payload.expires_at, None);
        assert_eq!(minimal_payload.display_name, None);
        assert_eq!(minimal_payload.has_avatar, None);
        assert_eq!(minimal_payload.avatar_etag, None);
        let minimal_val = serde_json::to_value(&minimal_payload).unwrap();
        assert!(minimal_val.get("display_name").is_none());
        assert!(minimal_val.get("has_avatar").is_none());
        assert!(minimal_val.get("avatar_etag").is_none());

        // Enriched payload + event envelope
        let enriched = TypingUpdatedPayload {
            scope: "direct".to_string(),
            identity: "alice".to_string(),
            channel_id: None,
            peer_identity: Some("bob".to_string()),
            is_typing: true,
            expires_at: Some("2026-12-26T08:00:06Z".to_string()),
            updated_at: "2026-12-26T08:00:00Z".to_string(),
            display_name: Some("Alice Wonderland".to_string()),
            has_avatar: Some(true),
            avatar_etag: Some("etag-secret-123".to_string()),
        };
        let event = TypingUpdatedEvent {
            id: 0,
            timestamp: "2026-12-26T08:00:00Z".to_string(),
            event_type: TYPING_UPDATED_EVENT_TYPE.to_string(),
            channel_id: None,
            room_name: None,
            identity: Some("alice".to_string()),
            typing: enriched,
        };
        let event_val = serde_json::to_value(&event).unwrap();
        assert_eq!(event_val["id"], 0);
        assert_eq!(event_val["type"], "typing_updated");
        assert!(event_val.get("channel_id").is_none());
        assert!(event_val.get("room_name").is_none());
        assert_eq!(
            serde_json::from_value::<TypingUpdatedEvent>(event_val).unwrap(),
            event
        );
    }

    #[test]
    fn typing_debug_redacts_direct_scope_and_shows_channel_scope() {
        let direct_payload = TypingUpdatedPayload {
            scope: "direct".to_string(),
            identity: "secret-alice".to_string(),
            channel_id: None,
            peer_identity: Some("secret-bob".to_string()),
            is_typing: true,
            expires_at: Some("2026-12-26T08:00:06Z".to_string()),
            updated_at: "2026-12-26T08:00:00Z".to_string(),
            display_name: Some("Alice SecretName".to_string()),
            has_avatar: Some(true),
            avatar_etag: Some("etag-private-999".to_string()),
        };
        let direct_event = TypingUpdatedEvent {
            id: 0,
            timestamp: "2026-12-26T08:00:00Z".to_string(),
            event_type: TYPING_UPDATED_EVENT_TYPE.to_string(),
            channel_id: None,
            room_name: None,
            identity: Some("secret-alice".to_string()),
            typing: direct_payload.clone(),
        };

        let payload_dbg = format!("{direct_payload:?}");
        let event_dbg = format!("{direct_event:?}");
        for text in [&payload_dbg, &event_dbg] {
            assert!(text.contains("<redacted>"));
            assert!(text.contains("direct"));
            assert!(text.contains("has_avatar"));
            assert!(!text.contains("secret-alice"));
            assert!(!text.contains("secret-bob"));
            assert!(!text.contains("Alice SecretName"));
            assert!(!text.contains("etag-private-999"));
        }

        let channel_payload = TypingUpdatedPayload {
            scope: "channel".to_string(),
            identity: "public-alice".to_string(),
            channel_id: Some("general".to_string()),
            peer_identity: None,
            is_typing: true,
            expires_at: Some("2026-12-26T08:00:06Z".to_string()),
            updated_at: "2026-12-26T08:00:00Z".to_string(),
            display_name: Some("Alice Public".to_string()),
            has_avatar: Some(true),
            avatar_etag: Some("etag-public-1".to_string()),
        };
        let channel_event = TypingUpdatedEvent {
            id: 0,
            timestamp: "2026-12-26T08:00:00Z".to_string(),
            event_type: TYPING_UPDATED_EVENT_TYPE.to_string(),
            channel_id: Some("general".to_string()),
            room_name: Some("mumbo-general".to_string()),
            identity: Some("public-alice".to_string()),
            typing: channel_payload.clone(),
        };

        let ch_payload_dbg = format!("{channel_payload:?}");
        let ch_event_dbg = format!("{channel_event:?}");
        for text in [&ch_payload_dbg, &ch_event_dbg] {
            assert!(text.contains("public-alice"));
            assert!(text.contains("Alice Public"));
            assert!(text.contains("etag-public-1"));
            assert!(!text.contains("<redacted>"));
        }
    }

    #[test]
    fn typing_tracker_clamps_ttls_and_rejects_expired_payloads() {
        let now = channel_switch::parse_rfc3339_millis("2026-12-26T08:00:00Z").unwrap();
        let ignored = HashSet::new();

        // Constructor lower clamp to MIN_TYPING_TTL_MS (2s)
        let mut low = TypingTracker::new(500);
        assert!(low.apply_event(
            sample_typing_payload(
                "channel",
                "alice",
                Some("gen"),
                None,
                Some("Alice"),
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert_eq!(
            low.active_for_channel("gen", "me", &ignored, now + MIN_TYPING_TTL_MS - 1)
                .len(),
            1
        );
        assert!(low
            .active_for_channel("gen", "me", &ignored, now + MIN_TYPING_TTL_MS)
            .is_empty());

        // Constructor upper clamp to MAX_TYPING_TTL_MS (10s)
        let mut high = TypingTracker::new(60_000);
        assert!(high.apply_event(
            sample_typing_payload(
                "channel",
                "alice",
                Some("gen"),
                None,
                Some("Alice"),
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert_eq!(
            high.active_for_channel("gen", "me", &ignored, now + MAX_TYPING_TTL_MS - 1)
                .len(),
            1
        );
        assert!(high
            .active_for_channel("gen", "me", &ignored, now + MAX_TYPING_TTL_MS)
            .is_empty());

        // Payload expires_at clamped to [2s, 10s], and unparseable falls back to default (6s)
        let mut tracker = TypingTracker::default();
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "short",
                Some("gen"),
                None,
                None,
                true,
                "2026-12-26T08:00:00Z",
                Some("2026-12-26T08:00:00.500Z"),
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "long",
                Some("gen"),
                None,
                None,
                true,
                "2026-12-26T08:00:00Z",
                Some("2026-12-26T08:01:00Z"),
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "bad-ts",
                Some("gen"),
                None,
                None,
                true,
                "2026-12-26T08:00:00Z",
                Some("not-rfc3339"),
            ),
            "me",
            &ignored,
            now,
        ));
        assert_eq!(
            tracker
                .active_for_channel("gen", "me", &ignored, now + 1_999)
                .len(),
            3
        );
        assert_eq!(
            tracker
                .active_for_channel("gen", "me", &ignored, now + 2_000)
                .len(),
            2
        );
        assert_eq!(
            tracker
                .active_for_channel("gen", "me", &ignored, now + 6_000)
                .len(),
            1
        );
        assert!(tracker
            .active_for_channel("gen", "me", &ignored, now + 10_000)
            .is_empty());

        // Already-expired expires_at removes existing entry instead of extending
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "alice",
                Some("gen"),
                None,
                Some("Alice"),
                true,
                "2026-12-26T08:00:00Z",
                Some("2026-12-26T08:00:06Z"),
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "alice",
                Some("gen"),
                None,
                Some("Alice"),
                true,
                "2026-12-26T08:00:01Z",
                Some("2026-12-26T08:00:01Z"),
            ),
            "me",
            &ignored,
            now + 1_000,
        ));
        assert!(tracker
            .active_for_channel("gen", "me", &ignored, now + 1_000)
            .is_empty());

        // Already-expired event with no existing entry returns false
        assert!(!tracker.apply_event(
            sample_typing_payload(
                "channel",
                "ghost",
                Some("gen"),
                None,
                None,
                true,
                "2026-12-26T08:00:00Z",
                Some("2026-12-26T07:59:59Z"),
            ),
            "me",
            &ignored,
            now,
        ));
    }

    #[test]
    fn typing_tracker_filters_invalid_self_ignored_and_sorts_deterministically() {
        let now = channel_switch::parse_rfc3339_millis("2026-12-26T08:00:00Z").unwrap();
        let mut ignored = HashSet::new();
        ignored.insert("muted-user".to_string());
        let mut tracker = TypingTracker::default();

        // Fail-closed invalid inputs
        assert!(!tracker.apply_event(
            sample_typing_payload(
                "unknown",
                "alice",
                Some("gen"),
                None,
                None,
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(!tracker.apply_event(
            sample_typing_payload(
                "channel",
                "alice",
                Some("   "),
                None,
                None,
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(!tracker.apply_event(
            sample_typing_payload(
                "channel",
                "   ",
                Some("gen"),
                None,
                None,
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(!tracker.apply_event(
            sample_typing_payload(
                "direct",
                "alice",
                None,
                None,
                None,
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(!tracker.apply_event(
            sample_typing_payload(
                "direct",
                "alice",
                None,
                Some("charlie"),
                None,
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));

        // Self & ignored excluded
        assert!(!tracker.apply_event(
            sample_typing_payload(
                "channel",
                "me",
                Some("gen"),
                None,
                Some("Me"),
                true,
                "2026-12-26T08:00:01Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(!tracker.apply_event(
            sample_typing_payload(
                "channel",
                "muted-user",
                Some("gen"),
                None,
                Some("Muted"),
                true,
                "2026-12-26T08:00:01Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));

        // Deterministic sort: updated_at DESC, display_name ASC (case-insensitive), identity ASC
        for payload in [
            sample_typing_payload(
                "channel",
                "id-z",
                Some("gen"),
                None,
                Some("bob"),
                true,
                "2026-12-26T08:00:02Z",
                None,
            ),
            sample_typing_payload(
                "channel",
                "id-a",
                Some("gen"),
                None,
                Some("Bob"),
                true,
                "2026-12-26T08:00:02Z",
                None,
            ),
            sample_typing_payload(
                "channel",
                "id-c",
                Some("gen"),
                None,
                Some("alice"),
                true,
                "2026-12-26T08:00:02Z",
                None,
            ),
            sample_typing_payload(
                "channel",
                "id-new",
                Some("gen"),
                None,
                Some("Zoe"),
                true,
                "2026-12-26T08:00:03Z",
                None,
            ),
            sample_typing_payload(
                "channel",
                "alpha-fallback",
                Some("gen"),
                None,
                Some("   "),
                true,
                "2026-12-26T08:00:02Z",
                None,
            ),
        ] {
            assert!(tracker.apply_event(payload, "me", &ignored, now));
        }
        let ids: Vec<String> = tracker
            .active_for_channel("gen", "me", &ignored, now)
            .into_iter()
            .map(|p| p.identity)
            .collect();
        assert_eq!(
            ids,
            vec!["id-new", "id-c", "alpha-fallback", "id-a", "id-z"]
        );

        // Newly ignored user is filtered out on read without mutating other users
        let mut ignored_extra = ignored.clone();
        ignored_extra.insert("id-new".to_string());
        let filtered: Vec<String> = tracker
            .active_for_channel("gen", "me", &ignored_extra, now)
            .into_iter()
            .map(|p| p.identity)
            .collect();
        assert_eq!(filtered, vec!["id-c", "alpha-fallback", "id-a", "id-z"]);

        // Refresh extends TTL
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "id-new",
                Some("gen"),
                None,
                Some("Zoe"),
                true,
                "2026-12-26T08:00:04Z",
                None,
            ),
            "me",
            &ignored,
            now + 4_000,
        ));
        let remaining = tracker.active_for_channel("gen", "me", &ignored, now + 6_000);
        assert_eq!(remaining.len(), 1);
        assert_eq!(remaining[0].identity, "id-new");

        // Explicit stop removes entry; duplicate stop returns false
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "id-new",
                Some("gen"),
                None,
                Some("Zoe"),
                false,
                "2026-12-26T08:00:05Z",
                None,
            ),
            "me",
            &ignored,
            now + 6_500,
        ));
        assert!(!tracker.apply_event(
            sample_typing_payload(
                "channel",
                "id-new",
                Some("gen"),
                None,
                Some("Zoe"),
                false,
                "2026-12-26T08:00:05Z",
                None,
            ),
            "me",
            &ignored,
            now + 6_500,
        ));
    }

    #[test]
    fn typing_tracker_clear_on_message_and_prune_drop_empty_buckets() {
        let now = channel_switch::parse_rfc3339_millis("2026-12-26T08:00:00Z").unwrap();
        let ignored = HashSet::new();
        let mut tracker = TypingTracker::default();

        // Channel message clears channel typer
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "alice",
                Some("gen"),
                None,
                Some("Alice"),
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(tracker.clear_on_message(
            &sample_chat_message(MessageScope::Channel, Some("gen"), "alice", None),
            "me",
        ));
        assert!(tracker.channels.is_empty());

        // Tree message clears typer in target channel
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "bob",
                Some("sub-1"),
                None,
                Some("Bob"),
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(tracker.clear_on_message(
            &sample_chat_message(MessageScope::Tree, Some("sub-1"), "bob", None),
            "me",
        ));
        assert!(tracker.channels.is_empty());

        // Direct typing tracked and cleared on peer DM (self-sent ignored)
        assert!(tracker.apply_event(
            sample_typing_payload(
                "direct",
                "carol",
                None,
                Some("me"),
                Some("Carol"),
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert_eq!(
            tracker
                .active_for_direct("carol", "me", &ignored, now)
                .len(),
            1
        );
        assert!(!tracker.clear_on_message(
            &sample_chat_message(MessageScope::Direct, None, "me", Some("carol")),
            "me",
        ));
        assert!(!tracker.clear_on_message(
            &sample_chat_message(MessageScope::Direct, None, "carol", Some("other")),
            "me",
        ));
        assert!(tracker.clear_on_message(
            &sample_chat_message(MessageScope::Direct, None, "carol", Some("me")),
            "me",
        ));
        assert!(tracker.direct.is_empty());

        // prune_expired removes expired entries and drops empty buckets
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "alice",
                Some("gen"),
                None,
                Some("Alice"),
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(tracker.apply_event(
            sample_typing_payload(
                "direct",
                "dave",
                None,
                Some("me"),
                Some("Dave"),
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert_eq!(tracker.prune_expired(now + DEFAULT_TYPING_TTL_MS), 2);
        assert!(tracker.channels.is_empty());
        assert!(tracker.direct.is_empty());

        // clear_channel & clear_all
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "a",
                Some("c1"),
                None,
                None,
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        assert!(tracker.apply_event(
            sample_typing_payload(
                "channel",
                "b",
                Some("c2"),
                None,
                None,
                true,
                "2026-12-26T08:00:00Z",
                None,
            ),
            "me",
            &ignored,
            now,
        ));
        tracker.clear_channel("c1");
        assert!(tracker
            .active_for_channel("c1", "me", &ignored, now)
            .is_empty());
        assert_eq!(
            tracker.active_for_channel("c2", "me", &ignored, now).len(),
            1
        );
        tracker.clear_all();
        assert!(tracker.channels.is_empty());
        assert!(tracker.direct.is_empty());
    }

    #[test]
    fn format_typing_summary_covers_all_counts_and_fallbacks() {
        let alice = sample_typing_payload(
            "channel",
            "alice-id",
            Some("gen"),
            None,
            Some("Alice"),
            true,
            "2026-12-26T08:00:04Z",
            None,
        );
        let bob = sample_typing_payload(
            "channel",
            "bob-id",
            Some("gen"),
            None,
            Some("Bob"),
            true,
            "2026-12-26T08:00:03Z",
            None,
        );
        let carol = sample_typing_payload(
            "channel",
            "carol-id",
            Some("gen"),
            None,
            Some("Carol"),
            true,
            "2026-12-26T08:00:02Z",
            None,
        );
        let dave_blank = sample_typing_payload(
            "channel",
            "dave-id",
            Some("gen"),
            None,
            Some("   "),
            true,
            "2026-12-26T08:00:01Z",
            None,
        );

        assert_eq!(format_typing_summary(&[], 2), None);
        assert_eq!(
            format_typing_summary(std::slice::from_ref(&alice), 0).as_deref(),
            Some("1 person is typing…")
        );
        assert_eq!(
            format_typing_summary(&[alice.clone(), bob.clone(), carol.clone()], 0).as_deref(),
            Some("3 people are typing…")
        );
        assert_eq!(
            format_typing_summary(std::slice::from_ref(&alice), 2).as_deref(),
            Some("Alice is typing…")
        );
        assert_eq!(
            format_typing_summary(&[alice.clone(), bob.clone()], 2).as_deref(),
            Some("Alice and Bob are typing…")
        );
        assert_eq!(
            format_typing_summary(&[alice.clone(), bob.clone(), carol.clone()], 3).as_deref(),
            Some("Alice, Bob, and Carol are typing…")
        );
        assert_eq!(
            format_typing_summary(
                &[
                    alice.clone(),
                    bob.clone(),
                    carol.clone(),
                    dave_blank.clone()
                ],
                2
            )
            .as_deref(),
            Some("Alice, Bob, and 2 more are typing…")
        );
        assert_eq!(
            format_typing_summary(&[dave_blank], 2).as_deref(),
            Some("dave-id is typing…")
        );
    }

    #[test]
    fn public_status_response_serde_and_capacity_helpers() {
        // 1. Full payload with active_users < max_users (8/64)
        let full_json = r#"{
            "status": "ok",
            "version": "0.1.0",
            "channel_count": 3,
            "active_users": 8,
            "max_users": 64,
            "allow_anonymous": true,
            "server_loopback_enabled": true,
            "server_time": "2026-12-24T19:30:00Z"
        }"#;
        let full: PublicStatusResponse =
            serde_json::from_str(full_json).expect("valid full PublicStatusResponse");
        assert_eq!(full.status, "ok");
        assert_eq!(full.version, "0.1.0");
        assert_eq!(full.channel_count, 3);
        assert_eq!(full.active_users, Some(8));
        assert_eq!(full.max_users, Some(64));
        assert!(full.allow_anonymous);
        assert_eq!(full.server_loopback_enabled, Some(true));
        assert_eq!(full.server_time, "2026-12-24T19:30:00Z");
        assert!(!full.is_full());
        assert_eq!(full.format_user_count().as_deref(), Some("8/64"));
        let full_value = serde_json::to_value(&full).expect("serialize full");
        assert_eq!(
            serde_json::from_value::<PublicStatusResponse>(full_value.clone())
                .expect("round-trip full"),
            full
        );
        let full_obj = full_value.as_object().expect("object");
        assert_eq!(
            full_obj.get("active_users").and_then(|v| v.as_u64()),
            Some(8)
        );
        assert_eq!(full_obj.get("max_users").and_then(|v| v.as_u64()), Some(64));
        assert_eq!(
            full_obj
                .get("server_loopback_enabled")
                .and_then(|v| v.as_bool()),
            Some(true)
        );

        // 2. Unlimited capacity (max_users = 0)
        let unlimited_json = r#"{
            "status": "ok",
            "version": "0.1.0",
            "channel_count": 4,
            "active_users": 5,
            "max_users": 0,
            "allow_anonymous": false,
            "server_loopback_enabled": false,
            "server_time": "2026-12-24T19:31:00Z"
        }"#;
        let unlimited: PublicStatusResponse =
            serde_json::from_str(unlimited_json).expect("valid unlimited PublicStatusResponse");
        assert_eq!(unlimited.active_users, Some(5));
        assert_eq!(unlimited.max_users, Some(0));
        assert!(!unlimited.allow_anonymous);
        assert_eq!(unlimited.server_loopback_enabled, Some(false));
        assert!(!unlimited.is_full());
        assert_eq!(unlimited.format_user_count().as_deref(), Some("5"));
        let unlimited_value = serde_json::to_value(&unlimited).expect("serialize unlimited");
        assert_eq!(
            unlimited_value
                .get("max_users")
                .and_then(serde_json::Value::as_u64),
            Some(0)
        );
        assert_eq!(
            unlimited_value
                .get("server_loopback_enabled")
                .and_then(serde_json::Value::as_bool),
            Some(false)
        );
        assert_eq!(
            serde_json::from_value::<PublicStatusResponse>(unlimited_value)
                .expect("round-trip unlimited"),
            unlimited
        );

        // 3. Zero active users with unlimited (0) and capped (10) capacity
        let zero_unlimited = PublicStatusResponse {
            active_users: Some(0),
            max_users: Some(0),
            ..full.clone()
        };
        assert!(!zero_unlimited.is_full());
        assert_eq!(zero_unlimited.format_user_count().as_deref(), Some("0"));
        let zero_capped = PublicStatusResponse {
            active_users: Some(0),
            max_users: Some(10),
            ..full.clone()
        };
        assert!(!zero_capped.is_full());
        assert_eq!(zero_capped.format_user_count().as_deref(), Some("0/10"));
        let zero_no_max = PublicStatusResponse {
            active_users: Some(0),
            max_users: None,
            ..full.clone()
        };
        assert!(!zero_no_max.is_full());
        assert_eq!(zero_no_max.format_user_count().as_deref(), Some("0"));

        // 4a. Privacy-omitted active_users (max_users = 0 present) and omitted server_loopback_enabled
        let partial_privacy_json = r#"{
            "status": "degraded",
            "version": "0.1.0",
            "channel_count": 2,
            "max_users": 0,
            "allow_anonymous": true,
            "server_time": "2026-12-24T19:32:00Z"
        }"#;
        let partial_privacy: PublicStatusResponse = serde_json::from_str(partial_privacy_json)
            .expect("valid partial privacy PublicStatusResponse");
        assert_eq!(partial_privacy.status, "degraded");
        assert_eq!(partial_privacy.active_users, None);
        assert_eq!(partial_privacy.max_users, Some(0));
        assert_eq!(partial_privacy.server_loopback_enabled, None);
        assert!(!partial_privacy.is_full());
        assert_eq!(partial_privacy.format_user_count(), None);
        let partial_value =
            serde_json::to_value(&partial_privacy).expect("serialize partial privacy");
        let partial_obj = partial_value.as_object().expect("object");
        assert!(!partial_obj.contains_key("active_users"));
        assert_eq!(
            partial_obj.get("max_users").and_then(|v| v.as_u64()),
            Some(0)
        );
        assert!(!partial_obj.contains_key("server_loopback_enabled"));
        assert_eq!(
            serde_json::from_value::<PublicStatusResponse>(partial_value)
                .expect("round-trip partial privacy"),
            partial_privacy
        );

        // 4b. Privacy-omitted active_users, max_users, and server_loopback_enabled
        let full_privacy_json = r#"{
            "status": "ok",
            "version": "0.1.0",
            "channel_count": 0,
            "allow_anonymous": false,
            "server_time": "2026-12-24T19:33:00Z"
        }"#;
        let full_privacy: PublicStatusResponse = serde_json::from_str(full_privacy_json)
            .expect("valid full privacy PublicStatusResponse");
        assert_eq!(full_privacy.active_users, None);
        assert_eq!(full_privacy.max_users, None);
        assert_eq!(full_privacy.server_loopback_enabled, None);
        assert!(!full_privacy.is_full());
        assert_eq!(full_privacy.format_user_count(), None);
        let full_privacy_value =
            serde_json::to_value(&full_privacy).expect("serialize full privacy");
        let full_privacy_obj = full_privacy_value.as_object().expect("object");
        assert!(!full_privacy_obj.contains_key("active_users"));
        assert!(!full_privacy_obj.contains_key("max_users"));
        assert!(!full_privacy_obj.contains_key("server_loopback_enabled"));
        assert_eq!(
            serde_json::from_value::<PublicStatusResponse>(full_privacy_value)
                .expect("round-trip full privacy"),
            full_privacy
        );
        let privacy_with_cap = PublicStatusResponse {
            active_users: None,
            max_users: Some(10),
            ..full_privacy
        };
        assert!(!privacy_with_cap.is_full());
        assert_eq!(privacy_with_cap.format_user_count(), None);

        // 5. Full capacity (active == max) and over capacity (active > max)
        let at_capacity = PublicStatusResponse {
            active_users: Some(16),
            max_users: Some(16),
            ..full.clone()
        };
        assert!(at_capacity.is_full());
        assert_eq!(at_capacity.format_user_count().as_deref(), Some("16/16"));

        let over_capacity = PublicStatusResponse {
            active_users: Some(18),
            max_users: Some(16),
            ..full
        };
        assert!(over_capacity.is_full());
        assert_eq!(over_capacity.format_user_count().as_deref(), Some("18/16"));
    }
}
