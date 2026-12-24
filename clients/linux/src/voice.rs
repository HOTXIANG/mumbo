//! Voice transport abstraction decoupling GTK4 UI and session logic from the
//! live LiveKit Rust SDK (`livekit` crate).
//!
//! Mirrors `VoiceTransport` in `clients/apple` and `IVoiceTransport` in
//! `clients/windows` so session and UI tests run offline and fast.

use std::fmt;
use std::time::Duration;

use mumbo_core::mcp::VoiceConnectionState;
use mumbo_core::JoinTokenResponse;

/// Configurable capped exponential backoff + jitter policy for weak-network
/// voice reconnection.
#[derive(Debug, Clone, PartialEq)]
pub struct ReconnectPolicy {
    pub base_delay: Duration,
    pub max_delay: Duration,
    pub multiplier: f64,
    /// Fractional symmetric jitter in `[0.0, 1.0]` (e.g. `0.2` for +/-20%).
    pub jitter_ratio: f64,
    pub max_attempts: u32,
}

impl Default for ReconnectPolicy {
    fn default() -> Self {
        Self {
            base_delay: Duration::from_millis(500),
            max_delay: Duration::from_secs(30),
            multiplier: 2.0,
            jitter_ratio: 0.2,
            max_attempts: 8,
        }
    }
}

impl ReconnectPolicy {
    /// Computes the backoff delay for a 0-based retry `attempt` using a caller-
    /// provided `jitter_unit` sample in `[-1.0, 1.0]`.
    ///
    /// Returns `None` once `attempt >= self.max_attempts`.
    pub fn delay_for_attempt(&self, attempt: u32, jitter_unit: f64) -> Option<Duration> {
        if attempt >= self.max_attempts {
            return None;
        }
        let base_secs = self.base_delay.as_secs_f64();
        let max_secs = self.max_delay.as_secs_f64();
        if base_secs <= 0.0 || max_secs <= 0.0 {
            return Some(Duration::ZERO);
        }

        let mult = if self.multiplier.is_finite() && self.multiplier >= 1.0 {
            self.multiplier
        } else {
            1.0
        };
        let exp = i32::try_from(attempt).unwrap_or(i32::MAX);
        let raw_secs = base_secs * mult.powi(exp);
        let capped_secs = if raw_secs.is_finite() {
            raw_secs.min(max_secs)
        } else {
            max_secs
        };

        let ratio = if self.jitter_ratio.is_finite() {
            self.jitter_ratio.clamp(0.0, 1.0)
        } else {
            0.0
        };
        let unit = if jitter_unit.is_finite() {
            jitter_unit.clamp(-1.0, 1.0)
        } else {
            0.0
        };
        let jittered_secs = (capped_secs * (1.0 + ratio * unit)).clamp(0.0, max_secs);
        Some(Duration::from_secs_f64(jittered_secs))
    }
}

/// High-level state of voice reconnection independent of the LiveKit SDK.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub enum ReconnectState {
    #[default]
    Idle,
    Connected {
        room_name: String,
    },
    Reconnecting {
        room_name: String,
        /// 1-based retry attempt scheduled by the state machine.
        attempt: u32,
        delay: Duration,
        reason: String,
    },
    Exhausted {
        room_name: String,
        attempts: u32,
        last_reason: String,
    },
}

/// Decoupled reconnect state machine driving retry scheduling and UI/MCP status
/// transitions for weak-network voice sessions.
#[derive(Debug, Clone, PartialEq)]
pub struct ReconnectStateMachine {
    policy: ReconnectPolicy,
    state: ReconnectState,
    attempts_used: u32,
}

impl ReconnectStateMachine {
    pub fn new(policy: ReconnectPolicy) -> Self {
        Self {
            policy,
            state: ReconnectState::Idle,
            attempts_used: 0,
        }
    }

    pub fn policy(&self) -> &ReconnectPolicy {
        &self.policy
    }

    pub fn state(&self) -> &ReconnectState {
        &self.state
    }

    /// Transitions to [`ReconnectState::Connected`] and resets retry count.
    pub fn on_connected(&mut self, room_name: impl Into<String>) {
        self.attempts_used = 0;
        self.state = ReconnectState::Connected {
            room_name: room_name.into(),
        };
    }

    /// Transitions to [`ReconnectState::Idle`] and resets retry count.
    pub fn on_disconnected(&mut self) {
        self.attempts_used = 0;
        self.state = ReconnectState::Idle;
    }

    /// Advances the state machine after a connection loss or failed retry using
    /// an injectable `jitter_source` returning values in `[-1.0, 1.0]`.
    pub fn on_connection_lost_with_rng<F>(
        &mut self,
        room_name: impl Into<String>,
        reason: impl Into<String>,
        mut jitter_source: F,
    ) -> &ReconnectState
    where
        F: FnMut() -> f64,
    {
        let room_name = room_name.into();
        let reason = reason.into();
        let jitter_unit = jitter_source();
        if let Some(delay) = self
            .policy
            .delay_for_attempt(self.attempts_used, jitter_unit)
        {
            self.attempts_used = self.attempts_used.saturating_add(1);
            self.state = ReconnectState::Reconnecting {
                room_name,
                attempt: self.attempts_used,
                delay,
                reason,
            };
        } else {
            self.state = ReconnectState::Exhausted {
                room_name,
                attempts: self.attempts_used,
                last_reason: reason,
            };
        }
        &self.state
    }

    /// Projects the reconnect state into the shared MCP [`VoiceConnectionState`].
    pub fn to_voice_connection_state(&self) -> VoiceConnectionState {
        match &self.state {
            ReconnectState::Idle => VoiceConnectionState::Disconnected,
            ReconnectState::Connected { room_name } => VoiceConnectionState::Connected {
                room_name: room_name.clone(),
            },
            ReconnectState::Reconnecting { room_name, .. } => VoiceConnectionState::Connecting {
                room_name: room_name.clone(),
            },
            ReconnectState::Exhausted { last_reason, .. } => VoiceConnectionState::Failed {
                message: last_reason.clone(),
            },
        }
    }
}

/// Participant state surfaced by a [`VoiceTransport`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParticipantState {
    pub identity: String,
    pub display_name: String,
    pub is_speaking: bool,
    pub is_muted: bool,
    pub is_deafened: bool,
    pub is_local: bool,
}

/// Voice transmission mode.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum TransmitMode {
    #[default]
    VoiceActivity,
    PushToTalk,
}

/// Errors returned by [`VoiceTransport`] operations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VoiceError {
    InvalidToken(String),
    NotConnected,
    Transport(String),
}

impl fmt::Display for VoiceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidToken(msg) => write!(f, "invalid join token: {msg}"),
            Self::NotConnected => f.write_str("voice transport is not connected"),
            Self::Transport(msg) => write!(f, "voice transport error: {msg}"),
        }
    }
}

impl std::error::Error for VoiceError {}

/// Trait decoupling session management and GTK4 views from real-time media.
pub trait VoiceTransport: Send {
    fn connection_state(&self) -> &VoiceConnectionState;
    fn active_channel_id(&self) -> Option<&str>;
    fn active_room_name(&self) -> Option<&str>;
    fn is_muted(&self) -> bool;
    fn is_deafened(&self) -> bool;
    fn is_transmitting(&self) -> bool;
    fn participants(&self) -> &[ParticipantState];

    fn connect(&mut self, token: &JoinTokenResponse) -> Result<(), VoiceError>;
    fn disconnect(&mut self) -> Result<(), VoiceError>;
    fn set_muted(&mut self, muted: bool) -> Result<(), VoiceError>;
    fn set_deafened(&mut self, deafened: bool) -> Result<(), VoiceError>;
    fn set_transmitting(&mut self, transmitting: bool) -> Result<(), VoiceError>;
}

/// Offline in-memory [`VoiceTransport`] used for unit tests and UI previews
/// until the LiveKit Rust SDK (`livekit = "0.7"`) adapter is wired.
#[derive(Debug, Default)]
pub struct MockVoiceTransport {
    connection_state: VoiceConnectionState,
    active_channel_id: Option<String>,
    active_room_name: Option<String>,
    is_muted: bool,
    is_deafened: bool,
    is_transmitting: bool,
    participants: Vec<ParticipantState>,
}

impl MockVoiceTransport {
    /// Creates a disconnected mock voice transport.
    pub fn new() -> Self {
        Self::default()
    }

    /// Injects or updates a simulated remote participant for UI/test scenarios.
    pub fn upsert_remote_participant(&mut self, participant: ParticipantState) {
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

    fn update_local_participant(&mut self) {
        for participant in &mut self.participants {
            if participant.is_local {
                participant.is_muted = self.is_muted;
                participant.is_deafened = self.is_deafened;
                participant.is_speaking = self.is_transmitting && !self.is_muted;
            }
        }
    }
}

impl VoiceTransport for MockVoiceTransport {
    fn connection_state(&self) -> &VoiceConnectionState {
        &self.connection_state
    }

    fn active_channel_id(&self) -> Option<&str> {
        self.active_channel_id.as_deref()
    }

    fn active_room_name(&self) -> Option<&str> {
        self.active_room_name.as_deref()
    }

    fn is_muted(&self) -> bool {
        self.is_muted
    }

    fn is_deafened(&self) -> bool {
        self.is_deafened
    }

    fn is_transmitting(&self) -> bool {
        self.is_transmitting
    }

    fn participants(&self) -> &[ParticipantState] {
        &self.participants
    }

    fn connect(&mut self, token: &JoinTokenResponse) -> Result<(), VoiceError> {
        if token.url.trim().is_empty()
            || token.token.trim().is_empty()
            || token.channel_id.trim().is_empty()
            || token.room_name.trim().is_empty()
            || token.identity.trim().is_empty()
        {
            return Err(VoiceError::InvalidToken(
                "url, token, channel_id, room_name, and identity must be non-empty".to_string(),
            ));
        }

        self.connection_state = VoiceConnectionState::Connected {
            room_name: token.room_name.clone(),
        };
        self.active_channel_id = Some(token.channel_id.clone());
        self.active_room_name = Some(token.room_name.clone());

        let display_name = if token.display_name.trim().is_empty() {
            token.identity.clone()
        } else {
            token.display_name.clone()
        };

        self.participants.clear();
        self.participants.push(ParticipantState {
            identity: token.identity.clone(),
            display_name,
            is_speaking: self.is_transmitting && !self.is_muted,
            is_muted: self.is_muted,
            is_deafened: self.is_deafened,
            is_local: true,
        });
        Ok(())
    }

    fn disconnect(&mut self) -> Result<(), VoiceError> {
        self.connection_state = VoiceConnectionState::Disconnected;
        self.active_channel_id = None;
        self.active_room_name = None;
        self.is_transmitting = false;
        self.participants.clear();
        Ok(())
    }

    fn set_muted(&mut self, muted: bool) -> Result<(), VoiceError> {
        self.is_muted = muted;
        if muted {
            self.is_transmitting = false;
        }
        self.update_local_participant();
        Ok(())
    }

    fn set_deafened(&mut self, deafened: bool) -> Result<(), VoiceError> {
        self.is_deafened = deafened;
        if deafened {
            self.is_muted = true;
            self.is_transmitting = false;
        }
        self.update_local_participant();
        Ok(())
    }

    fn set_transmitting(&mut self, transmitting: bool) -> Result<(), VoiceError> {
        self.is_transmitting = transmitting && !self.is_muted;
        self.update_local_participant();
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_token() -> JoinTokenResponse {
        JoinTokenResponse {
            url: "ws://127.0.0.1:7880".to_string(),
            token: "redacted-test-token".to_string(),
            channel_id: "general".to_string(),
            room_name: "mumbo-general".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            allow_screen_share: false,
            allow_video: false,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-25T00:00:00Z".to_string(),
        }
    }

    #[test]
    fn mock_transport_connects_and_disconnects() {
        let mut transport = MockVoiceTransport::new();
        assert_eq!(
            transport.connection_state(),
            &VoiceConnectionState::Disconnected
        );
        assert!(transport.participants().is_empty());

        transport.connect(&sample_token()).expect("connect");
        assert_eq!(
            transport.connection_state(),
            &VoiceConnectionState::Connected {
                room_name: "mumbo-general".to_string(),
            }
        );
        assert_eq!(transport.active_channel_id(), Some("general"));
        assert_eq!(transport.active_room_name(), Some("mumbo-general"));
        assert_eq!(transport.participants().len(), 1);
        assert!(transport.participants()[0].is_local);
        assert_eq!(transport.participants()[0].display_name, "Alice");

        transport.disconnect().expect("disconnect");
        assert_eq!(
            transport.connection_state(),
            &VoiceConnectionState::Disconnected
        );
        assert_eq!(transport.active_channel_id(), None);
        assert!(transport.participants().is_empty());
    }

    #[test]
    fn mock_transport_enforces_mute_deafen_and_ptt_invariants() {
        let mut transport = MockVoiceTransport::new();
        transport.connect(&sample_token()).expect("connect");

        transport.set_transmitting(true).expect("start ptt");
        assert!(transport.is_transmitting());
        assert!(transport.participants()[0].is_speaking);

        transport.set_muted(true).expect("mute");
        assert!(transport.is_muted());
        assert!(!transport.is_transmitting());
        assert!(!transport.participants()[0].is_speaking);

        // Cannot transmit while muted.
        transport.set_transmitting(true).expect("ptt while muted");
        assert!(!transport.is_transmitting());

        transport.set_muted(false).expect("unmute");
        assert!(!transport.is_muted());

        // Deafen implies mute and stops transmission.
        transport.set_transmitting(true).expect("start ptt");
        transport.set_deafened(true).expect("deafen");
        assert!(transport.is_deafened());
        assert!(transport.is_muted());
        assert!(!transport.is_transmitting());
        assert!(transport.participants()[0].is_deafened);
        assert!(transport.participants()[0].is_muted);
    }

    #[test]
    fn mock_transport_rejects_incomplete_token() {
        let mut transport = MockVoiceTransport::new();
        let mut token = sample_token();
        token.token = "   ".to_string();
        assert!(matches!(
            transport.connect(&token),
            Err(VoiceError::InvalidToken(_))
        ));
        assert_eq!(
            transport.connection_state(),
            &VoiceConnectionState::Disconnected
        );
    }

    #[test]
    fn reconnect_policy_applies_exponential_backoff_cap_and_jitter_bounds() {
        let policy = ReconnectPolicy {
            base_delay: Duration::from_millis(500),
            max_delay: Duration::from_secs(2),
            multiplier: 2.0,
            jitter_ratio: 0.25,
            max_attempts: 4,
        };

        // Zero jitter: 500ms, 1000ms, 2000ms (cap), 2000ms (cap), None
        assert_eq!(
            policy.delay_for_attempt(0, 0.0),
            Some(Duration::from_millis(500))
        );
        assert_eq!(
            policy.delay_for_attempt(1, 0.0),
            Some(Duration::from_millis(1000))
        );
        assert_eq!(
            policy.delay_for_attempt(2, 0.0),
            Some(Duration::from_millis(2000))
        );
        assert_eq!(
            policy.delay_for_attempt(3, 0.0),
            Some(Duration::from_millis(2000))
        );
        assert_eq!(policy.delay_for_attempt(4, 0.0), None);

        // Negative jitter reduces delay by jitter_ratio.
        assert_eq!(
            policy.delay_for_attempt(0, -1.0),
            Some(Duration::from_millis(375))
        );
        // Positive jitter increases delay but stays capped at max_delay.
        assert_eq!(
            policy.delay_for_attempt(0, 1.0),
            Some(Duration::from_millis(625))
        );
        assert_eq!(
            policy.delay_for_attempt(2, 1.0),
            Some(Duration::from_millis(2000))
        );
        // Out-of-range and NaN jitter inputs are clamped safely.
        assert_eq!(
            policy.delay_for_attempt(0, -5.0),
            Some(Duration::from_millis(375))
        );
        assert_eq!(
            policy.delay_for_attempt(0, f64::NAN),
            Some(Duration::from_millis(500))
        );
    }

    #[test]
    fn reconnect_state_machine_transitions_exhausts_and_resets() {
        let policy = ReconnectPolicy {
            base_delay: Duration::from_millis(100),
            max_delay: Duration::from_millis(250),
            multiplier: 2.0,
            jitter_ratio: 0.2,
            max_attempts: 2,
        };
        let mut sm = ReconnectStateMachine::new(policy);
        assert_eq!(sm.state(), &ReconnectState::Idle);
        assert_eq!(
            sm.to_voice_connection_state(),
            VoiceConnectionState::Disconnected
        );

        sm.on_connected("mumbo-general");
        assert_eq!(
            sm.to_voice_connection_state(),
            VoiceConnectionState::Connected {
                room_name: "mumbo-general".to_string()
            }
        );

        // First drop -> attempt 1
        let s1 = sm.on_connection_lost_with_rng("mumbo-general", "timeout", || 0.0);
        assert_eq!(
            s1,
            &ReconnectState::Reconnecting {
                room_name: "mumbo-general".to_string(),
                attempt: 1,
                delay: Duration::from_millis(100),
                reason: "timeout".to_string(),
            }
        );
        assert_eq!(
            sm.to_voice_connection_state(),
            VoiceConnectionState::Connecting {
                room_name: "mumbo-general".to_string()
            }
        );

        // Second drop -> attempt 2
        let s2 = sm.on_connection_lost_with_rng("mumbo-general", "reset", || -1.0);
        assert_eq!(
            s2,
            &ReconnectState::Reconnecting {
                room_name: "mumbo-general".to_string(),
                attempt: 2,
                delay: Duration::from_millis(160),
                reason: "reset".to_string(),
            }
        );

        // Third drop -> exhausted
        let s3 = sm.on_connection_lost_with_rng("mumbo-general", "offline", || 1.0);
        assert_eq!(
            s3,
            &ReconnectState::Exhausted {
                room_name: "mumbo-general".to_string(),
                attempts: 2,
                last_reason: "offline".to_string(),
            }
        );
        assert_eq!(
            sm.to_voice_connection_state(),
            VoiceConnectionState::Failed {
                message: "offline".to_string()
            }
        );

        // Reconnect resets attempt counter.
        sm.on_connected("mumbo-general");
        let s4 = sm.on_connection_lost_with_rng("mumbo-general", "blip", || 0.0);
        assert!(matches!(
            s4,
            ReconnectState::Reconnecting { attempt: 1, .. }
        ));

        // Explicit disconnect returns to Idle.
        sm.on_disconnected();
        assert_eq!(sm.state(), &ReconnectState::Idle);
    }
}
