//! Feature-gated LiveKit Rust SDK adapter for `mumbo-voice`.
//!
//! This module is only compiled when `--features livekit` is enabled, keeping
//! default CI builds free of WebRTC and native audio dependencies.
//!
//! ## Event Mapping (`livekit::RoomEvent` -> `mumbo-voice`)
//!
//! - `RoomEvent::ParticipantConnected` / `RoomEvent::ParticipantDisconnected`
//!   -> add/remove entries in [`ParticipantState`] roster.
//! - `RoomEvent::ActiveSpeakersChanged`
//!   -> update `ParticipantState::is_speaking` and `ParticipantState::audio_level`.
//! - `RoomEvent::TrackMuted` / `RoomEvent::TrackUnmuted` (audio tracks only)
//!   -> update `ParticipantState::is_muted`.
//! - `RoomEvent::Reconnecting`
//!   -> transition [`VoiceConnectionState`] to `Reconnecting { attempt, delay_ms }`
//!      using [`ReconnectPolicy::delay_for_attempt`].
//! - `RoomEvent::Reconnected`
//!   -> transition [`VoiceConnectionState`] back to `Connected`.
//! - `RoomEvent::Disconnected`
//!   -> clear roster/QoS and transition to `Disconnected`.
//! - Fast channel switch (`VoiceTransport::fast_switch_channel`)
//!   -> invoke `local_participant().perform_rpc(...)` with method
//!      [`LiveKitAdapterConfig::fast_switch_rpc_method`].
//!
//! ## Microphone Lifecycle
//!
//! Microphone capture (`PlatformAudio`) is **never** initialized on cold start,
//! handle creation, or before a room connection succeeds. Audio capture is
//! started lazily only when transmitting is enabled inside a connected room.

use std::collections::HashSet;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use livekit::prelude::{
    AudioProcessingOptions, LocalAudioTrack, LocalTrack, LocalTrackPublication, Participant,
    PerformRpcData, PlatformAudio, Room, RoomEvent, RoomOptions, TrackKind, TrackPublishOptions,
    TrackSource,
};
use serde::{Deserialize, Serialize};
use tokio::runtime::{Handle, Runtime};
use tokio::sync::mpsc;
use tokio::task::JoinHandle;

use crate::{
    AudioQoSStats, ParticipantState, ReconnectPolicy, VoiceConnectionState, VoiceError,
    VoiceJoinParams, VoiceMediaOptions, VoiceTransport,
};

/// Configuration for [`LiveKitVoiceAdapter`] and `livekit::Room` connections.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LiveKitAdapterConfig {
    /// Automatically subscribe to remote audio tracks on room join.
    pub auto_subscribe: bool,
    /// Enable LiveKit dynacast for adaptive simulcast/video forwarding.
    pub dynacast: bool,
    /// LiveKit `PerformRpc` method name used for fast channel switching.
    pub fast_switch_rpc_method: String,
    /// Connection attempt timeout in milliseconds.
    pub connect_timeout_ms: u64,
}

impl Default for LiveKitAdapterConfig {
    fn default() -> Self {
        Self {
            auto_subscribe: true,
            dynacast: false,
            fast_switch_rpc_method: "mumbo.channel.switch".to_string(),
            connect_timeout_ms: 10_000,
        }
    }
}

impl LiveKitAdapterConfig {
    /// Validates adapter configuration fields before connecting to LiveKit.
    pub fn validate(&self) -> Result<(), VoiceError> {
        if self.fast_switch_rpc_method.trim().is_empty() {
            return Err(VoiceError::InvalidEndpoint(
                "fast_switch_rpc_method must be non-empty".to_string(),
            ));
        }
        if self.connect_timeout_ms == 0 {
            return Err(VoiceError::InvalidEndpoint(
                "connect_timeout_ms must be greater than zero".to_string(),
            ));
        }
        Ok(())
    }
}

/// Validates LiveKit join parameters (`ws://` or `wss://` URL, non-empty room
/// name, and non-empty access token).
pub fn validate_join_params(params: &VoiceJoinParams) -> Result<(), VoiceError> {
    let url = params.url.trim();
    if !(url.starts_with("ws://") || url.starts_with("wss://")) {
        return Err(VoiceError::InvalidEndpoint(
            "LiveKit url must start with ws:// or wss://".to_string(),
        ));
    }
    if params.room_name.trim().is_empty() {
        return Err(VoiceError::InvalidEndpoint(
            "room_name must be non-empty".to_string(),
        ));
    }
    if params.token.trim().is_empty() {
        return Err(VoiceError::InvalidEndpoint(
            "token must be non-empty".to_string(),
        ));
    }
    Ok(())
}

#[derive(Debug)]
struct SharedRoomState {
    reconnect_policy: ReconnectPolicy,
    reconnect_attempt: u32,
    state: VoiceConnectionState,
    active_join: Option<VoiceJoinParams>,
    options: VoiceMediaOptions,
    participants: Vec<ParticipantState>,
    qos: Option<AudioQoSStats>,
    transmitting: bool,
}

impl SharedRoomState {
    fn new(reconnect_policy: ReconnectPolicy) -> Self {
        Self {
            reconnect_policy,
            reconnect_attempt: 0,
            state: VoiceConnectionState::Disconnected,
            active_join: None,
            options: VoiceMediaOptions::default(),
            participants: Vec::new(),
            qos: None,
            transmitting: false,
        }
    }

    fn upsert_participant(&mut self, participant: ParticipantState) {
        if let Some(existing) = self
            .participants
            .iter_mut()
            .find(|p| p.identity == participant.identity)
        {
            *existing = participant;
        } else {
            self.participants.push(participant);
        }
    }

    fn remove_participant(&mut self, identity: &str) {
        self.participants.retain(|p| p.identity != identity);
    }

    fn sync_local_participant(&mut self) {
        let Some(join) = &self.active_join else {
            return;
        };
        if let Some(local) = self
            .participants
            .iter_mut()
            .find(|p| p.identity == join.identity)
        {
            local.is_muted = self.options.muted;
            local.is_deafened = self.options.deafened;
            if self.options.muted {
                local.is_speaking = false;
                local.audio_level = 0.0;
            }
        }
    }

    fn apply_reconnecting(&mut self, attempt: u32, jitter_sample: f64) -> Option<Duration> {
        match self
            .reconnect_policy
            .delay_for_attempt(attempt, jitter_sample)
        {
            Some(delay) => {
                self.state = VoiceConnectionState::Reconnecting {
                    attempt,
                    delay_ms: delay.as_millis() as u64,
                };
                Some(delay)
            }
            None => {
                self.state = VoiceConnectionState::Failed {
                    reason: "max reconnect attempts exceeded".to_string(),
                };
                None
            }
        }
    }

    fn clear_session(&mut self) {
        self.reconnect_attempt = 0;
        self.state = VoiceConnectionState::Disconnected;
        self.active_join = None;
        self.participants.clear();
        self.qos = None;
        self.transmitting = false;
    }
}

/// Real LiveKit Rust SDK voice transport adapter backed by `livekit::Room`.
pub struct LiveKitVoiceAdapter {
    config: LiveKitAdapterConfig,
    shared: Arc<Mutex<SharedRoomState>>,
    runtime_handle: Option<Handle>,
    owned_runtime: Option<Runtime>,
    room: Option<Arc<Room>>,
    event_task: Option<JoinHandle<()>>,
    platform_audio: Option<PlatformAudio>,
    local_audio_pub: Option<LocalTrackPublication>,
}

impl Default for LiveKitVoiceAdapter {
    fn default() -> Self {
        Self::new(LiveKitAdapterConfig::default())
    }
}

impl LiveKitVoiceAdapter {
    /// Creates a disconnected adapter using the supplied configuration.
    ///
    /// Does not start a Tokio runtime, connect to LiveKit, or open any
    /// microphone device.
    pub fn new(config: LiveKitAdapterConfig) -> Self {
        Self {
            config,
            shared: Arc::new(Mutex::new(SharedRoomState::new(ReconnectPolicy::default()))),
            runtime_handle: None,
            owned_runtime: None,
            room: None,
            event_task: None,
            platform_audio: None,
            local_audio_pub: None,
        }
    }

    /// Creates a disconnected adapter with custom config and reconnect policy.
    pub fn with_reconnect_policy(
        config: LiveKitAdapterConfig,
        reconnect_policy: ReconnectPolicy,
    ) -> Self {
        let mut adapter = Self::new(config);
        adapter.shared = Arc::new(Mutex::new(SharedRoomState::new(reconnect_policy)));
        adapter
    }

    /// Creates a disconnected adapter bound to an existing Tokio runtime handle
    /// (e.g., owned by `MumboVoiceHandle`).
    pub fn with_runtime_handle(config: LiveKitAdapterConfig, runtime_handle: Handle) -> Self {
        let mut adapter = Self::new(config);
        adapter.runtime_handle = Some(runtime_handle);
        adapter
    }

    /// Returns the adapter configuration.
    pub fn config(&self) -> &LiveKitAdapterConfig {
        &self.config
    }

    /// Returns the active join parameters when connected or reconnecting.
    pub fn active_join(&self) -> Option<VoiceJoinParams> {
        self.shared.lock().ok().and_then(|s| s.active_join.clone())
    }

    /// Returns whether the local client is currently transmitting audio.
    pub fn is_transmitting(&self) -> bool {
        self.shared.lock().map(|s| s.transmitting).unwrap_or(false)
    }

    /// Advances the adapter into `Reconnecting` using the configured backoff
    /// policy, or `Failed` once `max_attempts` is exhausted.
    pub fn on_reconnecting(&mut self, attempt: u32, jitter_sample: f64) -> Option<Duration> {
        self.shared
            .lock()
            .ok()
            .and_then(|mut s| s.apply_reconnecting(attempt, jitter_sample))
    }

    /// Transitions the adapter back to `Connected` after a reconnect succeeds.
    pub fn on_reconnected(&mut self) -> Result<(), VoiceError> {
        let mut shared = self
            .shared
            .lock()
            .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
        if !matches!(shared.state, VoiceConnectionState::Reconnecting { .. }) {
            return Err(VoiceError::NotConnected);
        }
        shared.reconnect_attempt = 0;
        shared.state = VoiceConnectionState::Connected;
        Ok(())
    }

    /// Ensures a Tokio runtime handle is available for synchronous
    /// [`VoiceTransport`] calls.
    fn ensure_runtime_handle(&mut self) -> Result<Handle, VoiceError> {
        if let Some(handle) = &self.runtime_handle {
            return Ok(handle.clone());
        }
        if let Some(rt) = &self.owned_runtime {
            return Ok(rt.handle().clone());
        }
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .worker_threads(2)
            .thread_name("mumbo-voice-lk")
            .build()
            .map_err(|e| VoiceError::Transport(format!("failed to create tokio runtime: {e}")))?;
        let handle = rt.handle().clone();
        self.owned_runtime = Some(rt);
        Ok(handle)
    }

    /// Connects to a real LiveKit room asynchronously without opening the
    /// microphone on join.
    pub async fn connect_async(
        &mut self,
        params: VoiceJoinParams,
        options: VoiceMediaOptions,
    ) -> Result<(), VoiceError> {
        {
            let shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            if matches!(
                shared.state,
                VoiceConnectionState::Connecting
                    | VoiceConnectionState::Connected
                    | VoiceConnectionState::Reconnecting { .. }
            ) {
                return Err(VoiceError::AlreadyConnected);
            }
        }
        self.config.validate()?;
        validate_join_params(&params)?;

        if let Ok(mut shared) = self.shared.lock() {
            shared.state = VoiceConnectionState::Connecting;
            shared.options = options.clone();
        }

        let mut room_options = RoomOptions::default();
        room_options.auto_subscribe = self.config.auto_subscribe;
        room_options.dynacast = self.config.dynacast;
        room_options.connect_timeout = Duration::from_millis(self.config.connect_timeout_ms);

        let (room, events) = match Room::connect(&params.url, &params.token, room_options).await {
            Ok(pair) => pair,
            Err(err) => {
                if let Ok(mut shared) = self.shared.lock() {
                    shared.state = VoiceConnectionState::Failed {
                        reason: err.to_string(),
                    };
                }
                return Err(VoiceError::Transport(err.to_string()));
            }
        };

        let room = Arc::new(room);

        // Seed participant roster from the joined room snapshot.
        {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            shared.participants.clear();
            let local_p = room.local_participant();
            let local_id = if !params.identity.is_empty() {
                params.identity.clone()
            } else {
                local_p.identity().0
            };
            let local_name = if !params.display_name.is_empty() {
                params.display_name.clone()
            } else {
                local_p.name()
            };
            shared.upsert_participant(ParticipantState {
                identity: local_id,
                display_name: local_name,
                is_muted: options.muted,
                is_speaking: false,
                is_deafened: options.deafened,
                audio_level: 0.0,
            });
            for (_, remote) in room.remote_participants() {
                shared.upsert_participant(ParticipantState {
                    identity: remote.identity().0,
                    display_name: remote.name(),
                    is_muted: false,
                    is_speaking: remote.is_speaking(),
                    is_deafened: false,
                    audio_level: remote.audio_level(),
                });
            }
            shared.options = options;
            shared.active_join = Some(params);
            shared.qos = Some(AudioQoSStats::default());
            shared.reconnect_attempt = 0;
            shared.transmitting = false;
            shared.state = VoiceConnectionState::Connected;
        }

        let shared_for_task = Arc::clone(&self.shared);
        let event_task = tokio::spawn(run_room_event_loop(events, shared_for_task));

        self.room = Some(room);
        self.event_task = Some(event_task);
        Ok(())
    }

    /// Disconnects from the active LiveKit room and releases microphone capture
    /// if it was lazily started.
    pub async fn disconnect_async(&mut self) -> Result<(), VoiceError> {
        let is_disconnected = self
            .shared
            .lock()
            .map(|s| matches!(s.state, VoiceConnectionState::Disconnected))
            .unwrap_or(true);
        if is_disconnected && self.room.is_none() {
            return Err(VoiceError::NotConnected);
        }

        // Stop recording and drop local audio resources before closing the room.
        if let Some(audio) = self.platform_audio.take() {
            let _ = audio.stop_recording();
            drop(audio);
        }

        if let Some(pub_track) = self.local_audio_pub.take() {
            if let Some(room) = &self.room {
                let _ = room
                    .local_participant()
                    .unpublish_track(&pub_track.sid())
                    .await;
            }
        }

        if let Some(task) = self.event_task.take() {
            task.abort();
        }

        if let Some(room) = self.room.take() {
            let _ = room.close().await;
        }

        if let Ok(mut shared) = self.shared.lock() {
            shared.clear_session();
        }
        Ok(())
    }

    /// Controls local microphone transmission (PTT / VAD).
    ///
    /// When `transmitting` becomes `true` while connected and neither muted
    /// nor deafened, this lazily initializes [`PlatformAudio`], publishes a
    /// microphone track, and begins recording.
    pub async fn set_transmitting_async(&mut self, transmitting: bool) -> Result<(), VoiceError> {
        let (is_connected, options) = {
            let shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            (
                matches!(shared.state, VoiceConnectionState::Connected),
                shared.options.clone(),
            )
        };
        if !is_connected {
            return Err(VoiceError::NotConnected);
        }

        let effective = transmitting && !options.muted && !options.deafened;
        if effective {
            let room = self.room.clone().ok_or(VoiceError::NotConnected)?;
            self.ensure_microphone_published(&room, &options).await?;
            if let Some(pub_track) = &self.local_audio_pub {
                pub_track.unmute();
            }
            if let Some(audio) = &self.platform_audio {
                audio
                    .start_recording()
                    .map_err(|e| VoiceError::Transport(format!("start_recording failed: {e}")))?;
            }
        } else {
            if let Some(pub_track) = &self.local_audio_pub {
                pub_track.mute();
            }
            if let Some(audio) = &self.platform_audio {
                let _ = audio.stop_recording();
            }
        }

        if let Ok(mut shared) = self.shared.lock() {
            shared.transmitting = effective;
        }
        Ok(())
    }

    /// Synchronous wrapper around [`Self::set_transmitting_async`].
    pub fn set_transmitting(&mut self, transmitting: bool) -> Result<(), VoiceError> {
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.set_transmitting_async(transmitting))
    }

    async fn ensure_microphone_published(
        &mut self,
        room: &Arc<Room>,
        options: &VoiceMediaOptions,
    ) -> Result<(), VoiceError> {
        if self.local_audio_pub.is_some() {
            return Ok(());
        }
        let audio = match self.platform_audio.clone() {
            Some(existing) => existing,
            None => {
                let created = PlatformAudio::new().map_err(|e| {
                    VoiceError::Transport(format!("PlatformAudio::new failed: {e}"))
                })?;
                let _ = created.configure_audio_processing(AudioProcessingOptions {
                    echo_cancellation: options.echo_cancellation,
                    noise_suppression: options.noise_suppression,
                    auto_gain_control: options.auto_gain_control,
                    prefer_hardware_processing: false,
                });
                self.platform_audio = Some(created.clone());
                created
            }
        };

        let track = LocalAudioTrack::create_audio_track("microphone", audio.rtc_source());
        let publish_options = TrackPublishOptions {
            source: TrackSource::Microphone,
            ..TrackPublishOptions::default()
        };
        let pub_track = room
            .local_participant()
            .publish_track(LocalTrack::Audio(track), publish_options)
            .await
            .map_err(|e| VoiceError::Transport(format!("publish_track failed: {e}")))?;
        self.local_audio_pub = Some(pub_track);
        Ok(())
    }

    /// Performs a fast channel switch using LiveKit `PerformRpc`.
    pub async fn fast_switch_channel_async(
        &mut self,
        params: VoiceJoinParams,
    ) -> Result<(), VoiceError> {
        let is_connected = self
            .shared
            .lock()
            .map(|s| matches!(s.state, VoiceConnectionState::Connected))
            .unwrap_or(false);
        if !is_connected {
            return Err(VoiceError::NotConnected);
        }
        self.config.validate()?;
        validate_join_params(&params)?;

        let room = self.room.clone().ok_or(VoiceError::NotConnected)?;
        let payload = serde_json::json!({
            "channel_id": params.channel_id,
            "room_name": params.room_name,
        })
        .to_string();
        let timeout = Duration::from_millis(self.config.connect_timeout_ms);
        room.local_participant()
            .perform_rpc(PerformRpcData {
                destination_identity: params.identity.clone(),
                method: self.config.fast_switch_rpc_method.clone(),
                payload,
                response_timeout: timeout,
                max_round_trip_latency: timeout,
            })
            .await
            .map_err(|e| VoiceError::Transport(format!("fast switch RPC failed: {e}")))?;

        if let Ok(mut shared) = self.shared.lock() {
            let local = ParticipantState {
                identity: params.identity.clone(),
                display_name: params.display_name.clone(),
                is_muted: shared.options.muted,
                is_speaking: false,
                is_deafened: shared.options.deafened,
                audio_level: 0.0,
            };
            shared.active_join = Some(params);
            shared.participants = vec![local];
        }
        Ok(())
    }
}

impl Drop for LiveKitVoiceAdapter {
    fn drop(&mut self) {
        if let Some(audio) = self.platform_audio.take() {
            let _ = audio.stop_recording();
            drop(audio);
        }
        if let Some(task) = self.event_task.take() {
            task.abort();
        }
        if let Some(room) = self.room.take() {
            if let Some(handle) = self
                .runtime_handle
                .as_ref()
                .or_else(|| self.owned_runtime.as_ref().map(Runtime::handle))
            {
                let _ = handle.spawn(async move {
                    let _ = room.close().await;
                });
            }
        }
    }
}

async fn run_room_event_loop(
    mut events: mpsc::UnboundedReceiver<RoomEvent>,
    shared: Arc<Mutex<SharedRoomState>>,
) {
    while let Some(event) = events.recv().await {
        let Ok(mut state) = shared.lock() else {
            break;
        };
        match event {
            RoomEvent::ParticipantConnected(participant) => {
                state.upsert_participant(ParticipantState {
                    identity: participant.identity().0,
                    display_name: participant.name(),
                    is_muted: false,
                    is_speaking: participant.is_speaking(),
                    is_deafened: false,
                    audio_level: participant.audio_level(),
                });
            }
            RoomEvent::ParticipantDisconnected(participant) => {
                state.remove_participant(&participant.identity().0);
            }
            RoomEvent::ActiveSpeakersChanged { speakers } => {
                let speaker_ids: HashSet<String> =
                    speakers.iter().map(|s| s.identity().0).collect();
                for p in &mut state.participants {
                    if let Some(speaker) = speakers.iter().find(|s| s.identity().0 == p.identity) {
                        p.is_speaking = true;
                        p.audio_level = speaker.audio_level();
                    } else if !speaker_ids.contains(&p.identity) {
                        p.is_speaking = false;
                        p.audio_level = 0.0;
                    }
                }
            }
            RoomEvent::TrackMuted {
                participant,
                publication,
            } if publication.kind() == TrackKind::Audio => {
                let id = participant_identity(&participant);
                if let Some(p) = state.participants.iter_mut().find(|p| p.identity == id) {
                    p.is_muted = true;
                    p.is_speaking = false;
                    p.audio_level = 0.0;
                }
            }
            RoomEvent::TrackUnmuted {
                participant,
                publication,
            } if publication.kind() == TrackKind::Audio => {
                let id = participant_identity(&participant);
                if let Some(p) = state.participants.iter_mut().find(|p| p.identity == id) {
                    p.is_muted = false;
                }
            }
            RoomEvent::Reconnecting => {
                let attempt = state.reconnect_attempt;
                state.reconnect_attempt = state.reconnect_attempt.saturating_add(1);
                let _ = state.apply_reconnecting(attempt, 0.0);
            }
            RoomEvent::Reconnected => {
                state.reconnect_attempt = 0;
                state.state = VoiceConnectionState::Connected;
            }
            RoomEvent::Disconnected { .. } => {
                state.clear_session();
                break;
            }
            _ => {}
        }
    }
}

fn participant_identity(participant: &Participant) -> String {
    participant.identity().0
}

impl VoiceTransport for LiveKitVoiceAdapter {
    fn state(&self) -> VoiceConnectionState {
        self.shared
            .lock()
            .map(|s| s.state.clone())
            .unwrap_or(VoiceConnectionState::Disconnected)
    }

    fn connect(
        &mut self,
        params: VoiceJoinParams,
        options: VoiceMediaOptions,
    ) -> Result<(), VoiceError> {
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.connect_async(params, options))
    }

    fn disconnect(&mut self) -> Result<(), VoiceError> {
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.disconnect_async())
    }

    fn set_muted(&mut self, muted: bool) -> Result<(), VoiceError> {
        {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            if !matches!(shared.state, VoiceConnectionState::Connected) {
                return Err(VoiceError::NotConnected);
            }
            shared.options.muted = muted;
            if muted {
                shared.transmitting = false;
            }
            shared.sync_local_participant();
        }
        if let Some(pub_track) = &self.local_audio_pub {
            if muted {
                pub_track.mute();
            } else {
                pub_track.unmute();
            }
        }
        if muted {
            if let Some(audio) = &self.platform_audio {
                let _ = audio.stop_recording();
            }
        }
        Ok(())
    }

    fn set_deafened(&mut self, deafened: bool) -> Result<(), VoiceError> {
        {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            if !matches!(shared.state, VoiceConnectionState::Connected) {
                return Err(VoiceError::NotConnected);
            }
            shared.options.deafened = deafened;
            if deafened {
                shared.options.muted = true;
                shared.transmitting = false;
            }
            shared.sync_local_participant();
        }
        if deafened {
            if let Some(pub_track) = &self.local_audio_pub {
                pub_track.mute();
            }
            if let Some(audio) = &self.platform_audio {
                let _ = audio.stop_recording();
            }
        }
        Ok(())
    }

    fn media_options(&self) -> VoiceMediaOptions {
        self.shared
            .lock()
            .map(|s| s.options.clone())
            .unwrap_or_default()
    }

    fn participants(&self) -> Vec<ParticipantState> {
        self.shared
            .lock()
            .map(|s| s.participants.clone())
            .unwrap_or_default()
    }

    fn qos_stats(&self) -> Option<AudioQoSStats> {
        self.shared.lock().ok().and_then(|s| s.qos.clone())
    }

    fn fast_switch_channel(&mut self, params: VoiceJoinParams) -> Result<(), VoiceError> {
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.fast_switch_channel_async(params))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_join(room: &str) -> VoiceJoinParams {
        VoiceJoinParams {
            url: "wss://livekit.example.com".to_string(),
            token: "lk-token".to_string(),
            channel_id: "general".to_string(),
            room_name: room.to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
        }
    }

    #[test]
    fn config_validation_rejects_invalid_values() {
        let bad_method = LiveKitAdapterConfig {
            fast_switch_rpc_method: "   ".to_string(),
            ..LiveKitAdapterConfig::default()
        };
        assert!(matches!(
            bad_method.validate(),
            Err(VoiceError::InvalidEndpoint(_))
        ));

        let bad_timeout = LiveKitAdapterConfig {
            connect_timeout_ms: 0,
            ..LiveKitAdapterConfig::default()
        };
        assert!(matches!(
            bad_timeout.validate(),
            Err(VoiceError::InvalidEndpoint(_))
        ));

        assert!(LiveKitAdapterConfig::default().validate().is_ok());
    }

    #[test]
    fn join_params_validation_requires_ws_scheme_room_and_token() {
        let mut params = sample_join("mumbo-general");
        assert!(validate_join_params(&params).is_ok());

        params.url = "https://livekit.example.com".to_string();
        assert!(matches!(
            validate_join_params(&params),
            Err(VoiceError::InvalidEndpoint(_))
        ));

        params.url = "ws://localhost:7880".to_string();
        params.token = " ".to_string();
        assert!(matches!(
            validate_join_params(&params),
            Err(VoiceError::InvalidEndpoint(_))
        ));

        params.token = "lk-token".to_string();
        params.room_name = String::new();
        assert!(matches!(
            validate_join_params(&params),
            Err(VoiceError::InvalidEndpoint(_))
        ));
    }

    #[test]
    fn reconnect_backoff_and_offline_guard_checks() {
        let mut adapter = LiveKitVoiceAdapter::with_reconnect_policy(
            LiveKitAdapterConfig::default(),
            ReconnectPolicy {
                initial_delay_ms: 200,
                max_delay_ms: 800,
                multiplier: 2.0,
                jitter_ratio: 0.0,
                max_attempts: Some(2),
            },
        );

        assert_eq!(adapter.state(), VoiceConnectionState::Disconnected);
        assert_eq!(adapter.disconnect(), Err(VoiceError::NotConnected));
        assert_eq!(adapter.on_reconnected(), Err(VoiceError::NotConnected));
        assert!(!adapter.is_transmitting());
        assert!(adapter.platform_audio.is_none());

        assert_eq!(
            adapter.on_reconnecting(0, 0.0),
            Some(Duration::from_millis(200))
        );
        assert_eq!(
            adapter.state(),
            VoiceConnectionState::Reconnecting {
                attempt: 0,
                delay_ms: 200
            }
        );
        adapter.on_reconnected().expect("reconnect succeeds");
        assert_eq!(adapter.state(), VoiceConnectionState::Connected);

        assert_eq!(
            adapter.on_reconnecting(1, 0.0),
            Some(Duration::from_millis(400))
        );
        assert_eq!(adapter.on_reconnecting(2, 0.0), None);
        assert!(matches!(
            adapter.state(),
            VoiceConnectionState::Failed { .. }
        ));
    }
}
