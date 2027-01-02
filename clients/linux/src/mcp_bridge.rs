//! Reusable Linux desktop MCP debug bridge adapter backed by `mumbo_core::mcp`.
//!
//! Compiles and runs offline tests without requiring a live GTK4 display.
//! Never serializes JWTs, join tokens, WHIP stream keys, ingest URLs, API
//! secrets, raw credentials, private DM peer identities, social aliases, or
//! message bodies.

use mumbo_core::mcp::{
    ClientActionHandler, ClientMcpServer, SimulatedRpcEvent, VoiceConnectionState,
};
use serde::Serialize;

use crate::state::SessionSnapshot;
use crate::voice::{voice_backend_name, TransmitMode};

/// Sanitized snapshot of the Linux client session and active voice backend
/// (`"mock"` or `"mumbo-voice-livekit"`). Deliberately omits all tokens,
/// secrets, credentials, WHIP stream keys, ingest URLs, private DM identities,
/// social aliases, and message bodies.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct LinuxMcpVoiceParticipant {
    pub identity: String,
    pub display_name: String,
    pub is_speaking: bool,
    pub is_muted: bool,
    pub is_deafened: bool,
    pub is_local: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct LinuxMcpStateSnapshot {
    pub platform: &'static str,
    pub voice_backend: String,
    pub is_connected: bool,
    pub server_name: Option<String>,
    pub latency_ms: Option<u64>,
    pub voice_state: VoiceConnectionState,
    pub selected_channel_id: Option<String>,
    pub active_channel_id: Option<String>,
    pub is_muted: bool,
    pub is_deafened: bool,
    pub is_transmitting: bool,
    pub transmit_mode: &'static str,
    pub channel_count: usize,
    pub presence_count: usize,
    pub local_participants: Vec<LinuxMcpVoiceParticipant>,
    // Canonical v2 sanitized state derived from `crate::state::SessionSnapshot`.
    // Note: `VoiceAiBackend` state lives on `MumboSessionState` (not `SessionSnapshot`)
    // and is therefore intentionally omitted here rather than fabricated.
    pub channel_unread_count: u64,
    pub direct_unread_count: u64,
    pub total_unread_count: u64,
    pub total_unread_mention_count: u64,
    pub dm_conversation_count: usize,
    pub dm_message_count: usize,
    pub has_active_direct_target: bool,
    pub dm_section_expanded: bool,
    pub ignored_count: usize,
    pub social_alias_count: usize,
    pub active_typer_count: usize,
    pub loopback_mode: &'static str,
    pub loopback_active: bool,
    pub loopback_uplink_paused: bool,
    pub stage_layout_mode: &'static str,
    pub live_stream_count: usize,
    pub subscribed_stream_count: usize,
    pub has_watched_stream: bool,
    pub auto_watch_live: bool,
    pub has_ephemeral_whip_session: bool,
}

fn derive_stage_layout_mode(snapshot: &SessionSnapshot) -> &'static str {
    if snapshot.watched_stream_id.is_some() {
        "spotlight"
    } else if !snapshot.subscribed_stream_ids.is_empty() {
        "grid"
    } else {
        "hidden"
    }
}

/// Projects a [`SessionSnapshot`] into a sanitized [`LinuxMcpStateSnapshot`]
/// reflecting the active voice backend (`LiveKitVoiceAdapter` when compiled
/// with `--features livekit-voice`).
pub fn snapshot_from_session(
    snapshot: &SessionSnapshot,
    voice_backend: impl Into<String>,
) -> LinuxMcpStateSnapshot {
    let channel_unread_count = snapshot
        .channel_unread_counts
        .values()
        .copied()
        .fold(0u64, u64::saturating_add);
    let direct_unread_count = snapshot.total_direct_unread_count();
    let total_unread_count = channel_unread_count.saturating_add(direct_unread_count);
    let total_unread_mention_count = snapshot
        .channel_mention_counts
        .values()
        .copied()
        .fold(0u64, u64::saturating_add);
    let live_stream_count = snapshot
        .live_streams_by_channel
        .values()
        .map(Vec::len)
        .sum();

    LinuxMcpStateSnapshot {
        platform: "linux",
        voice_backend: voice_backend.into(),
        is_connected: snapshot.is_connected,
        server_name: snapshot.server_info.as_ref().map(|s| s.name.clone()),
        latency_ms: snapshot.latency_ms,
        voice_state: snapshot.voice_state.clone(),
        selected_channel_id: snapshot.selected_channel_id.clone(),
        active_channel_id: snapshot.active_channel_id.clone(),
        is_muted: snapshot.is_muted,
        is_deafened: snapshot.is_deafened,
        is_transmitting: snapshot.is_transmitting,
        transmit_mode: match snapshot.transmit_mode {
            TransmitMode::VoiceActivity => "vad",
            TransmitMode::PushToTalk => "ptt",
        },
        channel_count: snapshot.flat_channels.len(),
        presence_count: snapshot.presence.len(),
        local_participants: snapshot
            .local_participants
            .iter()
            .map(|p| LinuxMcpVoiceParticipant {
                identity: p.identity.clone(),
                display_name: p.display_name.clone(),
                is_speaking: p.is_speaking,
                is_muted: p.is_muted,
                is_deafened: p.is_deafened,
                is_local: p.is_local,
            })
            .collect(),
        channel_unread_count,
        direct_unread_count,
        total_unread_count,
        total_unread_mention_count,
        dm_conversation_count: snapshot.direct_conversations.len(),
        dm_message_count: snapshot.direct_messages.len(),
        has_active_direct_target: snapshot.active_direct_target.is_some(),
        dm_section_expanded: snapshot.dm_section_expanded,
        ignored_count: snapshot.ignored_identities.len(),
        social_alias_count: snapshot.social_aliases.len(),
        active_typer_count: snapshot.active_typers.len(),
        loopback_mode: snapshot.loopback.mode.as_str(),
        loopback_active: snapshot.loopback.mode.is_active(),
        loopback_uplink_paused: snapshot.loopback.uplink_paused,
        stage_layout_mode: derive_stage_layout_mode(snapshot),
        live_stream_count,
        subscribed_stream_count: snapshot.subscribed_stream_ids.len(),
        has_watched_stream: snapshot.watched_stream_id.is_some(),
        auto_watch_live: snapshot.auto_watch_live,
        has_ephemeral_whip_session: snapshot.has_ephemeral_whip_session,
    }
}

/// Projects a [`SessionSnapshot`] using the active compile-time voice backend name.
pub fn current_snapshot_from_session(snapshot: &SessionSnapshot) -> LinuxMcpStateSnapshot {
    snapshot_from_session(snapshot, voice_backend_name())
}

/// Records a sanitized voice/session snapshot onto a [`ClientMcpServer`] without
/// ever writing JWTs, tokens, or credentials to its event ring buffer.
pub fn record_session_snapshot_event(
    server: &mut ClientMcpServer,
    server_url: Option<String>,
    snapshot: &SessionSnapshot,
) {
    server.set_server_url(server_url);
    let sanitized = current_snapshot_from_session(snapshot);
    let data = serde_json::to_value(&sanitized).ok();
    server.record_event(
        "linux_voice_snapshot",
        sanitized.voice_backend.as_str(),
        data,
    );
}

/// Creates a [`ClientMcpServer`] labeled `"linux"` with an optional action handler.
pub fn new_linux_mcp_server(handler: Option<Box<dyn ClientActionHandler>>) -> ClientMcpServer {
    match handler {
        Some(h) => ClientMcpServer::with_handler("linux", h),
        None => ClientMcpServer::new("linux"),
    }
}

/// Recording [`ClientActionHandler`] useful for bridging MCP debug actions into
/// GTK4/tokio channels and for offline unit tests.
#[derive(Debug, Default)]
pub struct LinuxMcpEventRecorder {
    pub selected_channels: Vec<String>,
    pub transmit_states: Vec<(String, bool)>,
    pub rpc_events: Vec<SimulatedRpcEvent>,
}

impl ClientActionHandler for LinuxMcpEventRecorder {
    fn on_select_channel(&mut self, channel_id: &str) {
        self.selected_channels.push(channel_id.to_string());
    }

    fn on_transmit_mode(&mut self, mode: &str, transmitting: bool) {
        self.transmit_states.push((mode.to_string(), transmitting));
    }

    fn on_rpc(&mut self, rpc: &SimulatedRpcEvent) {
        self.rpc_events.push(rpc.clone());
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::{LiveStream, LiveStreamSource, LiveStreamStatus};
    use crate::state::{ActiveDirectTarget, ChannelMessage};
    use crate::voice::{LoopbackMode, LoopbackState, ParticipantState};
    use mumbo_core::mcp::{
        ClientDirectMessage, LiveStageSnapshot, LoopbackStatus, SocialRelation, VoiceAiSettings,
    };
    use mumbo_core::{DirectConversation, TypingUpdatedPayload};
    use serde_json::{json, Value};
    use std::collections::{BTreeSet, HashMap, HashSet};
    use std::sync::{Arc, Mutex};

    #[derive(Debug, Default)]
    struct V2CallbackState {
        dm_ids: Vec<String>,
        reactions: Vec<(String, String, String, String)>,
        social_updates: usize,
        voice_ai_tiers: Vec<String>,
        loopback_modes: Vec<String>,
        live_stage_layouts: Vec<String>,
    }

    struct V2RecordingHandler(Arc<Mutex<V2CallbackState>>);

    impl ClientActionHandler for V2RecordingHandler {
        fn on_send_dm(&mut self, msg: &ClientDirectMessage) {
            self.0.lock().expect("lock").dm_ids.push(msg.id.clone());
        }

        fn on_toggle_reaction(
            &mut self,
            scope: &str,
            _target_id: &str,
            message_id: &str,
            emoji: &str,
            action: &str,
            _actor: &str,
        ) {
            self.0.lock().expect("lock").reactions.push((
                scope.to_string(),
                message_id.to_string(),
                emoji.to_string(),
                action.to_string(),
            ));
        }

        fn on_social_relation(&mut self, _relation: &SocialRelation) {
            self.0.lock().expect("lock").social_updates += 1;
        }

        fn on_voice_ai(&mut self, voice_ai: &VoiceAiSettings) {
            self.0
                .lock()
                .expect("lock")
                .voice_ai_tiers
                .push(voice_ai.tier.clone());
        }

        fn on_loopback(&mut self, loopback: &LoopbackStatus) {
            self.0
                .lock()
                .expect("lock")
                .loopback_modes
                .push(loopback.mode.clone());
        }

        fn on_live_stage(&mut self, stage: &LiveStageSnapshot) {
            self.0
                .lock()
                .expect("lock")
                .live_stage_layouts
                .push(stage.layout_mode.clone());
        }
    }

    fn rpc(srv: &mut ClientMcpServer, req: Value) -> Value {
        let raw = srv
            .handle_json(&serde_json::to_string(&req).expect("encode rpc request"))
            .expect("rpc response");
        serde_json::from_str(&raw).expect("decode rpc response")
    }

    fn sample_session_snapshot() -> SessionSnapshot {
        SessionSnapshot {
            is_connected: true,
            server_info: Some(mumbo_core::ServerInfo {
                name: "Mumbo Dev".to_string(),
                version: "0.1.0".to_string(),
                protocol_version: "1".to_string(),
                livekit_url: "ws://127.0.0.1:7880".to_string(),
                root_channel_id: "root".to_string(),
                channel_count: 1,
                mcp_endpoint: Some("/mcp".to_string()),
                capabilities: None,
            }),
            server_capabilities: crate::api::ServerCapabilities::default(),
            latency_ms: Some(12),
            bookmarks: Vec::new(),
            recent_bookmarks: Vec::new(),
            last_ping_ms: HashMap::new(),
            server_probes: HashMap::new(),
            flat_channels: Vec::new(),
            channel_capabilities: HashMap::new(),
            channel_node_routing: HashMap::new(),
            active_routing: crate::state::ActiveSplitRoutingSnapshot::default(),
            admin_media_nodes: Vec::new(),
            can_edit_media_nodes: false,
            channel_move_permissions: HashMap::new(),
            participant_avatar_urls: HashMap::new(),
            can_moderate_participants: false,
            search_query: String::new(),
            selected_channel_id: Some("general".to_string()),
            active_channel_id: Some("general".to_string()),
            voice_state: VoiceConnectionState::Connected {
                room_name: "mumbo-general".to_string(),
            },
            is_muted: false,
            is_deafened: false,
            is_transmitting: true,
            transmit_mode: TransmitMode::PushToTalk,
            loopback: LoopbackState::default(),
            loopback_disabled_reason: None,
            loopback_error: None,
            workspace_page: crate::state::WorkspacePage::Channels,
            preferences_tab: None,
            local_mic_preview_active: false,
            local_mic_preview_level: 0.0,
            local_audio_level: 0.0,
            local_input_monitor_level: 0.0,
            local_input_monitor_dbfs: mumbo_voice::METER_FLOOR_DBFS,
            mic_preview_error: None,
            ptt_active: true,
            local_processor_active: true,
            local_gate_open: true,
            local_speaking: true,
            mixer_tracks: crate::state::default_mixer_tracks(),
            remote_mixer_tracks: Vec::new(),
            selected_mixer_track: 0,
            audio_settings: crate::state::AudioSettings::default(),
            audio_role: crate::state::AudioRole::default(),
            audio_role_status: crate::state::AudioRoleStatus::default(),
            downlink_audio: crate::state::DownlinkAudioStatusSnapshot::default(),
            user_audio_settings: HashMap::new(),
            messages: Vec::new(),
            ptt_backend: crate::hotkey::PttBackend::WindowFocusFallback,
            ptt_hotkey: crate::hotkey::GlobalHotkeyBinding::default_ptt(),
            presence: Vec::new(),
            local_participants: vec![ParticipantState {
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                is_speaking: true,
                is_muted: false,
                is_deafened: false,
                is_local: true,
            }],
            switch_status: crate::voice::ChannelSwitchStatus::default(),
            switch_target_channel_name: None,
            is_refreshing: false,
            last_join_timing: crate::state::JoinTimingDiagnostics::default(),
            live_streams_by_channel: HashMap::new(),
            live_config_by_channel: HashMap::new(),
            watched_stream_id: None,
            subscribed_stream_ids: Vec::new(),
            auto_watch_live: false,
            stream_audio_overrides: HashMap::new(),
            has_ephemeral_whip_session: false,
            live_tracks: crate::state::LiveTracksSnapshot::default(),
            live_error: None,
            channel_unread_counts: HashMap::new(),
            channel_mention_counts: HashMap::new(),
            direct_unread_counts: HashMap::new(),
            direct_conversations: Vec::new(),
            active_direct_target: None,
            direct_messages: Vec::new(),
            dm_section_expanded: true,
            ignored_identities: HashSet::new(),
            channel_read_cursors: HashMap::new(),
            direct_peer_receipts: HashMap::new(),
            social_aliases: HashMap::new(),
            active_typers: Vec::new(),
            session_scope_generation: 0,
            event_sequence_applied: 0,
            server_key: String::new(),
            local_identity: Some("alice".to_string()),
            auth_summary: None,
            active_join_token_identity: None,
            direct_message_requires_account: false,
            credential_store_fallback_notice: None,
            hydrated_identities: HashMap::new(),
            hydrated_locked_urls: HashSet::new(),
            remembered_password_urls: HashSet::new(),
            account_password_owners: HashMap::new(),
            active_has_remembered_password: false,
        }
    }

    fn seed_live_stream(channel_id: &str, stream_id: &str, title: &str) -> LiveStream {
        LiveStream {
            stream_id: stream_id.to_string(),
            channel_id: channel_id.to_string(),
            room_name: format!("mumbo-{channel_id}"),
            source: LiveStreamSource::Whip,
            ingress_id: Some("ing-1".to_string()),
            participant_identity: "bob".to_string(),
            owner_identity: Some("bob".to_string()),
            title: Some(title.to_string()),
            preset: None,
            enable_transcoding: Some(true),
            status: LiveStreamStatus::Live,
            has_stream_key: Some(true),
            track_sid: None,
            has_audio: true,
            has_video: true,
            started_at: Some("2026-12-27T06:00:00Z".to_string()),
            updated_at: Some("2026-12-27T06:01:00Z".to_string()),
        }
    }

    #[test]
    fn linux_mcp_bridge_reports_platform_and_extended_tools() {
        let mut srv = new_linux_mcp_server(Some(Box::new(LinuxMcpEventRecorder::default())));
        let resp = srv
            .handle_json(r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            .expect("tools/list response");
        assert!(resp.contains("client_set_transmit_mode"));
        assert!(resp.contains("client_simulate_rpc"));

        let state = srv
            .handle_json(
                r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"client_get_state","arguments":{}}}"#,
            )
            .expect("state response");
        assert!(state.contains("\"linux\""));
    }

    #[test]
    fn snapshot_from_session_reflects_livekit_voice_state_without_secrets() {
        let session_snap = sample_session_snapshot();

        let mcp_snap = snapshot_from_session(&session_snap, "mumbo-voice-livekit");
        assert_eq!(mcp_snap.platform, "linux");
        assert_eq!(mcp_snap.voice_backend, "mumbo-voice-livekit");
        assert_eq!(mcp_snap.transmit_mode, "ptt");
        assert!(mcp_snap.is_transmitting);
        assert_eq!(mcp_snap.active_channel_id.as_deref(), Some("general"));
        assert_eq!(mcp_snap.local_participants.len(), 1);
        assert_eq!(mcp_snap.loopback_mode, "off");
        assert!(!mcp_snap.loopback_active);
        assert_eq!(mcp_snap.stage_layout_mode, "hidden");
        assert_eq!(mcp_snap.total_unread_count, 0);

        let json = serde_json::to_string(&mcp_snap).expect("serialize");
        assert!(json.contains("\"mumbo-voice-livekit\""));
        assert!(json.contains("\"mumbo-general\""));
        assert!(!json.contains("token"));
        assert!(!json.contains("secret"));

        let mut srv = new_linux_mcp_server(None);
        record_session_snapshot_event(
            &mut srv,
            Some("http://127.0.0.1:8080".to_string()),
            &session_snap,
        );
        let events = srv
            .handle_json(
                r#"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"client_list_events","arguments":{}}}"#,
            )
            .expect("events response");
        assert!(events.contains("linux_voice_snapshot"));
        assert!(events.contains(voice_backend_name()));
        assert!(!events.contains("token"));
    }

    #[test]
    fn snapshot_from_session_projects_sanitized_v2_fields_and_redacts_private_data() {
        let mut session_snap = sample_session_snapshot();
        session_snap
            .channel_unread_counts
            .insert("general".to_string(), 3);
        session_snap
            .channel_unread_counts
            .insert("dev".to_string(), 2);
        session_snap
            .channel_mention_counts
            .insert("general".to_string(), 1);
        session_snap
            .channel_mention_counts
            .insert("dev".to_string(), 2);
        session_snap
            .direct_unread_counts
            .insert("secret-dm-peer-id".to_string(), 4);
        session_snap
            .direct_unread_counts
            .insert("ignored-peer-id".to_string(), 9);
        session_snap.ignored_identities = HashSet::from(["ignored-peer-id".to_string()]);
        session_snap.social_aliases.insert(
            "secret-dm-peer-id".to_string(),
            "PrivateAlias99".to_string(),
        );
        session_snap.direct_conversations = vec![DirectConversation {
            peer_identity: "secret-dm-peer-id".to_string(),
            peer_display_name: Some("Private Peer Name".to_string()),
            peer_has_avatar: Some(false),
            peer_avatar_etag: None,
            last_message_id: "dm-10".to_string(),
            last_message_seq: 10,
            last_message_preview: "TOP-SECRET-PREVIEW".to_string(),
            last_message_sender_identity: "secret-dm-peer-id".to_string(),
            last_message_at: "2026-12-27T06:00:00Z".to_string(),
            unread_count: 4,
        }];
        session_snap.active_direct_target = Some(ActiveDirectTarget {
            identity: "secret-dm-peer-id".to_string(),
            display_name: "Private Peer Name".to_string(),
        });
        session_snap.direct_messages = vec![ChannelMessage {
            id: 1,
            server_id: Some("dm-10".to_string()),
            client_msg_id: None,
            seq: Some(10),
            channel_id: String::new(),
            sender_identity: "secret-dm-peer-id".to_string(),
            sender_display_name: "Private Peer Name".to_string(),
            body: "TOP-SECRET-DM-BODY".to_string(),
            timestamp_label: "06:00".to_string(),
            is_local: false,
            is_system: false,
            is_direct: true,
            direct_peer: Some("secret-dm-peer-id".to_string()),
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: false,
            reply_to_id: None,
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        }];
        session_snap.active_typers = vec![
            TypingUpdatedPayload {
                scope: "direct".to_string(),
                identity: "secret-typer-id".to_string(),
                channel_id: None,
                peer_identity: Some("alice".to_string()),
                is_typing: true,
                expires_at: None,
                updated_at: "2026-12-27T06:00:00Z".to_string(),
                display_name: Some("Secret Typer".to_string()),
                has_avatar: None,
                avatar_etag: None,
            },
            TypingUpdatedPayload {
                scope: "channel".to_string(),
                identity: "bob".to_string(),
                channel_id: Some("general".to_string()),
                peer_identity: None,
                is_typing: true,
                expires_at: None,
                updated_at: "2026-12-27T06:00:01Z".to_string(),
                display_name: None,
                has_avatar: None,
                avatar_etag: None,
            },
        ];
        session_snap.loopback = LoopbackState {
            mode: LoopbackMode::Local,
            gain: 1.0,
            uplink_paused: true,
            audio_level: 0.25,
            active_session_id: Some("lb-secret-session-77".to_string()),
            telemetry: None,
        };
        session_snap.live_streams_by_channel.insert(
            "general".to_string(),
            vec![
                seed_live_stream("general", "stream-1", "SECRET-STREAM-TITLE-1"),
                seed_live_stream("general", "stream-2", "SECRET-STREAM-TITLE-2"),
            ],
        );
        session_snap.watched_stream_id = None;
        session_snap.subscribed_stream_ids = vec!["stream-1".to_string(), "stream-2".to_string()];
        session_snap.auto_watch_live = true;
        session_snap.has_ephemeral_whip_session = true;

        // Grid layout when subscribed streams exist without a focused watched stream.
        let grid_snap = snapshot_from_session(&session_snap, "mock");
        assert_eq!(grid_snap.stage_layout_mode, "grid");
        assert_eq!(grid_snap.live_stream_count, 2);
        assert_eq!(grid_snap.subscribed_stream_count, 2);
        assert!(!grid_snap.has_watched_stream);

        // Spotlight layout when a watched stream is active.
        session_snap.watched_stream_id = Some("stream-1".to_string());
        let snap = snapshot_from_session(&session_snap, "mock");
        assert_eq!(snap.channel_unread_count, 5);
        assert_eq!(snap.direct_unread_count, 4);
        assert_eq!(snap.total_unread_count, 9);
        assert_eq!(snap.total_unread_mention_count, 3);
        assert_eq!(snap.dm_conversation_count, 1);
        assert_eq!(snap.dm_message_count, 1);
        assert!(snap.has_active_direct_target);
        assert!(snap.dm_section_expanded);
        assert_eq!(snap.ignored_count, 1);
        assert_eq!(snap.social_alias_count, 1);
        assert_eq!(snap.active_typer_count, 2);
        assert_eq!(snap.loopback_mode, "local");
        assert!(snap.loopback_active);
        assert!(snap.loopback_uplink_paused);
        assert_eq!(snap.stage_layout_mode, "spotlight");
        assert_eq!(snap.live_stream_count, 2);
        assert_eq!(snap.subscribed_stream_count, 2);
        assert!(snap.has_watched_stream);
        assert!(snap.auto_watch_live);
        assert!(snap.has_ephemeral_whip_session);

        // Strictly zero leaks of private/secret fields in serialized snapshot and event log.
        let serialized = serde_json::to_string(&snap).expect("serialize v2 snapshot");
        let mut srv = new_linux_mcp_server(None);
        record_session_snapshot_event(
            &mut srv,
            Some("http://127.0.0.1:8080".to_string()),
            &session_snap,
        );
        let events_json = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": { "name": "client_list_events", "arguments": { "limit": 50 } }
            }),
        )
        .to_string();

        for forbidden in [
            "secret-dm-peer-id",
            "ignored-peer-id",
            "Private Peer Name",
            "PrivateAlias99",
            "TOP-SECRET-PREVIEW",
            "TOP-SECRET-DM-BODY",
            "secret-typer-id",
            "Secret Typer",
            "lb-secret-session-77",
            "SECRET-STREAM-TITLE-1",
            "SECRET-STREAM-TITLE-2",
            "stream_key",
            "whip_url",
            "ingest_url",
            "eyJ",
        ] {
            assert!(
                !serialized.contains(forbidden),
                "snapshot leaked forbidden value: {forbidden}"
            );
            assert!(
                !events_json.contains(forbidden),
                "event buffer leaked forbidden value: {forbidden}"
            );
        }
    }

    #[test]
    fn linux_mcp_bridge_exercises_canonical_v2_tools() {
        let callbacks = Arc::new(Mutex::new(V2CallbackState::default()));
        let mut srv =
            new_linux_mcp_server(Some(Box::new(V2RecordingHandler(Arc::clone(&callbacks)))));

        let tools_resp = rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "id": 1, "method": "tools/list" }),
        );
        let tool_names: BTreeSet<String> = tools_resp["result"]["tools"]
            .as_array()
            .expect("tools array")
            .iter()
            .map(|t| t["name"].as_str().expect("tool name").to_string())
            .collect();
        assert_eq!(tool_names.len(), 35);
        for required in [
            "client_send_dm",
            "client_toggle_reaction",
            "client_set_social_relation",
            "client_set_voice_ai",
            "client_set_loopback",
            "client_set_live_stage",
            "client_get_unread_summary",
        ] {
            assert!(tool_names.contains(required), "missing v2 tool: {required}");
        }

        // Seed channel and channel message for reaction coverage.
        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": {
                    "name": "client_sync_channels",
                    "arguments": {
                        "channels": [{ "id": "general", "name": "General", "room_name": "mumbo-general" }]
                    }
                }
            }),
        );
        let chat = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": {
                    "name": "client_send_chat",
                    "arguments": { "channel_id": "general", "text": "hello linux", "sender": "bob" }
                }
            }),
        );
        let chat_id = chat["result"]["structuredContent"]["id"]
            .as_u64()
            .expect("chat message id");

        // 1. client_send_dm (outgoing + incoming from peer).
        let dm_out = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": {
                    "name": "client_send_dm",
                    "arguments": { "peer_identity": "secret-peer-linux", "text": "PRIVATE-DM-BODY-42" }
                }
            }),
        );
        assert_eq!(
            dm_out["result"]["structuredContent"]["message"]["scope"],
            "direct"
        );
        let dm_id = dm_out["result"]["structuredContent"]["message"]["id"]
            .as_str()
            .expect("dm id")
            .to_string();

        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": {
                    "name": "client_send_dm",
                    "arguments": {
                        "peer_identity": "secret-peer-linux",
                        "sender": "secret-peer-linux",
                        "text": "INCOMING-DM-BODY-43"
                    }
                }
            }),
        );

        // 2. client_toggle_reaction on both channel message and DM.
        let ch_react_add = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 6, "method": "tools/call",
                "params": {
                    "name": "client_toggle_reaction",
                    "arguments": {
                        "scope": "channel",
                        "channel_id": "general",
                        "message_id": chat_id,
                        "emoji": "👍",
                        "action": "add",
                        "actor": "alice"
                    }
                }
            }),
        );
        assert_eq!(
            ch_react_add["result"]["structuredContent"]["reactions"][0]["count"],
            1
        );
        let dm_react_add = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 7, "method": "tools/call",
                "params": {
                    "name": "client_toggle_reaction",
                    "arguments": {
                        "scope": "direct",
                        "peer_identity": "secret-peer-linux",
                        "message_id": dm_id,
                        "emoji": "🔥",
                        "action": "add",
                        "actor": "alice"
                    }
                }
            }),
        );
        assert_eq!(
            dm_react_add["result"]["structuredContent"]["reactions"][0]["emoji"],
            "🔥"
        );
        let dm_react_rm = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 8, "method": "tools/call",
                "params": {
                    "name": "client_toggle_reaction",
                    "arguments": {
                        "scope": "direct",
                        "peer_identity": "secret-peer-linux",
                        "message_id": dm_id,
                        "emoji": "🔥",
                        "action": "remove",
                        "actor": "alice"
                    }
                }
            }),
        );
        assert_eq!(
            dm_react_rm["result"]["structuredContent"]["reactions"]
                .as_array()
                .expect("reactions array")
                .len(),
            0
        );

        // 3. client_set_social_relation.
        let rel = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 9, "method": "tools/call",
                "params": {
                    "name": "client_set_social_relation",
                    "arguments": {
                        "identity": "carol",
                        "is_friend": true,
                        "is_ignored": false,
                        "alias": "C",
                        "note": "linux-qa"
                    }
                }
            }),
        );
        assert_eq!(rel["result"]["structuredContent"]["is_friend"], true);
        assert_eq!(rel["result"]["structuredContent"]["alias"], "C");

        // 4. client_set_voice_ai (validation + clamping).
        let bad_vai = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 10, "method": "tools/call",
                "params": { "name": "client_set_voice_ai", "arguments": { "tier": "invalid" } }
            }),
        );
        assert_eq!(bad_vai["result"]["isError"], true);
        let vai = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 11, "method": "tools/call",
                "params": {
                    "name": "client_set_voice_ai",
                    "arguments": {
                        "tier": "enhanced",
                        "bvc_level": "medium",
                        "aec_mode": "software_aec3",
                        "rnnoise_enabled": true,
                        "priority_ducking_enabled": true,
                        "duck_factor": 2.5,
                        "tts_enabled": false
                    }
                }
            }),
        );
        assert_eq!(vai["result"]["structuredContent"]["tier"], "enhanced");
        assert_eq!(vai["result"]["structuredContent"]["duck_factor"], 1.0);
        assert_eq!(vai["result"]["structuredContent"]["runtime_active"], true);

        // 5. client_set_loopback (deafen forces output_muted; gain clamped to 2.0).
        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 12, "method": "tools/call",
                "params": { "name": "client_set_audio_state", "arguments": { "deafened": true } }
            }),
        );
        let lb = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 13, "method": "tools/call",
                "params": { "name": "client_set_loopback", "arguments": { "mode": "local", "gain": 9.0 } }
            }),
        );
        assert_eq!(lb["result"]["structuredContent"]["mode"], "local");
        assert_eq!(lb["result"]["structuredContent"]["gain"], 2.0);
        assert_eq!(lb["result"]["structuredContent"]["is_active"], true);
        assert_eq!(lb["result"]["structuredContent"]["output_muted"], true);

        // 6. client_set_live_stage (upsert rejects/omits WHIP secrets, remove clears focus).
        let stage = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 14, "method": "tools/call",
                "params": {
                    "name": "client_set_live_stage",
                    "arguments": {
                        "layout_mode": "spotlight",
                        "focused_stream_id": "s1",
                        "simulate_stream": {
                            "action": "upsert",
                            "id": "s1",
                            "participant_identity": "bob",
                            "source": "whip",
                            "title": "Linux Stage Demo",
                            "status": "live",
                            "stream_key": "whip-secret-linux-999",
                            "ingest_url": "https://ingest.example.com/whip/linux-secret"
                        }
                    }
                }
            }),
        );
        assert_eq!(
            stage["result"]["structuredContent"]["layout_mode"],
            "spotlight"
        );
        assert_eq!(stage["result"]["structuredContent"]["stream_count"], 1);
        assert!(!stage.to_string().contains("whip-secret-linux-999"));
        assert!(!stage.to_string().contains("ingest.example.com"));

        // 7. client_get_unread_summary.
        let unread = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 15, "method": "tools/call",
                "params": { "name": "client_get_unread_summary", "arguments": {} }
            }),
        );
        let unread_sc = &unread["result"]["structuredContent"];
        assert!(unread_sc["total_unread_count"].as_u64().expect("total") >= 1);
        assert!(unread_sc["channel_unreads"].is_object());
        assert_eq!(unread_sc["dm_unreads"]["secret-peer-linux"], 1);

        // client_get_state reflects platform + v2 state.
        let state = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 16, "method": "tools/call",
                "params": { "name": "client_get_state", "arguments": {} }
            }),
        );
        let st = &state["result"]["structuredContent"];
        assert_eq!(st["platform"], "linux");
        assert_eq!(st["dm_count"], 2);
        assert_eq!(st["total_unread_count"], unread_sc["total_unread_count"]);
        assert_eq!(st["loopback_mode"], "local");
        assert_eq!(st["stage_layout_mode"], "spotlight");
        assert_eq!(st["voice_ai_tier"], "enhanced");

        // Verify handler callbacks fired.
        {
            let cb = callbacks.lock().expect("lock");
            assert_eq!(cb.dm_ids.len(), 2);
            assert_eq!(cb.reactions.len(), 3);
            assert_eq!(cb.social_updates, 1);
            assert_eq!(cb.voice_ai_tiers, vec!["enhanced"]);
            assert_eq!(cb.loopback_modes, vec!["local"]);
            assert_eq!(cb.live_stage_layouts, vec!["spotlight"]);
        }

        // Verify events contain zero sensitive data.
        let events = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 17, "method": "tools/call",
                "params": { "name": "client_list_events", "arguments": { "limit": 256 } }
            }),
        )
        .to_string();
        for forbidden in [
            "secret-peer-linux",
            "PRIVATE-DM-BODY-42",
            "INCOMING-DM-BODY-43",
            "whip-secret-linux-999",
            "ingest.example.com",
        ] {
            assert!(
                !events.contains(forbidden),
                "events leaked forbidden string: {forbidden}"
            );
        }

        // Removing focused stream clears focused_stream_id.
        let stage_rm = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 18, "method": "tools/call",
                "params": {
                    "name": "client_set_live_stage",
                    "arguments": { "simulate_stream": { "action": "remove", "id": "s1" } }
                }
            }),
        );
        assert!(stage_rm["result"]["structuredContent"]["focused_stream_id"].is_null());
        assert_eq!(stage_rm["result"]["structuredContent"]["stream_count"], 0);
    }

    #[test]
    fn linux_mcp_bridge_lists_and_reads_all_12_resources() {
        let mut srv = new_linux_mcp_server(None);

        // Seed representative v2 state including attempted secret fields.
        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": {
                    "name": "client_send_dm",
                    "arguments": { "peer_identity": "bob", "text": "hello resource test" }
                }
            }),
        );
        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 2, "method": "tools/call",
                "params": {
                    "name": "client_set_social_relation",
                    "arguments": { "identity": "bob", "is_friend": true, "alias": "B" }
                }
            }),
        );
        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 3, "method": "tools/call",
                "params": {
                    "name": "client_set_voice_ai",
                    "arguments": { "tier": "standard", "rnnoise_enabled": true }
                }
            }),
        );
        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 4, "method": "tools/call",
                "params": { "name": "client_set_loopback", "arguments": { "mode": "server", "gain": 0.8 } }
            }),
        );
        let _ = rpc(
            &mut srv,
            json!({
                "jsonrpc": "2.0", "id": 5, "method": "tools/call",
                "params": {
                    "name": "client_set_live_stage",
                    "arguments": {
                        "layout_mode": "grid",
                        "simulate_stream": {
                            "action": "upsert",
                            "id": "res-s1",
                            "participant_identity": "bob",
                            "source": "whip",
                            "title": "Resource Demo",
                            "status": "live",
                            "stream_key": "whip-res-secret-key",
                            "ingest_url": "https://ingest.example.com/whip/res-secret"
                        }
                    }
                }
            }),
        );

        let expected_uris: BTreeSet<&str> = [
            "mumbo-client://state",
            "mumbo-client://channels",
            "mumbo-client://participants",
            "mumbo-client://events",
            "mumbo-client://media-qos",
            "mumbo-client://chat",
            "mumbo-client://audio",
            "mumbo-client://audio-health",
            "mumbo-client://direct-messages",
            "mumbo-client://social",
            "mumbo-client://voice-ai",
            "mumbo-client://live-stage",
        ]
        .into_iter()
        .collect();

        let list_resp = rpc(
            &mut srv,
            json!({ "jsonrpc": "2.0", "id": 6, "method": "resources/list" }),
        );
        let actual_uris: BTreeSet<String> = list_resp["result"]["resources"]
            .as_array()
            .expect("resources array")
            .iter()
            .map(|r| r["uri"].as_str().expect("uri").to_string())
            .collect();
        assert_eq!(actual_uris.len(), 12);
        for uri in &expected_uris {
            assert!(actual_uris.contains(*uri), "missing resource URI: {uri}");
        }

        for (idx, uri) in expected_uris.iter().enumerate() {
            let rr = rpc(
                &mut srv,
                json!({
                    "jsonrpc": "2.0",
                    "id": 100 + idx,
                    "method": "resources/read",
                    "params": { "uri": uri }
                }),
            );
            assert!(
                rr.get("error").is_none(),
                "resources/read failed for {uri}: {rr}"
            );
            let content = &rr["result"]["contents"][0];
            assert_eq!(content["uri"], *uri);
            assert_eq!(content["mimeType"], "application/json");
            let text = content["text"].as_str().expect("resource text");
            let parsed: Value = serde_json::from_str(text).expect("valid JSON resource payload");
            assert!(parsed.is_object(), "expected JSON object for {uri}");
            for forbidden in ["whip-res-secret-key", "ingest.example.com", "eyJhbGci"] {
                assert!(
                    !text.contains(forbidden),
                    "resource {uri} leaked forbidden string: {forbidden}"
                );
            }
        }
    }
}
