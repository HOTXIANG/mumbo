//! Shared protocol types, hierarchical channel tree logic, and C ABI boundary
//! for Mumbo native desktop clients (Linux GTK4/libadwaita and Windows WinUI 3).

use std::collections::{HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

pub mod mcp;
pub mod mcp_http;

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
pub mod ffi {
    use super::*;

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

    #[test]
    fn ffi_filter_channel_tree_roundtrip_and_error_handling() {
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

    #[test]
    fn ffi_channel_tree_roundtrip_and_null_safety() {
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

    #[test]
    fn ffi_mcp_handle_roundtrip_and_null_safety() {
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
}
