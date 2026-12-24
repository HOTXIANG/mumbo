//! Feature-gated LiveKit adapter boundary for `mumbo-voice`.
//!
//! This module stays free of heavy WebRTC/C++ dependencies so default CI builds
//! remain fast on Linux and Windows. To wire the real LiveKit Rust SDK, add the
//! optional dependency below to `core/crates/mumbo-voice/Cargo.toml` and switch
//! the `livekit` feature to enable it:
//!
//! ```toml
//! [features]
//! livekit = ["dep:livekit"]
//!
//! [dependencies]
//! livekit = { version = "0.7", optional = true, default-features = false, features = ["rustls-tls-webpki-roots"] }
//! ```
//!
//! ## Event Mapping (`livekit::RoomEvent` -> `mumbo-voice`)
//!
//! - `RoomEvent::ParticipantConnected` / `RoomEvent::ParticipantDisconnected`
//!   -> add/remove entries in [`ParticipantState`] roster.
//! - `RoomEvent::ActiveSpeakersChanged`
//!   -> update `ParticipantState::is_speaking` and `ParticipantState::audio_level`.
//! - `RoomEvent::TrackMuted` / `RoomEvent::TrackUnmuted`
//!   -> update `ParticipantState::is_muted`.
//! - `RoomEvent::Reconnecting`
//!   -> transition [`VoiceConnectionState`] to `Reconnecting { attempt, delay_ms }`
//!      using [`ReconnectPolicy::delay_for_attempt`].
//! - `RoomEvent::Reconnected`
//!   -> transition [`VoiceConnectionState`] back to `Connected`.
//! - `RoomEvent::Disconnected`
//!   -> clear roster/QoS and transition to `Disconnected` (or `Failed` when
//!      triggered by an unrecoverable error).
//! - Fast channel switch (`VoiceTransport::fast_switch_channel`)
//!   -> invoke `local_participant().perform_rpc(...)` with method
//!      [`LiveKitAdapterConfig::fast_switch_rpc_method`].
//! - SFrame E2EE options (`VoiceMediaOptions::e2ee_enabled`, `e2ee_mode`)
//!   -> configure client-side `livekit::options::RoomOptions.e2ee` without ever
//!      sending key material to the Mumbo control plane.

use std::time::Duration;

use serde::{Deserialize, Serialize};

use crate::{
    AudioQoSStats, ParticipantState, ReconnectPolicy, VoiceConnectionState, VoiceError,
    VoiceJoinParams, VoiceMediaOptions, VoiceTransport,
};

/// Configuration for [`LiveKitVoiceAdapter`] and future `livekit::Room` wiring.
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

/// Feature-gated LiveKit voice transport adapter state machine.
///
/// Tracks connection lifecycle, local media flags, participant roster, and
/// reconnect policy according to the `livekit::Room` contract documented at the
/// module level.
#[derive(Debug, Clone)]
pub struct LiveKitVoiceAdapter {
    config: LiveKitAdapterConfig,
    reconnect_policy: ReconnectPolicy,
    state: VoiceConnectionState,
    active_join: Option<VoiceJoinParams>,
    options: VoiceMediaOptions,
    participants: Vec<ParticipantState>,
    qos: Option<AudioQoSStats>,
}

impl Default for LiveKitVoiceAdapter {
    fn default() -> Self {
        Self::new(LiveKitAdapterConfig::default())
    }
}

impl LiveKitVoiceAdapter {
    /// Creates a disconnected adapter using the supplied configuration.
    pub fn new(config: LiveKitAdapterConfig) -> Self {
        Self {
            config,
            reconnect_policy: ReconnectPolicy::default(),
            state: VoiceConnectionState::Disconnected,
            active_join: None,
            options: VoiceMediaOptions::default(),
            participants: Vec::new(),
            qos: None,
        }
    }

    /// Creates a disconnected adapter with custom config and reconnect policy.
    pub fn with_reconnect_policy(
        config: LiveKitAdapterConfig,
        reconnect_policy: ReconnectPolicy,
    ) -> Self {
        Self {
            reconnect_policy,
            ..Self::new(config)
        }
    }

    /// Returns the adapter configuration.
    pub fn config(&self) -> &LiveKitAdapterConfig {
        &self.config
    }

    /// Returns the active join parameters when connected or reconnecting.
    pub fn active_join(&self) -> Option<&VoiceJoinParams> {
        self.active_join.as_ref()
    }

    /// Advances the adapter into `Reconnecting` using the configured backoff
    /// policy, or `Failed` once `max_attempts` is exhausted.
    pub fn on_reconnecting(&mut self, attempt: u32, jitter_sample: f64) -> Option<Duration> {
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

    /// Transitions the adapter back to `Connected` after a reconnect succeeds.
    pub fn on_reconnected(&mut self) -> Result<(), VoiceError> {
        if !matches!(self.state, VoiceConnectionState::Reconnecting { .. }) {
            return Err(VoiceError::NotConnected);
        }
        self.state = VoiceConnectionState::Connected;
        Ok(())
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
}

impl VoiceTransport for LiveKitVoiceAdapter {
    fn state(&self) -> VoiceConnectionState {
        self.state.clone()
    }

    fn connect(
        &mut self,
        params: VoiceJoinParams,
        options: VoiceMediaOptions,
    ) -> Result<(), VoiceError> {
        if matches!(
            self.state,
            VoiceConnectionState::Connecting
                | VoiceConnectionState::Connected
                | VoiceConnectionState::Reconnecting { .. }
        ) {
            return Err(VoiceError::AlreadyConnected);
        }
        self.config.validate()?;
        validate_join_params(&params)?;

        self.state = VoiceConnectionState::Connecting;
        let local = ParticipantState {
            identity: params.identity.clone(),
            display_name: params.display_name.clone(),
            is_muted: options.muted,
            is_speaking: false,
            is_deafened: options.deafened,
            audio_level: 0.0,
        };
        self.options = options;
        self.active_join = Some(params);
        self.participants = vec![local];
        self.qos = Some(AudioQoSStats::default());
        self.state = VoiceConnectionState::Connected;
        Ok(())
    }

    fn disconnect(&mut self) -> Result<(), VoiceError> {
        if matches!(self.state, VoiceConnectionState::Disconnected) {
            return Err(VoiceError::NotConnected);
        }
        self.state = VoiceConnectionState::Disconnected;
        self.active_join = None;
        self.participants.clear();
        self.qos = None;
        Ok(())
    }

    fn set_muted(&mut self, muted: bool) -> Result<(), VoiceError> {
        if !matches!(self.state, VoiceConnectionState::Connected) {
            return Err(VoiceError::NotConnected);
        }
        self.options.muted = muted;
        self.sync_local_participant();
        Ok(())
    }

    fn set_deafened(&mut self, deafened: bool) -> Result<(), VoiceError> {
        if !matches!(self.state, VoiceConnectionState::Connected) {
            return Err(VoiceError::NotConnected);
        }
        self.options.deafened = deafened;
        if deafened {
            self.options.muted = true;
        }
        self.sync_local_participant();
        Ok(())
    }

    fn media_options(&self) -> VoiceMediaOptions {
        self.options.clone()
    }

    fn participants(&self) -> Vec<ParticipantState> {
        self.participants.clone()
    }

    fn qos_stats(&self) -> Option<AudioQoSStats> {
        self.qos.clone()
    }

    fn fast_switch_channel(&mut self, params: VoiceJoinParams) -> Result<(), VoiceError> {
        if !matches!(self.state, VoiceConnectionState::Connected) {
            return Err(VoiceError::NotConnected);
        }
        self.config.validate()?;
        validate_join_params(&params)?;

        let local = ParticipantState {
            identity: params.identity.clone(),
            display_name: params.display_name.clone(),
            is_muted: self.options.muted,
            is_speaking: false,
            is_deafened: self.options.deafened,
            audio_level: 0.0,
        };
        self.active_join = Some(params);
        self.participants = vec![local];
        Ok(())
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
    fn adapter_state_machine_connect_media_reconnect_and_disconnect() {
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

        adapter
            .connect(sample_join("mumbo-general"), VoiceMediaOptions::default())
            .expect("connect succeeds");
        assert_eq!(adapter.state(), VoiceConnectionState::Connected);
        assert_eq!(
            adapter.connect(sample_join("other"), VoiceMediaOptions::default()),
            Err(VoiceError::AlreadyConnected)
        );

        adapter.set_muted(true).expect("mute succeeds");
        assert!(adapter.participants()[0].is_muted);
        adapter.set_deafened(true).expect("deafen succeeds");
        assert!(adapter.participants()[0].is_deafened);
        assert!(adapter.participants()[0].is_muted);

        adapter
            .fast_switch_channel(sample_join("mumbo-ops"))
            .expect("fast switch succeeds");
        assert_eq!(
            adapter.active_join().map(|j| j.room_name.as_str()),
            Some("mumbo-ops")
        );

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

        adapter.disconnect().expect("disconnect succeeds");
        assert_eq!(adapter.state(), VoiceConnectionState::Disconnected);
        assert!(adapter.participants().is_empty());
        assert!(adapter.qos_stats().is_none());
    }
}
