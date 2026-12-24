//! Shared desktop voice transport abstraction for Mumbo clients (Linux
//! GTK4/libadwaita and Windows WinUI 3).
//!
//! Default features stay zero-heavy-dependency so `cargo test` in CI compiles
//! quickly on both Linux and Windows without WebRTC or native audio SDKs.
//!
//! ## Reserved `livekit` Adapter Boundary
//!
//! Real media transport wiring is isolated behind the optional `livekit`
//! Cargo feature:
//! - Implement [`VoiceTransport`] in `livekit_adapter` using the LiveKit Rust
//!   SDK (`livekit::Room`) when `--features livekit` is enabled.
//! - Forward [`VoiceMediaOptions::e2ee_enabled`] and
//!   [`VoiceMediaOptions::e2ee_mode`] into client-side SFrame configuration
//!   without ever sending key material to the Mumbo control plane.
//! - Map LiveKit room events (`ParticipantConnected`, `ActiveSpeakersChanged`,
//!   `Reconnecting`, `Disconnected`) onto [`VoiceConnectionState`],
//!   [`ParticipantState`], and [`AudioQoSStats`].
//! - Route [`VoiceTransport::fast_switch_channel`] through the OSS-safe
//!   `PerformRpc` channel-switch flow.

use std::fmt;
use std::time::Duration;

use serde::{Deserialize, Serialize};

/// Connection lifecycle state exposed to desktop UI shells.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum VoiceConnectionState {
    Disconnected,
    Connecting,
    Connected,
    Reconnecting { attempt: u32, delay_ms: u64 },
    Failed { reason: String },
}

/// Errors returned by [`VoiceTransport`] operations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VoiceError {
    NotConnected,
    AlreadyConnected,
    InvalidEndpoint(String),
    Unsupported(String),
    Transport(String),
}

impl fmt::Display for VoiceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NotConnected => write!(f, "voice transport is not connected"),
            Self::AlreadyConnected => write!(f, "voice transport is already connected"),
            Self::InvalidEndpoint(msg) => write!(f, "invalid voice endpoint: {msg}"),
            Self::Unsupported(msg) => write!(f, "unsupported voice operation: {msg}"),
            Self::Transport(msg) => write!(f, "voice transport error: {msg}"),
        }
    }
}

impl std::error::Error for VoiceError {}

/// Live state for a participant inside a voice room.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ParticipantState {
    pub identity: String,
    pub display_name: String,
    pub is_muted: bool,
    pub is_speaking: bool,
    pub is_deafened: bool,
    pub audio_level: f32,
}

/// Media and policy options applied when joining or updating a voice session.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VoiceMediaOptions {
    pub muted: bool,
    pub deafened: bool,
    pub echo_cancellation: bool,
    pub noise_suppression: bool,
    pub auto_gain_control: bool,
    pub e2ee_enabled: bool,
    pub e2ee_mode: String,
    pub allow_screen_share: bool,
    pub allow_video: bool,
}

impl Default for VoiceMediaOptions {
    fn default() -> Self {
        Self {
            muted: false,
            deafened: false,
            echo_cancellation: true,
            noise_suppression: true,
            auto_gain_control: true,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            allow_screen_share: false,
            allow_video: false,
        }
    }
}

/// Connection parameters returned by the Mumbo control-plane join-token flow.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct VoiceJoinParams {
    pub url: String,
    pub token: String,
    pub channel_id: String,
    pub room_name: String,
    pub identity: String,
    pub display_name: String,
}

/// Audio quality-of-service snapshot reported by the active transport.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct AudioQoSStats {
    pub rtt_ms: u32,
    pub jitter_ms: f32,
    pub packet_loss_pct: f32,
    pub bitrate_kbps: u32,
    pub frames_lost: u64,
}

/// Capped exponential backoff policy with symmetric jitter for reconnection.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ReconnectPolicy {
    pub initial_delay_ms: u64,
    pub max_delay_ms: u64,
    pub multiplier: f64,
    /// Fraction of the base delay used for symmetric jitter, clamped to `[0.0, 1.0]`.
    pub jitter_ratio: f64,
    /// Maximum number of reconnect attempts (`None` means unlimited).
    pub max_attempts: Option<u32>,
}

impl Default for ReconnectPolicy {
    fn default() -> Self {
        Self {
            initial_delay_ms: 500,
            max_delay_ms: 30_000,
            multiplier: 2.0,
            jitter_ratio: 0.2,
            max_attempts: Some(10),
        }
    }
}

impl ReconnectPolicy {
    /// Computes the delay for the given 0-indexed `attempt` using a normalized
    /// `jitter_sample` in `[-1.0, 1.0]`.
    ///
    /// Returns `None` once `attempt` reaches `max_attempts`.
    pub fn delay_for_attempt(&self, attempt: u32, jitter_sample: f64) -> Option<Duration> {
        if let Some(max_attempts) = self.max_attempts {
            if attempt >= max_attempts {
                return None;
            }
        }

        let max_ms = self.max_delay_ms as f64;
        let multiplier = if self.multiplier.is_finite() && self.multiplier >= 1.0 {
            self.multiplier
        } else {
            1.0
        };
        let exponent = i32::try_from(attempt.min(30)).unwrap_or(30);
        let base_ms = ((self.initial_delay_ms as f64) * multiplier.powi(exponent)).min(max_ms);

        let jitter_ratio = if self.jitter_ratio.is_finite() {
            self.jitter_ratio.clamp(0.0, 1.0)
        } else {
            0.0
        };
        let sample = if jitter_sample.is_finite() {
            jitter_sample.clamp(-1.0, 1.0)
        } else {
            0.0
        };
        let jittered_ms = (base_ms * (1.0 + jitter_ratio * sample)).clamp(0.0, max_ms);

        Some(Duration::from_millis(jittered_ms.round() as u64))
    }

    /// Computes the unjittered backoff delay for `attempt`.
    pub fn next_delay(&self, attempt: u32) -> Option<Duration> {
        self.delay_for_attempt(attempt, 0.0)
    }
}

/// Shared desktop voice transport interface implemented by offline mocks and
/// the optional LiveKit SDK adapter.
pub trait VoiceTransport: Send + Sync {
    /// Returns the current connection state.
    fn state(&self) -> VoiceConnectionState;

    /// Connects to a voice room using the supplied join parameters and options.
    fn connect(
        &mut self,
        params: VoiceJoinParams,
        options: VoiceMediaOptions,
    ) -> Result<(), VoiceError>;

    /// Disconnects from the active voice room.
    fn disconnect(&mut self) -> Result<(), VoiceError>;

    /// Updates the local microphone mute state.
    fn set_muted(&mut self, muted: bool) -> Result<(), VoiceError>;

    /// Updates the local output deafen state.
    fn set_deafened(&mut self, deafened: bool) -> Result<(), VoiceError>;

    /// Returns the active media options.
    fn media_options(&self) -> VoiceMediaOptions;

    /// Returns the current participant roster known to the transport.
    fn participants(&self) -> Vec<ParticipantState>;

    /// Returns the latest audio QoS metrics when connected.
    fn qos_stats(&self) -> Option<AudioQoSStats>;

    /// Performs a fast channel switch using newly issued join parameters.
    fn fast_switch_channel(&mut self, params: VoiceJoinParams) -> Result<(), VoiceError>;
}

/// Offline in-memory [`VoiceTransport`] implementation for desktop development
/// and deterministic unit/UI testing.
#[derive(Debug, Clone)]
pub struct MockVoiceTransport {
    state: VoiceConnectionState,
    active_join: Option<VoiceJoinParams>,
    options: VoiceMediaOptions,
    participants: Vec<ParticipantState>,
    qos: Option<AudioQoSStats>,
    reconnect_policy: ReconnectPolicy,
}

impl Default for MockVoiceTransport {
    fn default() -> Self {
        Self::new()
    }
}

impl MockVoiceTransport {
    /// Creates a disconnected mock transport with default media and reconnect settings.
    pub fn new() -> Self {
        Self {
            state: VoiceConnectionState::Disconnected,
            active_join: None,
            options: VoiceMediaOptions::default(),
            participants: Vec::new(),
            qos: None,
            reconnect_policy: ReconnectPolicy::default(),
        }
    }

    /// Creates a disconnected mock transport configured with a custom [`ReconnectPolicy`].
    pub fn with_reconnect_policy(reconnect_policy: ReconnectPolicy) -> Self {
        Self {
            reconnect_policy,
            ..Self::new()
        }
    }

    /// Returns the active join parameters when connected or reconnecting.
    pub fn active_join(&self) -> Option<&VoiceJoinParams> {
        self.active_join.as_ref()
    }

    /// Replaces the simulated participant list.
    pub fn set_participants(&mut self, participants: Vec<ParticipantState>) {
        self.participants = participants;
    }

    /// Updates the simulated audio QoS snapshot.
    pub fn set_qos_stats(&mut self, stats: AudioQoSStats) {
        self.qos = Some(stats);
    }

    /// Simulates transitioning into a reconnecting state using the configured
    /// [`ReconnectPolicy`]. Returns `None` and transitions to `Failed` when
    /// `max_attempts` is exhausted.
    pub fn simulate_reconnect(&mut self, attempt: u32, jitter_sample: f64) -> Option<Duration> {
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

impl VoiceTransport for MockVoiceTransport {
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
        if params.url.trim().is_empty() || params.room_name.trim().is_empty() {
            return Err(VoiceError::InvalidEndpoint(
                "url and room_name must be non-empty".to_string(),
            ));
        }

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
        self.qos = Some(AudioQoSStats {
            rtt_ms: 18,
            jitter_ms: 2.5,
            packet_loss_pct: 0.0,
            bitrate_kbps: 48,
            frames_lost: 0,
        });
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
        if params.url.trim().is_empty() || params.room_name.trim().is_empty() {
            return Err(VoiceError::InvalidEndpoint(
                "url and room_name must be non-empty".to_string(),
            ));
        }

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

/// Optional LiveKit adapter boundary compiled only when `--features livekit` is
/// enabled. Keeps default desktop CI builds free of WebRTC/native dependencies.
#[cfg(feature = "livekit")]
pub mod livekit_adapter {
    use super::*;

    /// Placeholder configuration for future `livekit::Room` transport wiring.
    #[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
    pub struct LiveKitAdapterConfig {
        pub auto_subscribe: bool,
        pub dynacast: bool,
        pub fast_switch_rpc_method: String,
    }

    impl Default for LiveKitAdapterConfig {
        fn default() -> Self {
            Self {
                auto_subscribe: true,
                dynacast: false,
                fast_switch_rpc_method: "mumbo.channel.switch".to_string(),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_join(channel_id: &str, room_name: &str) -> VoiceJoinParams {
        VoiceJoinParams {
            url: "ws://localhost:7880".to_string(),
            token: "test-jwt".to_string(),
            channel_id: channel_id.to_string(),
            room_name: room_name.to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
        }
    }

    #[test]
    fn reconnect_policy_exponential_backoff_cap_and_jitter() {
        let policy = ReconnectPolicy {
            initial_delay_ms: 500,
            max_delay_ms: 2_000,
            multiplier: 2.0,
            jitter_ratio: 0.2,
            max_attempts: Some(4),
        };

        // Unjittered exponential sequence capped at max_delay_ms.
        assert_eq!(policy.next_delay(0), Some(Duration::from_millis(500)));
        assert_eq!(policy.next_delay(1), Some(Duration::from_millis(1_000)));
        assert_eq!(policy.next_delay(2), Some(Duration::from_millis(2_000)));
        assert_eq!(policy.next_delay(3), Some(Duration::from_millis(2_000)));
        // Max attempts exhausted.
        assert_eq!(policy.next_delay(4), None);

        // Negative and positive jitter stay within bounds and never exceed max_delay_ms.
        assert_eq!(
            policy.delay_for_attempt(1, -1.0),
            Some(Duration::from_millis(800))
        );
        assert_eq!(
            policy.delay_for_attempt(1, 1.0),
            Some(Duration::from_millis(1_200))
        );
        assert_eq!(
            policy.delay_for_attempt(3, 1.0),
            Some(Duration::from_millis(2_000))
        );
        // Out-of-range jitter samples are clamped.
        assert_eq!(
            policy.delay_for_attempt(0, -5.0),
            Some(Duration::from_millis(400))
        );
        assert_eq!(
            policy.delay_for_attempt(0, 5.0),
            Some(Duration::from_millis(600))
        );
    }

    #[test]
    fn mock_transport_lifecycle_mute_deafen_and_fast_switch() {
        let mut transport = MockVoiceTransport::with_reconnect_policy(ReconnectPolicy {
            initial_delay_ms: 100,
            max_delay_ms: 500,
            multiplier: 2.0,
            jitter_ratio: 0.0,
            max_attempts: Some(2),
        });

        assert_eq!(transport.state(), VoiceConnectionState::Disconnected);
        assert_eq!(transport.disconnect(), Err(VoiceError::NotConnected));
        assert_eq!(transport.set_muted(true), Err(VoiceError::NotConnected));
        assert!(transport.qos_stats().is_none());

        // Reject invalid endpoint.
        let mut invalid = sample_join("root", "mumbo-root");
        invalid.url = "   ".to_string();
        assert!(matches!(
            transport.connect(invalid, VoiceMediaOptions::default()),
            Err(VoiceError::InvalidEndpoint(_))
        ));

        // Connect cleanly.
        let options = VoiceMediaOptions {
            e2ee_enabled: true,
            e2ee_mode: "sframe_shared_key".to_string(),
            ..VoiceMediaOptions::default()
        };
        transport
            .connect(sample_join("root", "mumbo-root"), options.clone())
            .expect("connect succeeds");
        assert_eq!(transport.state(), VoiceConnectionState::Connected);
        assert_eq!(transport.media_options(), options);
        assert_eq!(transport.participants().len(), 1);
        assert!(transport.qos_stats().is_some());

        // Double connect is rejected.
        assert_eq!(
            transport.connect(
                sample_join("other", "mumbo-other"),
                VoiceMediaOptions::default()
            ),
            Err(VoiceError::AlreadyConnected)
        );

        // Mute and deafen update local participant.
        transport.set_muted(true).expect("mute succeeds");
        assert!(transport.participants()[0].is_muted);
        transport.set_deafened(true).expect("deafen succeeds");
        assert!(transport.participants()[0].is_deafened);
        assert!(transport.participants()[0].is_muted);

        // Fast channel switch preserves media options and updates active room.
        transport
            .fast_switch_channel(sample_join("general", "mumbo-general"))
            .expect("fast switch succeeds");
        assert_eq!(
            transport.active_join().map(|j| j.room_name.as_str()),
            Some("mumbo-general")
        );
        assert!(transport.participants()[0].is_deafened);

        // Reconnect simulation transitions through Reconnecting and then Failed.
        assert_eq!(
            transport.simulate_reconnect(0, 0.0),
            Some(Duration::from_millis(100))
        );
        assert_eq!(
            transport.state(),
            VoiceConnectionState::Reconnecting {
                attempt: 0,
                delay_ms: 100
            }
        );
        assert_eq!(
            transport.simulate_reconnect(1, 0.0),
            Some(Duration::from_millis(200))
        );
        assert_eq!(transport.simulate_reconnect(2, 0.0), None);
        assert!(matches!(
            transport.state(),
            VoiceConnectionState::Failed { .. }
        ));

        // Disconnect clears state.
        transport.disconnect().expect("disconnect succeeds");
        assert_eq!(transport.state(), VoiceConnectionState::Disconnected);
        assert!(transport.participants().is_empty());
        assert!(transport.qos_stats().is_none());
    }
}
