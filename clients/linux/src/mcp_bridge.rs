//! Reusable Linux desktop MCP debug bridge adapter backed by `mumbo_core::mcp`.
//!
//! Compiles and runs offline tests without requiring a live GTK4 display.
//! Never serializes JWTs, join tokens, API secrets, or raw credentials.

use mumbo_core::mcp::{
    ClientActionHandler, ClientMcpServer, SimulatedRpcEvent, VoiceConnectionState,
};
use serde::Serialize;

use crate::state::SessionSnapshot;
use crate::voice::{voice_backend_name, TransmitMode};

/// Sanitized snapshot of the Linux client session and active voice backend
/// (`"mock"` or `"mumbo-voice-livekit"`). Deliberately omits all tokens,
/// secrets, and credentials.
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
}

/// Projects a [`SessionSnapshot`] into a sanitized [`LinuxMcpStateSnapshot`]
/// reflecting the active voice backend (`LiveKitVoiceAdapter` when compiled
/// with `--features livekit-voice`).
pub fn snapshot_from_session(
    snapshot: &SessionSnapshot,
    voice_backend: impl Into<String>,
) -> LinuxMcpStateSnapshot {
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
    use crate::voice::ParticipantState;
    use std::collections::HashMap;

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
        let session_snap = SessionSnapshot {
            is_connected: true,
            server_info: Some(mumbo_core::ServerInfo {
                name: "Mumbo Dev".to_string(),
                version: "0.1.0".to_string(),
                protocol_version: "1".to_string(),
                livekit_url: "ws://127.0.0.1:7880".to_string(),
                root_channel_id: "root".to_string(),
                channel_count: 1,
                mcp_endpoint: Some("/mcp".to_string()),
            }),
            server_capabilities: crate::api::ServerCapabilities::default(),
            latency_ms: Some(12),
            bookmarks: Vec::new(),
            recent_bookmarks: Vec::new(),
            last_ping_ms: HashMap::new(),
            flat_channels: Vec::new(),
            channel_capabilities: HashMap::new(),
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
            loopback: crate::voice::LoopbackState::default(),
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
            selected_mixer_track: 0,
            audio_settings: crate::state::AudioSettings::default(),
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
            ignored_identities: std::collections::HashSet::new(),
            channel_read_cursors: HashMap::new(),
            direct_peer_receipts: HashMap::new(),
            social_aliases: HashMap::new(),
            active_typers: Vec::new(),
            session_scope_generation: 0,
            event_sequence_applied: 0,
            server_key: String::new(),
            local_identity: Some("alice".to_string()),
        };

        let mcp_snap = snapshot_from_session(&session_snap, "mumbo-voice-livekit");
        assert_eq!(mcp_snap.platform, "linux");
        assert_eq!(mcp_snap.voice_backend, "mumbo-voice-livekit");
        assert_eq!(mcp_snap.transmit_mode, "ptt");
        assert!(mcp_snap.is_transmitting);
        assert_eq!(mcp_snap.active_channel_id.as_deref(), Some("general"));
        assert_eq!(mcp_snap.local_participants.len(), 1);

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
}
