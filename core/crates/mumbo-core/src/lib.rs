//! Shared protocol types, hierarchical channel tree logic, and C ABI boundary
//! for Mumbo native desktop clients (Linux GTK4/libadwaita and Windows WinUI 3).

use std::collections::{HashMap, HashSet};

use serde::{Deserialize, Serialize};

pub mod channel_switch;
pub mod mcp;
pub mod mcp_http;
pub mod preset_v2;
pub mod recovery;
pub mod vad;

pub use preset_v2::*;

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
    #[serde(default)]
    pub allow_screen_share: bool,
    #[serde(default)]
    pub allow_video: bool,
    #[serde(default)]
    pub e2ee_enabled: bool,
    #[serde(default = "default_e2ee_mode")]
    pub e2ee_mode: String,
    pub expires_at: String,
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
    pub created_at: String,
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
    pub unread_count: usize,
    pub updated_at: String,
}

/// Request payload for `PUT /api/v1/channels/{id}/read-cursor`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SetReadCursorRequest {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    pub last_read_message_id: String,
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
        };
        let v = serde_json::to_value(&req).expect("serialize CreateMessageRequest");
        assert_eq!(v["format"], "plain");
        assert!(v.get("sender_identity").is_none());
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
}
