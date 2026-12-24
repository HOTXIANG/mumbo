//! Stateful session coordinator for the Mumbo Linux client.
//!
//! Uses `mumbo_core::build_channel_tree` and `mumbo_core::flatten_channel_tree`
//! directly (zero FFI overhead) and delegates real-time media to a pluggable
//! [`VoiceTransport`].

use std::collections::{HashMap, HashSet};
use std::sync::Arc;
use std::time::Instant;

use mumbo_core::mcp::VoiceConnectionState;
use mumbo_core::{
    build_channel_tree, flatten_channel_tree, Channel, ChannelNode, CreateChannelRequest,
    FlatChannelEntry, JoinTokenRequest, PresenceParticipant, ServerInfo,
};

use crate::api::{
    ApiError, CreateLoopbackSessionRequest, DecodedSseEvent, HttpTransport, MumboApiClient,
};
pub use crate::api::{ChannelCapabilities, ServerCapabilities};
use crate::hotkey::{
    probe_current_ptt_backend, GlobalHotkeyBinding, PttAction, PttBackend, PttHotkeyController,
    PttReleaseReason, PttSource,
};
use crate::voice::{
    LoopbackState, ParticipantState, ServerLoopbackParams, TransmitMode, VoiceError, VoiceTransport,
};

/// User-facing badge descriptor derived from optional channel capabilities.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChannelBadge {
    pub label: String,
    pub css_class: &'static str,
}

/// Builds status badges for a channel's E2EE and media-ACL capabilities.
pub fn channel_badges(caps: &ChannelCapabilities) -> Vec<ChannelBadge> {
    let mut badges = Vec::new();
    if caps.e2ee_enabled {
        let label = match caps.e2ee_mode.as_deref().map(str::trim) {
            Some(mode) if !mode.is_empty() => format!("E2EE ({mode})"),
            _ => "E2EE".to_string(),
        };
        badges.push(ChannelBadge {
            label,
            css_class: "accent",
        });
    }
    if !caps.allow_screen_share {
        badges.push(ChannelBadge {
            label: "No Screen Share".to_string(),
            css_class: "warning",
        });
    }
    if !caps.allow_video {
        badges.push(ChannelBadge {
            label: "No Video".to_string(),
            css_class: "warning",
        });
    }
    badges
}

/// Formats channel capability badges as a compact dot-separated summary string.
pub fn format_channel_badges_summary(caps: &ChannelCapabilities) -> String {
    channel_badges(caps)
        .into_iter()
        .map(|b| b.label)
        .collect::<Vec<_>>()
        .join(" · ")
}

/// Saved Mumbo server connection profile.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServerBookmark {
    pub id: String,
    pub name: String,
    pub base_url: String,
    pub identity: String,
    pub display_name: String,
}

impl ServerBookmark {
    /// Returns the default local development server bookmark.
    pub fn default_local() -> Self {
        let user = std::env::var("USER")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "linux-user".to_string());
        Self {
            id: "local-dev".to_string(),
            name: "Local Dev Server".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: user.clone(),
            display_name: user,
        }
    }
}

/// Severity for transient user-facing notifications.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToastSeverity {
    Info,
    Success,
    Warning,
    Error,
}

/// Transient user-facing notification message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToastMessage {
    pub title: String,
    pub message: String,
    pub severity: ToastSeverity,
}

/// Combined error type surfaced by [`MumboSessionState`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionError {
    NotConnected,
    Api(ApiError),
    Voice(VoiceError),
}

impl std::fmt::Display for SessionError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotConnected => f.write_str("not connected to a Mumbo server"),
            Self::Api(err) => err.fmt(f),
            Self::Voice(err) => err.fmt(f),
        }
    }
}

impl std::error::Error for SessionError {}

impl From<ApiError> for SessionError {
    fn from(value: ApiError) -> Self {
        Self::Api(value)
    }
}

impl From<VoiceError> for SessionError {
    fn from(value: VoiceError) -> Self {
        Self::Voice(value)
    }
}

/// Snapshot of state consumed by GTK4 views and tests.
#[derive(Debug, Clone, PartialEq)]
pub struct SessionSnapshot {
    pub is_connected: bool,
    pub server_info: Option<ServerInfo>,
    pub server_capabilities: ServerCapabilities,
    pub latency_ms: Option<u64>,
    pub flat_channels: Vec<FlatChannelEntry>,
    pub channel_capabilities: HashMap<String, ChannelCapabilities>,
    pub selected_channel_id: Option<String>,
    pub active_channel_id: Option<String>,
    pub voice_state: VoiceConnectionState,
    pub is_muted: bool,
    pub is_deafened: bool,
    pub is_transmitting: bool,
    pub transmit_mode: TransmitMode,
    pub loopback: LoopbackState,
    pub loopback_disabled_reason: Option<String>,
    pub loopback_error: Option<String>,
    pub ptt_backend: PttBackend,
    pub ptt_hotkey: GlobalHotkeyBinding,
    pub presence: Vec<PresenceParticipant>,
    pub local_participants: Vec<ParticipantState>,
}

impl SessionSnapshot {
    /// Returns E2EE and media-ACL badges for `channel_id`, defaulting cleanly
    /// when a server omits optional capability fields.
    pub fn channel_badges(&self, channel_id: &str) -> Vec<ChannelBadge> {
        self.channel_capabilities
            .get(channel_id)
            .map(channel_badges)
            .unwrap_or_default()
    }
}

/// Session state manager shared by headless tests and the GTK4 UI.
pub struct MumboSessionState {
    voice: Box<dyn VoiceTransport>,
    http_transport: Option<Arc<dyn HttpTransport>>,
    api_client: Option<MumboApiClient>,
    bookmarks: Vec<ServerBookmark>,
    active_bookmark: Option<ServerBookmark>,
    server_info: Option<ServerInfo>,
    server_capabilities: ServerCapabilities,
    channels: Vec<Channel>,
    channel_capabilities: HashMap<String, ChannelCapabilities>,
    channel_tree: Vec<ChannelNode>,
    flat_channels: Vec<FlatChannelEntry>,
    presence: Vec<PresenceParticipant>,
    search_query: String,
    selected_channel_id: Option<String>,
    latency_ms: Option<u64>,
    is_connected: bool,
    transmit_mode: TransmitMode,
    ptt_controller: PttHotkeyController,
    latest_toast: Option<ToastMessage>,
    connection_epoch: u64,
    active_loopback_session_id: Option<String>,
    loopback_error: Option<String>,
    loopback_generation: u64,
}

impl MumboSessionState {
    /// Creates a session state using the default HTTP transport.
    pub fn new(voice: Box<dyn VoiceTransport>) -> Self {
        Self::with_http_transport(voice, None)
    }

    /// Creates a session state with an optional custom [`HttpTransport`] for testing.
    pub fn with_http_transport(
        voice: Box<dyn VoiceTransport>,
        http_transport: Option<Arc<dyn HttpTransport>>,
    ) -> Self {
        Self {
            voice,
            http_transport,
            api_client: None,
            bookmarks: vec![ServerBookmark::default_local()],
            active_bookmark: None,
            server_info: None,
            server_capabilities: ServerCapabilities::default(),
            channels: Vec::new(),
            channel_capabilities: HashMap::new(),
            channel_tree: Vec::new(),
            flat_channels: Vec::new(),
            presence: Vec::new(),
            search_query: String::new(),
            selected_channel_id: None,
            latency_ms: None,
            is_connected: false,
            transmit_mode: TransmitMode::VoiceActivity,
            ptt_controller: PttHotkeyController::default(),
            latest_toast: None,
            connection_epoch: 0,
            active_loopback_session_id: None,
            loopback_error: None,
            loopback_generation: 0,
        }
    }

    /// Returns a cloned API client for lock-free background HTTP requests.
    pub fn api_client(&self) -> Option<MumboApiClient> {
        self.api_client.clone()
    }

    /// Returns the monotonic connection epoch used to discard stale async results.
    pub fn connection_epoch(&self) -> u64 {
        self.connection_epoch
    }

    pub fn bookmarks(&self) -> &[ServerBookmark] {
        &self.bookmarks
    }

    pub fn active_bookmark(&self) -> Option<&ServerBookmark> {
        self.active_bookmark.as_ref()
    }

    pub fn server_info(&self) -> Option<&ServerInfo> {
        self.server_info.as_ref()
    }

    pub fn channels(&self) -> &[Channel] {
        &self.channels
    }

    /// Returns parsed E2EE/media-ACL capabilities for `channel_id`, or defaults.
    pub fn channel_capabilities(&self, channel_id: &str) -> ChannelCapabilities {
        self.channel_capabilities
            .get(channel_id)
            .cloned()
            .unwrap_or_default()
    }

    /// Returns display badges for `channel_id`.
    pub fn channel_badges(&self, channel_id: &str) -> Vec<ChannelBadge> {
        self.channel_capabilities
            .get(channel_id)
            .map(channel_badges)
            .unwrap_or_default()
    }

    /// Updates the optional per-channel E2EE/media-ACL capability map.
    pub fn set_channel_capabilities(&mut self, capabilities: HashMap<String, ChannelCapabilities>) {
        self.channel_capabilities = capabilities;
    }

    pub fn channel_tree(&self) -> &[ChannelNode] {
        &self.channel_tree
    }

    pub fn flat_channels(&self) -> &[FlatChannelEntry] {
        &self.flat_channels
    }

    pub fn presence(&self) -> &[PresenceParticipant] {
        &self.presence
    }

    pub fn search_query(&self) -> &str {
        &self.search_query
    }

    pub fn selected_channel_id(&self) -> Option<&str> {
        self.selected_channel_id.as_deref()
    }

    pub fn active_channel_id(&self) -> Option<&str> {
        self.voice.active_channel_id()
    }

    pub fn voice_state(&self) -> &VoiceConnectionState {
        self.voice.connection_state()
    }

    pub fn is_connected(&self) -> bool {
        self.is_connected
    }

    pub fn is_muted(&self) -> bool {
        self.voice.is_muted()
    }

    pub fn is_deafened(&self) -> bool {
        self.voice.is_deafened()
    }

    pub fn is_transmitting(&self) -> bool {
        self.voice.is_transmitting()
    }

    pub fn transmit_mode(&self) -> TransmitMode {
        self.transmit_mode
    }

    pub fn latency_ms(&self) -> Option<u64> {
        self.latency_ms
    }

    pub fn participants(&self) -> &[ParticipantState] {
        self.voice.participants()
    }

    pub fn take_latest_toast(&mut self) -> Option<ToastMessage> {
        self.latest_toast.take()
    }

    pub fn set_search_query(&mut self, query: impl Into<String>) {
        let next = query.into();
        if self.search_query != next {
            self.search_query = next;
            self.rebuild_filtered_tree();
        }
    }

    pub fn set_selected_channel_id(&mut self, channel_id: Option<String>) {
        self.selected_channel_id = channel_id;
    }

    pub fn set_transmit_mode(&mut self, mode: TransmitMode) {
        self.transmit_mode = mode;
        if !mode.is_push_to_talk() {
            let _ = self.force_release_ptt(PttReleaseReason::ModeChanged);
        }
    }

    pub fn ptt_backend(&self) -> PttBackend {
        self.ptt_controller.backend()
    }

    pub fn ptt_hotkey(&self) -> &GlobalHotkeyBinding {
        self.ptt_controller.binding()
    }

    pub fn set_ptt_backend(&mut self, backend: PttBackend) {
        self.ptt_controller.set_backend(backend);
    }

    /// Probes the current desktop session for Wayland XDG GlobalShortcuts portal
    /// or X11 fallback, degrading cleanly to window-focus fallback.
    pub fn probe_ptt_backend(&mut self) -> PttBackend {
        let backend = probe_current_ptt_backend();
        self.ptt_controller.set_backend(backend);
        backend
    }

    /// Handles a PTT press or release event from the active global or focus fallback source.
    pub fn handle_ptt_key_event(
        &mut self,
        source: PttSource,
        pressed: bool,
    ) -> Result<(), SessionError> {
        if pressed {
            let can_transmit = self.transmit_mode.is_push_to_talk()
                && matches!(
                    self.voice.connection_state(),
                    VoiceConnectionState::Connected { .. }
                )
                && !self.voice.is_muted()
                && !self.voice.is_deafened();
            if !can_transmit {
                return Ok(());
            }
            if self.ptt_controller.on_key_down(source, Instant::now())
                == PttAction::StartTransmitting
            {
                self.voice.set_transmitting(true)?;
            }
        } else if matches!(
            self.ptt_controller.on_key_up(source),
            PttAction::StopTransmitting(_)
        ) {
            self.voice.set_transmitting(false)?;
        }
        Ok(())
    }

    /// Releases PTT if active via window-focus fallback when the window loses focus.
    /// Global Wayland portal and X11 holds stay active across focus changes.
    pub fn handle_window_focus_lost(&mut self) -> Result<(), SessionError> {
        if matches!(
            self.ptt_controller.on_focus_lost(),
            PttAction::StopTransmitting(_)
        ) {
            self.voice.set_transmitting(false)?;
        }
        Ok(())
    }

    /// Evaluates the stuck-key failsafe timer and releases PTT if overdue.
    pub fn check_ptt_failsafe(&mut self) -> Result<bool, SessionError> {
        if matches!(
            self.ptt_controller.evaluate_failsafe(Instant::now()),
            PttAction::StopTransmitting(_)
        ) {
            self.voice.set_transmitting(false)?;
            return Ok(true);
        }
        Ok(false)
    }

    /// Forces PTT release immediately (disconnect, leave, mode change, mute, or teardown).
    pub fn force_release_ptt(&mut self, reason: PttReleaseReason) -> Result<(), SessionError> {
        let released = matches!(
            self.ptt_controller.force_release(reason),
            PttAction::StopTransmitting(_)
        );
        if released || self.voice.is_transmitting() {
            self.voice.set_transmitting(false)?;
        }
        Ok(())
    }

    pub fn add_or_update_bookmark(&mut self, bookmark: ServerBookmark) {
        if let Some(existing) = self.bookmarks.iter_mut().find(|b| b.id == bookmark.id) {
            *existing = bookmark;
        } else {
            self.bookmarks.push(bookmark);
        }
    }

    pub fn remove_bookmark(&mut self, bookmark_id: &str) -> bool {
        let before = self.bookmarks.len();
        self.bookmarks.retain(|b| b.id != bookmark_id);
        before != self.bookmarks.len()
    }

    /// Connects to a Mumbo control-plane server and loads its channel tree.
    pub fn connect(&mut self, bookmark: ServerBookmark) -> Result<(), SessionError> {
        let client = self.build_client(&bookmark.base_url)?;
        let start = Instant::now();
        let _ = client.health()?;
        let elapsed_ms = start.elapsed().as_millis() as u64;

        let (info, server_caps) = client.server_info_with_capabilities()?;
        let (channels, capabilities) = client.list_channels_with_capabilities()?;
        let presence = client.list_presence().unwrap_or_default();

        self.apply_connected(client, bookmark, info, channels, presence, elapsed_ms)?;
        self.set_server_capabilities(server_caps);
        self.set_channel_capabilities(capabilities);
        Ok(())
    }

    pub fn set_server_capabilities(&mut self, caps: ServerCapabilities) {
        self.server_capabilities = caps;
    }

    pub fn loopback_server_disabled_reason(&self) -> Option<String> {
        if !self.is_connected || self.server_info.is_none() {
            return Some("Connect to a Mumbo server to enable Server loopback.".to_string());
        }
        match self.server_capabilities.server_loopback_enabled {
            Some(true) => None,
            Some(false) => {
                Some("Server loopback is disabled by this server's configuration.".to_string())
            }
            None => Some("Server loopback is not advertised by this server.".to_string()),
        }
    }

    pub fn loopback_generation(&self) -> u64 {
        self.loopback_generation
    }

    pub fn set_loopback_local(&mut self, enabled: bool) -> Result<(), SessionError> {
        self.stop_loopback()?;
        self.loopback_error = None;
        if enabled {
            self.voice.set_loopback_local(true)?;
        }
        Ok(())
    }

    pub fn set_loopback_gain(&mut self, gain: f32) -> f32 {
        self.voice.set_loopback_gain(gain)
    }

    pub fn begin_server_loopback(
        &mut self,
    ) -> Result<(MumboApiClient, CreateLoopbackSessionRequest, u64), SessionError> {
        if let Some(reason) = self.loopback_server_disabled_reason() {
            self.loopback_error = Some(reason.clone());
            return Err(SessionError::Voice(VoiceError::Transport(reason)));
        }
        let client = self.require_client()?.clone();
        let bookmark = self
            .active_bookmark
            .clone()
            .ok_or(SessionError::NotConnected)?;
        self.stop_loopback()?;
        let gen = self.loopback_generation;
        let display_name = if bookmark.display_name.trim().is_empty() {
            bookmark.identity.clone()
        } else {
            bookmark.display_name.clone()
        };
        let req = CreateLoopbackSessionRequest {
            identity: bookmark.identity,
            display_name: Some(display_name),
            channel_id: self
                .active_channel_id()
                .map(str::to_string)
                .or_else(|| self.selected_channel_id.clone()),
        };
        Ok((client, req, gen))
    }

    pub fn finish_server_loopback(
        &mut self,
        gen: u64,
        session: crate::api::LoopbackSessionResponse,
    ) -> Result<bool, SessionError> {
        if gen != self.loopback_generation {
            return Ok(false);
        }
        let audio_profile = mumbo_voice::AudioProfile::parse(&session.audio_profile)
            .unwrap_or(mumbo_voice::AudioProfile::Voice);
        let session_id = session.session_id.clone();
        let params = ServerLoopbackParams {
            session_id: session.session_id,
            room_name: session.room_name,
            url: session.url,
            publisher_token: session.publisher_token,
            subscriber_token: session.subscriber_token,
            publisher_identity: session.publisher_identity,
            subscriber_identity: session.subscriber_identity,
            audio_profile,
        };
        if let Err(err) = self.voice.start_server_loopback(params) {
            self.loopback_error = Some(err.to_string());
            return Err(SessionError::Voice(err));
        }
        self.active_loopback_session_id = Some(session_id);
        self.loopback_error = None;
        Ok(true)
    }

    pub fn set_loopback_error(&mut self, msg: Option<String>) {
        self.loopback_error = msg;
    }

    pub fn stop_loopback(&mut self) -> Result<(), SessionError> {
        let (cleanup, stop_res) = self.stop_loopback_inner();
        if let Some((client, session_id)) = cleanup {
            let _ = client.delete_loopback_session(&session_id);
        }
        stop_res?;
        Ok(())
    }

    /// Stops local/server voice loopback under lock and returns any remote
    /// session cleanup handle so callers (e.g. window close) can send HTTP
    /// `DELETE` after dropping the session mutex.
    pub fn stop_loopback_take_cleanup(&mut self) -> Option<(MumboApiClient, String)> {
        self.stop_loopback_inner().0
    }

    fn stop_loopback_inner(
        &mut self,
    ) -> (Option<(MumboApiClient, String)>, Result<(), VoiceError>) {
        self.loopback_generation = self.loopback_generation.wrapping_add(1);
        let session_id = self.active_loopback_session_id.take();
        let client = self.api_client.clone();
        let stop_res = self.voice.stop_loopback();
        let cleanup = match (client, session_id) {
            (Some(c), Some(sid)) => Some((c, sid)),
            _ => None,
        };
        (cleanup, stop_res)
    }

    /// Commits a completed control-plane connection fetched outside the session lock.
    pub fn apply_connected(
        &mut self,
        client: MumboApiClient,
        bookmark: ServerBookmark,
        info: ServerInfo,
        channels: Vec<Channel>,
        presence: Vec<PresenceParticipant>,
        elapsed_ms: u64,
    ) -> Result<(), SessionError> {
        let root_id = info.root_channel_id.clone();
        let server_name = info.name.clone();

        self.voice.disconnect()?;
        self.connection_epoch = self.connection_epoch.wrapping_add(1);
        self.api_client = Some(client);
        self.active_bookmark = Some(bookmark);
        self.server_info = Some(info);
        self.presence = presence;
        self.latency_ms = Some(elapsed_ms);
        self.is_connected = true;
        self.apply_channels(channels);
        self.selected_channel_id = Some(root_id);
        self.push_toast(
            "Connected",
            format!("Connected to {server_name} ({elapsed_ms} ms)."),
            ToastSeverity::Success,
        );
        Ok(())
    }

    /// Commits refreshed channels fetched outside the session lock.
    pub fn apply_refreshed_channels(&mut self, channels: Vec<Channel>) {
        self.apply_channels(channels);
    }

    /// Commits refreshed presence fetched outside the session lock.
    pub fn apply_refreshed_presence(&mut self, presence: Vec<PresenceParticipant>) {
        self.presence = presence;
    }

    /// Applies an incremental event received from `GET /api/v1/events` SSE.
    ///
    /// Returns `true` when session state changed, or `false` when the caller
    /// should trigger a full REST resync (e.g. on [`DecodedSseEvent::Lag`]).
    pub fn apply_sse_event(&mut self, event: &DecodedSseEvent) -> bool {
        match event {
            DecodedSseEvent::ChannelCreated {
                channel,
                capabilities,
            }
            | DecodedSseEvent::ChannelUpdated {
                channel,
                capabilities,
            } => {
                if let Some(existing) = self.channels.iter_mut().find(|c| c.id == channel.id) {
                    *existing = channel.clone();
                } else {
                    self.channels.push(channel.clone());
                }
                self.channel_capabilities
                    .insert(channel.id.clone(), capabilities.clone());
                self.rebuild_filtered_tree();
                true
            }
            DecodedSseEvent::ChannelDeleted { channel_id } => {
                if self.voice.active_channel_id() == Some(channel_id.as_str()) {
                    let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
                    let _ = self.voice.disconnect();
                }
                if self.selected_channel_id.as_deref() == Some(channel_id.as_str()) {
                    self.selected_channel_id =
                        self.server_info.as_ref().map(|s| s.root_channel_id.clone());
                }
                self.channels.retain(|c| c.id != *channel_id);
                self.channel_capabilities.remove(channel_id);
                self.presence.retain(|p| p.channel_id != *channel_id);
                self.rebuild_filtered_tree();
                true
            }
            DecodedSseEvent::PresenceUpdated { participants, .. } => {
                // `server/internal/presence/tracker.go` emits the full global
                // presence list on every change, so replacing avoids stale ghosts.
                self.presence = participants.clone();
                true
            }
            DecodedSseEvent::Lag { .. } => false,
        }
    }

    /// Synchronizes asynchronous participant/connection changes from the active
    /// [`VoiceTransport`] (such as `LiveKitVoiceAdapter` room events).
    pub fn sync_voice_state(&mut self) {
        self.voice.sync_from_backend();
    }

    /// Commits a created channel and refreshed tree fetched outside the session lock.
    pub fn apply_created_channel(&mut self, created: Channel, channels: Vec<Channel>) {
        self.apply_channels(channels);
        self.selected_channel_id = Some(created.id);
        self.push_toast(
            "Channel created",
            format!("Created \"{}\".", created.name),
            ToastSeverity::Success,
        );
    }

    /// Commits a deleted channel and refreshed tree fetched outside the session lock.
    pub fn apply_deleted_channel(
        &mut self,
        channel_id: &str,
        channels: Vec<Channel>,
    ) -> Result<(), SessionError> {
        if self.voice.active_channel_id() == Some(channel_id) {
            let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
            self.voice.disconnect()?;
        }
        if self.selected_channel_id.as_deref() == Some(channel_id) {
            self.selected_channel_id = self.server_info.as_ref().map(|s| s.root_channel_id.clone());
        }
        self.apply_channels(channels);
        self.push_toast(
            "Channel deleted",
            format!("Deleted channel {channel_id}."),
            ToastSeverity::Info,
        );
        Ok(())
    }

    /// Commits a minted LiveKit join token fetched outside the session lock.
    pub fn apply_join_token(
        &mut self,
        channel_id: &str,
        token: &mumbo_core::JoinTokenResponse,
    ) -> Result<(), SessionError> {
        self.voice.stop_loopback()?;
        let room_name = token.room_name.clone();
        self.voice.connect(token)?;
        self.selected_channel_id = Some(channel_id.to_string());
        self.push_toast(
            "Joined channel",
            format!("Joined {room_name}."),
            ToastSeverity::Success,
        );
        Ok(())
    }

    /// Disconnects from both the voice transport and control-plane session.
    pub fn disconnect(&mut self) -> Result<(), SessionError> {
        let _ = self.stop_loopback();
        let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
        self.voice.disconnect()?;
        self.connection_epoch = self.connection_epoch.wrapping_add(1);
        self.api_client = None;
        self.active_bookmark = None;
        self.server_info = None;
        self.server_capabilities = ServerCapabilities::default();
        self.loopback_error = None;
        self.presence.clear();
        self.latency_ms = None;
        self.is_connected = false;
        self.selected_channel_id = None;
        self.channel_capabilities.clear();
        self.apply_channels(Vec::new());
        self.push_toast(
            "Disconnected",
            "Disconnected from server.",
            ToastSeverity::Info,
        );
        Ok(())
    }

    /// Refreshes the channel list from the control plane.
    pub fn refresh_channels(&mut self) -> Result<(), SessionError> {
        let client = self.require_client()?.clone();
        let (channels, capabilities) = client.list_channels_with_capabilities()?;
        self.apply_channels(channels);
        self.set_channel_capabilities(capabilities);
        Ok(())
    }

    /// Refreshes live participant presence from the control plane.
    pub fn refresh_presence(&mut self) -> Result<(), SessionError> {
        let client = self.require_client()?.clone();
        self.presence = client.list_presence()?;
        Ok(())
    }

    /// Creates a new channel and refreshes the local tree.
    pub fn create_channel(
        &mut self,
        request: CreateChannelRequest,
    ) -> Result<Channel, SessionError> {
        let client = self.require_client()?.clone();
        let created = client.create_channel(&request)?;
        self.refresh_channels()?;
        self.selected_channel_id = Some(created.id.clone());
        self.push_toast(
            "Channel created",
            format!("Created \"{}\".", created.name),
            ToastSeverity::Success,
        );
        Ok(created)
    }

    /// Deletes a channel, leaving voice if that channel is currently active.
    pub fn delete_channel(&mut self, channel_id: &str) -> Result<(), SessionError> {
        let client = self.require_client()?.clone();
        client.delete_channel(channel_id)?;
        if self.voice.active_channel_id() == Some(channel_id) {
            let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
            self.voice.disconnect()?;
        }
        if self.selected_channel_id.as_deref() == Some(channel_id) {
            self.selected_channel_id = self.server_info.as_ref().map(|s| s.root_channel_id.clone());
        }
        self.refresh_channels()?;
        self.push_toast(
            "Channel deleted",
            format!("Deleted channel {channel_id}."),
            ToastSeverity::Info,
        );
        Ok(())
    }

    /// Mints a LiveKit join token for `channel_id` and connects the voice transport.
    pub fn join_channel(&mut self, channel_id: &str) -> Result<(), SessionError> {
        let client = self.require_client()?.clone();
        let bookmark = self
            .active_bookmark
            .clone()
            .ok_or(SessionError::NotConnected)?;
        let display_name = if bookmark.display_name.trim().is_empty() {
            bookmark.identity.clone()
        } else {
            bookmark.display_name.clone()
        };
        let token = client.request_join_token(
            channel_id,
            &JoinTokenRequest {
                identity: bookmark.identity,
                display_name,
                metadata: String::new(),
                password: None,
            },
        )?;
        let room_name = token.room_name.clone();
        self.voice.connect(&token)?;
        self.selected_channel_id = Some(channel_id.to_string());
        self.push_toast(
            "Joined channel",
            format!("Joined {room_name}."),
            ToastSeverity::Success,
        );
        Ok(())
    }

    pub fn leave_channel(&mut self) -> Result<(), SessionError> {
        let _ = self.stop_loopback();
        let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
        self.voice.disconnect()?;
        Ok(())
    }

    pub fn toggle_mute(&mut self) -> Result<bool, SessionError> {
        let next = !self.voice.is_muted();
        if next {
            let _ = self.force_release_ptt(PttReleaseReason::MutedOrDeafened);
        }
        self.voice.set_muted(next)?;
        Ok(self.voice.is_muted())
    }

    pub fn toggle_deafen(&mut self) -> Result<bool, SessionError> {
        let next = !self.voice.is_deafened();
        if next {
            let _ = self.force_release_ptt(PttReleaseReason::MutedOrDeafened);
        }
        self.voice.set_deafened(next)?;
        Ok(self.voice.is_deafened())
    }

    pub fn set_push_to_talk_active(&mut self, active: bool) -> Result<(), SessionError> {
        if !active {
            let _ = self.force_release_ptt(PttReleaseReason::KeyUp);
            return Ok(());
        }
        self.voice.set_transmitting(true)?;
        Ok(())
    }

    /// Returns a cloned snapshot suitable for passing across threads to GTK4.
    pub fn snapshot(&self) -> SessionSnapshot {
        SessionSnapshot {
            is_connected: self.is_connected,
            server_info: self.server_info.clone(),
            server_capabilities: self.server_capabilities.clone(),
            latency_ms: self.latency_ms,
            flat_channels: self.flat_channels.clone(),
            channel_capabilities: self.channel_capabilities.clone(),
            selected_channel_id: self.selected_channel_id.clone(),
            active_channel_id: self.voice.active_channel_id().map(str::to_string),
            voice_state: self.voice.connection_state().clone(),
            is_muted: self.voice.is_muted(),
            is_deafened: self.voice.is_deafened(),
            is_transmitting: self.voice.is_transmitting(),
            transmit_mode: self.transmit_mode,
            loopback: self.voice.loopback_state(),
            loopback_disabled_reason: self.loopback_server_disabled_reason(),
            loopback_error: self.loopback_error.clone(),
            ptt_backend: self.ptt_controller.backend(),
            ptt_hotkey: self.ptt_controller.binding().clone(),
            presence: self.presence.clone(),
            local_participants: self.voice.participants().to_vec(),
        }
    }

    fn build_client(&self, base_url: &str) -> Result<MumboApiClient, ApiError> {
        match &self.http_transport {
            Some(transport) => MumboApiClient::with_transport(base_url, Arc::clone(transport)),
            None => MumboApiClient::new(base_url),
        }
    }

    fn require_client(&self) -> Result<&MumboApiClient, SessionError> {
        self.api_client.as_ref().ok_or(SessionError::NotConnected)
    }

    fn apply_channels(&mut self, channels: Vec<Channel>) {
        self.channels = channels;
        self.rebuild_filtered_tree();
    }

    fn rebuild_filtered_tree(&mut self) {
        if self.channels.is_empty() {
            self.channel_tree.clear();
            self.flat_channels.clear();
            return;
        }
        let filtered = filter_channels_preserving_ancestors(&self.channels, &self.search_query);
        self.channel_tree = build_channel_tree(&filtered);
        self.flat_channels = flatten_channel_tree(&self.channel_tree);
    }

    fn push_toast(
        &mut self,
        title: impl Into<String>,
        message: impl Into<String>,
        severity: ToastSeverity,
    ) {
        self.latest_toast = Some(ToastMessage {
            title: title.into(),
            message: message.into(),
            severity,
        });
    }
}

/// Filters channels by case-insensitive substring match against `name` or
/// `description` while retaining every ancestor needed to preserve hierarchy.
pub fn filter_channels_preserving_ancestors(channels: &[Channel], query: &str) -> Vec<Channel> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return channels.to_vec();
    }
    let needle = trimmed.to_lowercase();
    let by_id: HashMap<&str, &Channel> = channels.iter().map(|c| (c.id.as_str(), c)).collect();
    let mut keep: HashSet<&str> = HashSet::new();

    for channel in channels {
        if channel.name.to_lowercase().contains(&needle)
            || channel.description.to_lowercase().contains(&needle)
        {
            let mut current_id = Some(channel.id.as_str());
            while let Some(id) = current_id {
                if !keep.insert(id) {
                    break;
                }
                current_id = by_id.get(id).and_then(|c| c.parent_id.as_deref());
            }
        }
    }

    channels
        .iter()
        .filter(|c| keep.contains(c.id.as_str()))
        .cloned()
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::{HttpRequest, HttpResponse};
    use crate::voice::MockVoiceTransport;
    use std::sync::Mutex;

    struct QueueTransport {
        responses: Mutex<Vec<HttpResponse>>,
    }

    impl QueueTransport {
        fn new(responses: Vec<HttpResponse>) -> Arc<Self> {
            Arc::new(Self {
                responses: Mutex::new(responses),
            })
        }
    }

    impl HttpTransport for QueueTransport {
        fn send(&self, _request: &HttpRequest) -> Result<HttpResponse, ApiError> {
            let mut q = self.responses.lock().unwrap();
            if q.is_empty() {
                return Err(ApiError::Transport("unexpected HTTP request".to_string()));
            }
            Ok(q.remove(0))
        }
    }

    fn json_resp(status: u16, body: &str) -> HttpResponse {
        HttpResponse {
            status,
            body: body.as_bytes().to_vec(),
        }
    }

    #[test]
    fn session_connect_tree_search_voice_and_delete_lifecycle() {
        let http = QueueTransport::new(vec![
            // connect: health, server_info, list_channels, list_presence
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo Dev","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":3}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[
                    {"id":"music","parent_id":"root","name":"Music","description":"Tunes","position":2,"max_users":0,"room_name":"mumbo-music","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"root","parent_id":null,"name":"Root","description":"Default","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"lofi","parent_id":"music","name":"Lo-Fi","description":"Chill beats","position":0,"max_users":0,"room_name":"mumbo-lofi","created_at":"2026-12-24T00:00:00Z"}
                ]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
            // join_channel: token
            json_resp(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-test","channel_id":"lofi","room_name":"mumbo-lofi","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#,
            ),
            // create_channel: POST + refresh GET
            json_resp(
                201,
                r#"{"id":"gen","parent_id":"root","name":"General","description":"","position":1,"max_users":0,"room_name":"mumbo-gen","created_at":"2026-12-24T00:00:00Z"}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[
                    {"id":"root","parent_id":null,"name":"Root","description":"Default","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"gen","parent_id":"root","name":"General","description":"","position":1,"max_users":0,"room_name":"mumbo-gen","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"music","parent_id":"root","name":"Music","description":"Tunes","position":2,"max_users":0,"room_name":"mumbo-music","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"lofi","parent_id":"music","name":"Lo-Fi","description":"Chill beats","position":0,"max_users":0,"room_name":"mumbo-lofi","created_at":"2026-12-24T00:00:00Z"}
                ]}"#,
            ),
            // delete_channel("lofi"): DELETE + refresh GET
            HttpResponse {
                status: 204,
                body: Vec::new(),
            },
            json_resp(
                200,
                r#"{"channels":[
                    {"id":"root","parent_id":null,"name":"Root","description":"Default","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"gen","parent_id":"root","name":"General","description":"","position":1,"max_users":0,"room_name":"mumbo-gen","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"music","parent_id":"root","name":"Music","description":"Tunes","position":2,"max_users":0,"room_name":"mumbo-music","created_at":"2026-12-24T00:00:00Z"}
                ]}"#,
            ),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));

        let bookmark = ServerBookmark {
            id: "dev".to_string(),
            name: "Dev".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
        };
        session.connect(bookmark).expect("connect");
        assert!(session.is_connected());
        assert_eq!(session.selected_channel_id(), Some("root"));

        // Verify deterministic tree order from mumbo-core.
        let flat: Vec<(&str, usize)> = session
            .flat_channels()
            .iter()
            .map(|e| (e.channel.id.as_str(), e.depth))
            .collect();
        assert_eq!(flat, vec![("root", 0), ("music", 1), ("lofi", 2)]);

        // Search preserves ancestors.
        session.set_search_query("chill");
        let filtered: Vec<&str> = session
            .flat_channels()
            .iter()
            .map(|e| e.channel.id.as_str())
            .collect();
        assert_eq!(filtered, vec!["root", "music", "lofi"]);
        session.set_search_query("");

        // Join voice and toggle mute/deafen.
        session.join_channel("lofi").expect("join");
        assert_eq!(session.active_channel_id(), Some("lofi"));
        assert!(session.toggle_deafen().expect("deafen"));
        assert!(session.is_deafened());
        assert!(session.is_muted());

        // Create channel.
        let created = session
            .create_channel(CreateChannelRequest {
                parent_id: "root".to_string(),
                name: "General".to_string(),
                description: String::new(),
                position: 1,
                max_users: 0,
                temporary: false,
                password: None,
                allow_screen_share: false,
                allow_video: false,
                e2ee_enabled: false,
                e2ee_mode: "none".to_string(),
            })
            .expect("create");
        assert_eq!(created.id, "gen");
        assert_eq!(session.selected_channel_id(), Some("gen"));

        // Deleting active voice channel disconnects voice automatically.
        session.delete_channel("lofi").expect("delete active");
        assert_eq!(session.active_channel_id(), None);
        assert_eq!(session.voice_state(), &VoiceConnectionState::Disconnected);
        assert_eq!(session.channels().len(), 3);

        session.disconnect().expect("disconnect");
        assert!(!session.is_connected());
        assert!(session.channels().is_empty());
    }

    #[test]
    fn bookmark_crud_and_disconnected_guards() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        assert_eq!(session.bookmarks().len(), 1);
        assert!(matches!(
            session.refresh_channels(),
            Err(SessionError::NotConnected)
        ));

        session.add_or_update_bookmark(ServerBookmark {
            id: "prod".to_string(),
            name: "Prod".to_string(),
            base_url: "http://127.0.0.1:8081".to_string(),
            identity: "bob".to_string(),
            display_name: "Bob".to_string(),
        });
        assert_eq!(session.bookmarks().len(), 2);
        assert!(session.remove_bookmark("prod"));
        assert!(!session.remove_bookmark("missing"));
        assert_eq!(session.bookmarks().len(), 1);
    }

    #[test]
    fn reconnect_to_new_server_resets_selected_channel_and_bumps_epoch() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Server A","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root-a","channel_count":1}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[{"id":"root-a","parent_id":null,"name":"Root A","description":"","position":0,"max_users":0,"room_name":"mumbo-root-a","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Server B","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root-b","channel_count":1}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[{"id":"root-b","parent_id":null,"name":"Root B","description":"","position":0,"max_users":0,"room_name":"mumbo-root-b","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        let epoch0 = session.connection_epoch();
        session
            .connect(ServerBookmark::default_local())
            .expect("connect A");
        assert_eq!(session.selected_channel_id(), Some("root-a"));
        let epoch1 = session.connection_epoch();
        assert!(epoch1 > epoch0);

        session.set_selected_channel_id(Some("stale-channel".to_string()));
        session
            .connect(ServerBookmark {
                id: "b".to_string(),
                name: "B".to_string(),
                base_url: "http://127.0.0.1:8081".to_string(),
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
            })
            .expect("connect B");
        assert_eq!(session.selected_channel_id(), Some("root-b"));
        assert!(session.connection_epoch() > epoch1);
    }

    #[test]
    fn channel_capabilities_parse_with_defaults_and_surface_badges() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo E2EE","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":3}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[
                    {"id":"root","parent_id":null,"name":"Root","description":"Legacy","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"secret","parent_id":"root","name":"Secret","description":"","position":1,"max_users":0,"room_name":"mumbo-secret","created_at":"2026-12-24T00:00:00Z","e2ee_enabled":true,"e2ee_mode":"aes-gcm","allow_screen_share":false,"allow_video":false},
                    {"id":"audio-only","parent_id":"root","name":"Audio","description":"","position":2,"max_users":0,"room_name":"mumbo-audio","created_at":"2026-12-24T00:00:00Z","e2ee_enabled":true,"allow_screen_share":true,"allow_video":false}
                ]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        session
            .connect(ServerBookmark::default_local())
            .expect("connect");

        // Legacy channel without capability fields defaults safely.
        assert_eq!(
            session.channel_capabilities("root"),
            ChannelCapabilities {
                e2ee_enabled: false,
                e2ee_mode: None,
                allow_screen_share: true,
                allow_video: true,
            }
        );
        assert!(session.channel_badges("root").is_empty());

        // Channel with E2EE mode and restricted screen-share/video.
        let secret_caps = session.channel_capabilities("secret");
        assert!(secret_caps.e2ee_enabled);
        assert_eq!(secret_caps.e2ee_mode.as_deref(), Some("aes-gcm"));
        assert!(!secret_caps.allow_screen_share);
        assert!(!secret_caps.allow_video);
        assert_eq!(
            format_channel_badges_summary(&secret_caps),
            "E2EE (aes-gcm) · No Screen Share · No Video"
        );

        // Channel with E2EE enabled (no mode) and video disabled.
        let snap = session.snapshot();
        let audio_labels: Vec<&str> = snap
            .channel_badges("audio-only")
            .into_iter()
            .map(|b| match b.label.as_str() {
                "E2EE" => "E2EE",
                "No Video" => "No Video",
                _ => "other",
            })
            .collect();
        assert_eq!(audio_labels, vec!["E2EE", "No Video"]);

        // Disconnect clears cached capabilities.
        session.disconnect().expect("disconnect");
        assert!(session.channel_badges("secret").is_empty());
    }

    #[test]
    fn apply_sse_event_incrementally_updates_channels_presence_and_handles_lag() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo SSE","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
            json_resp(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-secret","channel_id":"lounge","room_name":"mumbo-lounge","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#,
            ),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        session
            .connect(ServerBookmark::default_local())
            .expect("connect");

        let lounge = Channel {
            id: "lounge".to_string(),
            parent_id: Some("root".to_string()),
            name: "Lounge".to_string(),
            description: "Hangout".to_string(),
            position: 1,
            max_users: 0,
            allow_screen_share: false,
            allow_video: true,
            room_name: "mumbo-lounge".to_string(),
            e2ee_enabled: true,
            e2ee_mode: "aes-gcm".to_string(),
            has_password: false,
            temporary: false,
            created_at: "2026-12-24T00:00:00Z".to_string(),
            my_permissions: None,
        };
        let caps = ChannelCapabilities {
            e2ee_enabled: true,
            e2ee_mode: Some("aes-gcm".to_string()),
            allow_screen_share: false,
            allow_video: true,
        };
        assert!(session.apply_sse_event(&DecodedSseEvent::ChannelCreated {
            channel: lounge.clone(),
            capabilities: caps.clone(),
        }));
        assert_eq!(session.flat_channels().len(), 2);
        assert!(session.channel_capabilities("lounge").e2ee_enabled);

        // Update existing channel name.
        let mut updated = lounge.clone();
        updated.name = "Chill Lounge".to_string();
        assert!(session.apply_sse_event(&DecodedSseEvent::ChannelUpdated {
            channel: updated,
            capabilities: caps,
        }));
        assert_eq!(session.flat_channels()[1].channel.name, "Chill Lounge");

        // Presence update replaces snapshot.
        assert!(session.apply_sse_event(&DecodedSseEvent::PresenceUpdated {
            channel_id: Some("lounge".to_string()),
            room_name: Some("mumbo-lounge".to_string()),
            identity: Some("bob".to_string()),
            action: Some("join".to_string()),
            participants: vec![PresenceParticipant {
                identity: "bob".to_string(),
                display_name: "Bob".to_string(),
                channel_id: "lounge".to_string(),
                room_name: "mumbo-lounge".to_string(),
                is_muted: true,
                server_muted: false,
                server_deafened: false,
                joined_at: "2026-12-24T00:01:00Z".to_string(),
            }],
        }));
        assert_eq!(session.presence().len(), 1);
        assert_eq!(session.presence()[0].identity, "bob");

        // Lag signals caller to trigger full REST resync.
        assert!(!session.apply_sse_event(&DecodedSseEvent::Lag {
            reason: "replay_gap".to_string(),
            after_id: Some(1),
            dropped: None,
        }));

        // Deleting active channel disconnects voice, resets selection, and prunes presence.
        session.join_channel("lounge").expect("join lounge");
        assert_eq!(session.active_channel_id(), Some("lounge"));
        assert!(session.apply_sse_event(&DecodedSseEvent::ChannelDeleted {
            channel_id: "lounge".to_string(),
        }));
        assert_eq!(session.active_channel_id(), None);
        assert_eq!(session.selected_channel_id(), Some("root"));
        assert!(session.presence().is_empty());
        assert_eq!(session.flat_channels().len(), 1);
        session.sync_voice_state();
    }

    #[test]
    fn loopback_offline_local_server_lifecycle_and_redaction() {
        let deleted = Arc::new(Mutex::new(Vec::<String>::new()));
        let deleted_clone = Arc::clone(&deleted);
        struct RecordingTransport {
            deleted: Arc<Mutex<Vec<String>>>,
        }
        impl HttpTransport for RecordingTransport {
            fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
                if request.method == "DELETE" && request.url.contains("/api/v1/loopback/session/") {
                    if let Some((_, sid)) = request.url.rsplit_once('/') {
                        self.deleted.lock().unwrap().push(sid.to_string());
                    }
                    return Ok(HttpResponse {
                        status: 204,
                        body: Vec::new(),
                    });
                }
                if request.url.ends_with("/healthz") {
                    return Ok(json_resp(200, r#"{"status":"ok"}"#));
                }
                if request.url.ends_with("/api/v1/server") {
                    return Ok(json_resp(
                        200,
                        r#"{"name":"Dev","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1,"server_loopback_enabled":true}"#,
                    ));
                }
                if request.url.ends_with("/api/v1/channels") {
                    return Ok(json_resp(
                        200,
                        r#"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"}]}"#,
                    ));
                }
                if request.url.ends_with("/api/v1/presence") {
                    return Ok(json_resp(200, r#"{"participants":[]}"#));
                }
                if request.method == "POST" && request.url.ends_with("/api/v1/loopback/session") {
                    return Ok(json_resp(
                        201,
                        r#"{"session_id":"lnx-lb-1","room_name":"mumbo-loopback-secret","url":"ws://127.0.0.1:7880","audio_profile":"music_hifi","publisher_identity":"pub-a","subscriber_identity":"sub-a","publisher_token":"PUB_SECRET","subscriber_token":"SUB_SECRET","token_ttl_seconds":300,"expires_at":"2026-12-25T00:00:00Z"}"#,
                    ));
                }
                Err(ApiError::Transport(format!("unexpected {}", request.url)))
            }
        }

        let http = Arc::new(RecordingTransport {
            deleted: deleted_clone,
        });
        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));

        // Offline: Server loopback disabled; Local works.
        assert!(session.loopback_server_disabled_reason().is_some());
        session.set_loopback_local(true).expect("local loopback");
        assert_eq!(
            session.snapshot().loopback.mode,
            crate::voice::LoopbackMode::Local
        );
        assert!(session.snapshot().loopback.uplink_paused);
        assert!((session.set_loopback_gain(1.5) - 1.0).abs() < 1e-6);
        assert!((session.set_loopback_gain(f32::NAN) - 0.8).abs() < 1e-6);

        // Connect and enter Server loopback.
        session
            .connect(ServerBookmark::default_local())
            .expect("connect");
        assert!(session.loopback_server_disabled_reason().is_none());
        let (client, req, gen) = session.begin_server_loopback().expect("begin");
        let resp = client.create_loopback_session(&req).expect("create");
        let dbg = format!("{resp:?}");
        assert!(!dbg.contains("PUB_SECRET"));
        assert!(!dbg.contains("SUB_SECRET"));
        assert!(!dbg.contains("mumbo-loopback-secret"));

        assert!(session.finish_server_loopback(gen, resp).expect("finish"));
        assert_eq!(
            session.snapshot().loopback.mode,
            crate::voice::LoopbackMode::Server
        );

        // Stop cleans up server session via DELETE.
        session.stop_loopback().expect("stop");
        assert_eq!(
            session.snapshot().loopback.mode,
            crate::voice::LoopbackMode::Off
        );
        assert_eq!(*deleted.lock().unwrap(), vec!["lnx-lb-1".to_string()]);
    }

    #[test]
    fn ptt_session_handles_focus_loss_disconnect_mute_and_mode_change() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo PTT","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
            json_resp(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-ptt","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#,
            ),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        session
            .connect(ServerBookmark::default_local())
            .expect("connect");
        session.join_channel("root").expect("join");
        session.set_transmit_mode(TransmitMode::PushToTalk);

        // Window-focus fallback releases PTT when window loses focus.
        session.set_ptt_backend(PttBackend::WindowFocusFallback);
        session
            .handle_ptt_key_event(PttSource::WindowFocus, true)
            .expect("press");
        assert!(session.is_transmitting());
        session.handle_window_focus_lost().expect("focus lost");
        assert!(!session.is_transmitting());

        // Global Wayland portal hold stays active across focus loss.
        session.set_ptt_backend(PttBackend::WaylandPortal);
        session
            .handle_ptt_key_event(PttSource::GlobalPortal, true)
            .expect("portal press");
        assert!(session.is_transmitting());
        session.handle_window_focus_lost().expect("focus lost");
        assert!(session.is_transmitting());

        // Switching back to VAD forces PTT release.
        session.set_transmit_mode(TransmitMode::VoiceActivity);
        assert!(!session.is_transmitting());

        // Muting forces PTT release.
        session.set_transmit_mode(TransmitMode::PushToTalk);
        session
            .handle_ptt_key_event(PttSource::GlobalPortal, true)
            .expect("portal press 2");
        assert!(session.is_transmitting());
        assert!(session.toggle_mute().expect("mute"));
        assert!(!session.is_transmitting());
        assert!(!session.toggle_mute().expect("unmute"));

        // Disconnect forces PTT release.
        session
            .handle_ptt_key_event(PttSource::GlobalPortal, true)
            .expect("portal press 3");
        assert!(session.is_transmitting());
        session.disconnect().expect("disconnect");
        assert!(!session.is_transmitting());
    }
}
