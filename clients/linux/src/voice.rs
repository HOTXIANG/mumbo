//! Voice transport abstraction decoupling GTK4 UI and session logic from the
//! live LiveKit Rust SDK (`livekit` crate).
//!
//! Mirrors `VoiceTransport` in `clients/apple` and `IVoiceTransport` in
//! `clients/windows` so session and UI tests run offline and fast.

use std::fmt;

use mumbo_core::mcp::VoiceConnectionState;
use mumbo_core::JoinTokenResponse;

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
}
