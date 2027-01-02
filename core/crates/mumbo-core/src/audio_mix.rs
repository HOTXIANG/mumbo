//! Protocol models and validation helpers for server-side mixed downlink audio
//! and per-speaker split-out (ADR-0009, `protocol/openapi.yaml`).
//!
//! All fields on additive response structs default cleanly so older servers
//! and existing JSON fixtures keep deserializing unchanged.

use std::collections::BTreeMap;
use std::fmt;

use serde::{Deserialize, Serialize};

/// Reserved hidden LiveKit service participant identity for the server-side
/// audio mixer worker (ADR-0009 §1).
pub const DEFAULT_MIXER_IDENTITY: &str = "mumbo-mixer";

/// Prefix for per-listener mixed downlink tracks (`mumbo-mix:<identity>`).
pub const MIX_TRACK_NAME_PREFIX: &str = "mumbo-mix:";

/// Default mixed downlink sample rate in Hz (48 kHz stereo Opus).
pub const DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ: u32 = 48_000;

/// Default mixed downlink channel count (stereo).
pub const DEFAULT_AUDIO_MIX_CHANNELS: u8 = 2;

/// Minimum valid per-speaker linear gain (`0.0` = silence).
pub const MIN_SPEAKER_VOLUME: f32 = 0.0;

/// Maximum valid per-speaker linear gain (`3.0` = +9.5 dB boost).
pub const MAX_SPEAKER_VOLUME: f32 = 3.0;

/// Default per-speaker linear gain (`1.0` = unity).
pub const DEFAULT_SPEAKER_VOLUME: f32 = 1.0;

/// Maximum number of per-speaker preference entries allowed per listener
/// (ADR-0009 §5 / OpenAPI `AudioMixSpeakerMap.maxProperties`).
pub const MAX_SPEAKER_PREFERENCES: usize = 128;

/// Maximum UTF-8 byte length of a speaker identity key (ADR-0009 §5).
pub const MAX_SPEAKER_IDENTITY_BYTES: usize = 128;

fn default_mixer_identity() -> String {
    DEFAULT_MIXER_IDENTITY.to_string()
}

fn default_audio_mix_sample_rate_hz() -> u32 {
    DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ
}

fn default_audio_mix_channels() -> u8 {
    DEFAULT_AUDIO_MIX_CHANNELS
}

fn default_speaker_volume() -> f32 {
    DEFAULT_SPEAKER_VOLUME
}

/// Returns `true` when `identity` matches `mixer_identity` (or
/// [`DEFAULT_MIXER_IDENTITY`] if `mixer_identity` is blank) using the ADR-0009
/// whitespace-trimmed, ASCII case-insensitive comparison.
pub fn is_mixer_identity(identity: &str, mixer_identity: &str) -> bool {
    let target = mixer_identity.trim();
    let expected = if target.is_empty() {
        DEFAULT_MIXER_IDENTITY
    } else {
        target
    };
    identity.trim().eq_ignore_ascii_case(expected)
}

/// Builds the canonical per-listener mix track name `mumbo-mix:<identity>`.
pub fn mix_track_name_for(identity: &str) -> String {
    format!("{MIX_TRACK_NAME_PREFIX}{identity}")
}

/// Downlink audio delivery mode aligned with OpenAPI `AudioMixMode`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DownlinkAudioMode {
    Mixed,
    #[default]
    Direct,
}

impl DownlinkAudioMode {
    /// Returns the wire identifier (`"mixed"` or `"direct"`).
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Mixed => "mixed",
            Self::Direct => "direct",
        }
    }
}

/// Why the server chose the effective downlink audio mode (ADR-0009 §3,
/// OpenAPI `AudioMixReason`).
///
/// Unknown future server strings deserialize into [`Self::Unknown`] so newer
/// servers never break older clients.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AudioMixReason {
    #[default]
    Default,
    E2ee,
    MixerUnavailable,
    ClientOverride,
    #[serde(other)]
    Unknown,
}

impl AudioMixReason {
    /// Returns the wire identifier for this reason.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Default => "default",
            Self::E2ee => "e2ee",
            Self::MixerUnavailable => "mixer_unavailable",
            Self::ClientOverride => "client_override",
            Self::Unknown => "unknown",
        }
    }
}

/// Mixer synchronization state of a listener's preferences (OpenAPI
/// `AudioMixSyncState`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AudioMixSyncState {
    Applied,
    Pending,
    #[default]
    Unavailable,
    #[serde(other)]
    Unknown,
}

/// Non-sensitive server feature capabilities advertised on `GET /api/v1/server`
/// (OpenAPI `ServerCapabilities`). Unknown capability keys are tolerated.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerCapabilities {
    #[serde(default)]
    pub server_audio_mix: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub default_downlink_audio_mode: Option<DownlinkAudioMode>,
}

/// Effective server-side mixed downlink audio descriptor delivered alongside a
/// channel join or refresh token (OpenAPI `AudioMixDescriptor`).
///
/// Contains no secrets or join tokens.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TokenAudioMixConfig {
    #[serde(default)]
    pub mode: DownlinkAudioMode,
    #[serde(default)]
    pub reason: AudioMixReason,
    #[serde(default = "default_mixer_identity")]
    pub mixer_identity: String,
    #[serde(default)]
    pub mix_track_name: String,
    #[serde(default = "default_audio_mix_sample_rate_hz")]
    pub sample_rate_hz: u32,
    #[serde(default = "default_audio_mix_channels")]
    pub channels: u8,
}

impl Default for TokenAudioMixConfig {
    fn default() -> Self {
        Self {
            mode: DownlinkAudioMode::Direct,
            reason: AudioMixReason::MixerUnavailable,
            mixer_identity: default_mixer_identity(),
            mix_track_name: String::new(),
            sample_rate_hz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
            channels: DEFAULT_AUDIO_MIX_CHANNELS,
        }
    }
}

/// Validation failure returned by [`SpeakerMixPreference::validate`],
/// [`AudioMixPreferences::validate`], and [`validate_speaker_preferences`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AudioMixValidationError {
    /// Speaker linear gain was `NaN`, infinite, `< 0.0`, or `> 3.0`.
    InvalidVolume { speaker: Option<String> },
    /// Speaker preference map exceeded [`MAX_SPEAKER_PREFERENCES`] (128).
    TooManySpeakers { count: usize, max: usize },
    /// Speaker identity key violated ADR-0009 §5 rules (empty, > 128 bytes,
    /// leading/trailing whitespace, control characters, or reserved `mumbo-mixer`).
    InvalidSpeakerIdentity { reason: &'static str },
}

impl fmt::Display for AudioMixValidationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidVolume {
                speaker: Some(speaker),
            } => write!(
                f,
                "speaker '{speaker}' volume must be finite and within {MIN_SPEAKER_VOLUME}..={MAX_SPEAKER_VOLUME}"
            ),
            Self::InvalidVolume { speaker: None } => write!(
                f,
                "speaker volume must be finite and within {MIN_SPEAKER_VOLUME}..={MAX_SPEAKER_VOLUME}"
            ),
            Self::TooManySpeakers { count, max } => {
                write!(f, "speakers map has {count} entries; maximum is {max}")
            }
            Self::InvalidSpeakerIdentity { reason } => {
                write!(f, "invalid speaker identity: {reason}")
            }
        }
    }
}

impl std::error::Error for AudioMixValidationError {}

/// Clamps a raw linear speaker volume into `[MIN_SPEAKER_VOLUME, MAX_SPEAKER_VOLUME]`
/// (`0.0..=3.0`).
///
/// - `NaN` falls back to [`DEFAULT_SPEAKER_VOLUME`] (`1.0`).
/// - `+inf` clamps to [`MAX_SPEAKER_VOLUME`] (`3.0`); `-inf` clamps to
///   [`MIN_SPEAKER_VOLUME`] (`0.0`).
#[inline]
pub fn clamp_speaker_volume(raw: f32) -> f32 {
    if raw.is_nan() {
        return DEFAULT_SPEAKER_VOLUME;
    }
    if !raw.is_finite() {
        return if raw.is_sign_positive() {
            MAX_SPEAKER_VOLUME
        } else {
            MIN_SPEAKER_VOLUME
        };
    }
    raw.clamp(MIN_SPEAKER_VOLUME, MAX_SPEAKER_VOLUME)
}

/// Validates a speaker map key against ADR-0009 §5 / OpenAPI
/// `AudioMixSpeakerMap.propertyNames`.
pub fn validate_speaker_identity(identity: &str) -> Result<(), AudioMixValidationError> {
    if identity.is_empty() || identity.len() > MAX_SPEAKER_IDENTITY_BYTES {
        return Err(AudioMixValidationError::InvalidSpeakerIdentity {
            reason: "must be 1..=128 UTF-8 bytes",
        });
    }
    if identity.trim() != identity {
        return Err(AudioMixValidationError::InvalidSpeakerIdentity {
            reason: "must not have leading or trailing whitespace",
        });
    }
    if identity.chars().any(char::is_control) {
        return Err(AudioMixValidationError::InvalidSpeakerIdentity {
            reason: "must not contain control characters",
        });
    }
    if is_mixer_identity(identity, DEFAULT_MIXER_IDENTITY) {
        return Err(AudioMixValidationError::InvalidSpeakerIdentity {
            reason: "reserved mixer identity is forbidden",
        });
    }
    Ok(())
}

/// Per-speaker preference applied inside the server mix or locally when split
/// out (OpenAPI `AudioMixSpeakerPreference`).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct SpeakerMixPreference {
    #[serde(default = "default_speaker_volume")]
    pub volume: f32,
    #[serde(default)]
    pub muted: bool,
    #[serde(default)]
    pub split: bool,
}

impl Default for SpeakerMixPreference {
    fn default() -> Self {
        Self {
            volume: DEFAULT_SPEAKER_VOLUME,
            muted: false,
            split: false,
        }
    }
}

impl SpeakerMixPreference {
    /// Returns a copy whose `volume` is clamped into `[0.0, 3.0]` (mapping
    /// `NaN` to [`DEFAULT_SPEAKER_VOLUME`], `+inf` to `3.0`, and `-inf` to `0.0`).
    pub fn clamped(self) -> Self {
        Self {
            volume: clamp_speaker_volume(self.volume),
            muted: self.muted,
            split: self.split,
        }
    }

    /// Returns the effective linear playback gain (`0.0` when muted, otherwise
    /// the clamped volume in `0.0..=3.0`).
    pub fn effective_gain(self) -> f32 {
        if self.muted {
            0.0
        } else {
            clamp_speaker_volume(self.volume)
        }
    }

    /// Validates that `volume` is finite and within `[0.0, 3.0]`.
    pub fn validate(&self) -> Result<(), AudioMixValidationError> {
        if !self.volume.is_finite()
            || self.volume < MIN_SPEAKER_VOLUME
            || self.volume > MAX_SPEAKER_VOLUME
        {
            return Err(AudioMixValidationError::InvalidVolume { speaker: None });
        }
        Ok(())
    }
}

/// Validates a complete per-speaker preference map against ADR-0009 §5 limits.
pub fn validate_speaker_preferences(
    speakers: &BTreeMap<String, SpeakerMixPreference>,
) -> Result<(), AudioMixValidationError> {
    if speakers.len() > MAX_SPEAKER_PREFERENCES {
        return Err(AudioMixValidationError::TooManySpeakers {
            count: speakers.len(),
            max: MAX_SPEAKER_PREFERENCES,
        });
    }
    for (speaker, pref) in speakers {
        validate_speaker_identity(speaker)?;
        if pref.validate().is_err() {
            return Err(AudioMixValidationError::InvalidVolume {
                speaker: Some(speaker.clone()),
            });
        }
    }
    Ok(())
}

/// Per-listener audio mix preferences snapshot aligned with OpenAPI
/// `AudioMixPreferences` (`GET` / `PUT` / `DELETE
/// /api/v1/channels/{id}/audio-mix/preferences`).
///
/// Extra control-plane metadata fields default cleanly so minimal local
/// `{ mode, revision, speakers }` payloads also deserialize without error.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct AudioMixPreferences {
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub channel_id: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub room_name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub listener_identity: String,
    #[serde(default)]
    pub mode: DownlinkAudioMode,
    #[serde(default)]
    pub reason: AudioMixReason,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preferred_mode: Option<DownlinkAudioMode>,
    #[serde(default = "default_mixer_identity")]
    pub mixer_identity: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub mix_track_name: String,
    #[serde(default = "default_audio_mix_sample_rate_hz")]
    pub sample_rate_hz: u32,
    #[serde(default = "default_audio_mix_channels")]
    pub channels: u8,
    #[serde(default)]
    pub revision: u64,
    #[serde(default)]
    pub applied_revision: u64,
    #[serde(default)]
    pub sync_state: AudioMixSyncState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at: Option<String>,
    #[serde(default)]
    pub speakers: BTreeMap<String, SpeakerMixPreference>,
}

impl Default for AudioMixPreferences {
    fn default() -> Self {
        Self {
            channel_id: String::new(),
            room_name: String::new(),
            listener_identity: String::new(),
            mode: DownlinkAudioMode::Direct,
            reason: AudioMixReason::Default,
            preferred_mode: None,
            mixer_identity: default_mixer_identity(),
            mix_track_name: String::new(),
            sample_rate_hz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
            channels: DEFAULT_AUDIO_MIX_CHANNELS,
            revision: 0,
            applied_revision: 0,
            sync_state: AudioMixSyncState::Unavailable,
            updated_at: None,
            speakers: BTreeMap::new(),
        }
    }
}

impl AudioMixPreferences {
    /// Validates `speakers` against ADR-0009 §5 map size, identity, and
    /// finite `[0.0, 3.0]` volume bounds.
    pub fn validate(&self) -> Result<(), AudioMixValidationError> {
        validate_speaker_preferences(&self.speakers)
    }
}

/// Request payload for `PUT /api/v1/channels/{id}/audio-mix/preferences`
/// aligned with OpenAPI `AudioMixPreferencesUpdate`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct AudioMixPreferencesUpdate {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub identity: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<DownlinkAudioMode>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub speakers: Option<BTreeMap<String, SpeakerMixPreference>>,
}

impl AudioMixPreferencesUpdate {
    /// Validates the update payload's `speakers` map when present.
    pub fn validate(&self) -> Result<(), AudioMixValidationError> {
        if let Some(speakers) = &self.speakers {
            validate_speaker_preferences(speakers)?;
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{JoinTokenRequest, JoinTokenResponse, ServerInfo};

    #[test]
    fn downlink_audio_mode_round_trips_lowercase() {
        assert_eq!(
            serde_json::to_string(&DownlinkAudioMode::Mixed).unwrap(),
            "\"mixed\""
        );
        assert_eq!(
            serde_json::to_string(&DownlinkAudioMode::Direct).unwrap(),
            "\"direct\""
        );
        assert_eq!(
            serde_json::from_str::<DownlinkAudioMode>("\"mixed\"").unwrap(),
            DownlinkAudioMode::Mixed
        );
        assert_eq!(
            serde_json::from_str::<DownlinkAudioMode>("\"direct\"").unwrap(),
            DownlinkAudioMode::Direct
        );
        assert!(serde_json::from_str::<DownlinkAudioMode>("\"Mixed\"").is_err());
    }

    #[test]
    fn audio_mix_reason_round_trips_and_maps_unknown() {
        let cases = [
            ("\"default\"", AudioMixReason::Default),
            ("\"e2ee\"", AudioMixReason::E2ee),
            ("\"mixer_unavailable\"", AudioMixReason::MixerUnavailable),
            ("\"client_override\"", AudioMixReason::ClientOverride),
        ];
        for (wire, expected) in cases {
            let parsed: AudioMixReason = serde_json::from_str(wire).expect("parse known reason");
            assert_eq!(parsed, expected);
            assert_eq!(serde_json::to_string(&parsed).unwrap(), wire);
        }

        let future: AudioMixReason =
            serde_json::from_str("\"future_policy_v2\"").expect("unknown reason tolerated");
        assert_eq!(future, AudioMixReason::Unknown);
    }

    #[test]
    fn server_capabilities_tolerates_unknown_keys_and_optional_on_server_info() {
        let legacy = r#"{
            "name": "Mumbo",
            "version": "0.1.0",
            "protocol_version": "1",
            "livekit_url": "ws://localhost:7880",
            "root_channel_id": "root",
            "channel_count": 2
        }"#;
        let info: ServerInfo = serde_json::from_str(legacy).expect("legacy ServerInfo parses");
        assert_eq!(info.capabilities, None);

        let with_caps = r#"{
            "name": "Mumbo",
            "version": "0.2.0",
            "protocol_version": "1",
            "livekit_url": "ws://localhost:7880",
            "root_channel_id": "root",
            "channel_count": 2,
            "capabilities": {
                "server_audio_mix": true,
                "default_downlink_audio_mode": "mixed",
                "future_experimental_cap": { "enabled": true }
            }
        }"#;
        let info: ServerInfo = serde_json::from_str(with_caps).expect("ServerInfo with caps");
        assert_eq!(
            info.capabilities,
            Some(ServerCapabilities {
                server_audio_mix: true,
                default_downlink_audio_mode: Some(DownlinkAudioMode::Mixed),
            })
        );
        let encoded = serde_json::to_string(&info).unwrap();
        let round_trip: ServerInfo = serde_json::from_str(&encoded).unwrap();
        assert_eq!(round_trip, info);
    }

    #[test]
    fn join_token_request_and_response_optional_audio_mix_fields() {
        let req = JoinTokenRequest {
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            metadata: String::new(),
            password: None,
            passphrase: None,
            preferred_audio_mix_mode: Some(DownlinkAudioMode::Direct),
        };
        let req_json = serde_json::to_string(&req).unwrap();
        assert!(req_json.contains("\"preferred_audio_mix_mode\":\"direct\""));
        let parsed_req: JoinTokenRequest = serde_json::from_str(&req_json).unwrap();
        assert_eq!(parsed_req, req);

        // Missing audio_mix parses as None.
        let legacy_resp = r#"{
            "url": "ws://localhost:7880",
            "token": "test-jwt",
            "channel_id": "general",
            "room_name": "mumbo-general",
            "identity": "alice",
            "display_name": "Alice",
            "expires_at": "2027-01-02T00:00:00Z"
        }"#;
        let resp: JoinTokenResponse = serde_json::from_str(legacy_resp).unwrap();
        assert_eq!(resp.audio_mix, None);

        // Present audio_mix round-trips cleanly.
        let mixed_resp = r#"{
            "url": "ws://localhost:7880",
            "token": "test-jwt",
            "channel_id": "general",
            "room_name": "mumbo-general",
            "identity": "alice",
            "display_name": "Alice",
            "expires_at": "2027-01-02T00:00:00Z",
            "audio_mix": {
                "mode": "mixed",
                "reason": "default",
                "mixer_identity": "mumbo-mixer",
                "mix_track_name": "mumbo-mix:alice",
                "sample_rate_hz": 48000,
                "channels": 2
            }
        }"#;
        let resp: JoinTokenResponse = serde_json::from_str(mixed_resp).unwrap();
        assert_eq!(
            resp.audio_mix,
            Some(TokenAudioMixConfig {
                mode: DownlinkAudioMode::Mixed,
                reason: AudioMixReason::Default,
                mixer_identity: "mumbo-mixer".to_string(),
                mix_track_name: "mumbo-mix:alice".to_string(),
                sample_rate_hz: 48_000,
                channels: 2,
            })
        );
        let encoded = serde_json::to_string(&resp).unwrap();
        let round_trip: JoinTokenResponse = serde_json::from_str(&encoded).unwrap();
        assert_eq!(round_trip, resp);
    }

    #[test]
    fn speaker_preference_clamping_and_validation_bounds() {
        let too_high = SpeakerMixPreference {
            volume: 3.5,
            muted: false,
            split: false,
        };
        assert!(too_high.validate().is_err());
        assert_eq!(too_high.clamped().volume, MAX_SPEAKER_VOLUME);

        let negative = SpeakerMixPreference {
            volume: -0.1,
            muted: false,
            split: true,
        };
        assert!(negative.validate().is_err());
        assert_eq!(negative.clamped().volume, MIN_SPEAKER_VOLUME);

        let nan = SpeakerMixPreference {
            volume: f32::NAN,
            muted: false,
            split: false,
        };
        assert!(nan.validate().is_err());
        assert_eq!(nan.clamped().volume, DEFAULT_SPEAKER_VOLUME);

        let pos_inf = SpeakerMixPreference {
            volume: f32::INFINITY,
            muted: false,
            split: false,
        };
        assert!(pos_inf.validate().is_err());
        assert_eq!(pos_inf.clamped().volume, MAX_SPEAKER_VOLUME);

        let neg_inf = SpeakerMixPreference {
            volume: f32::NEG_INFINITY,
            muted: false,
            split: false,
        };
        assert!(neg_inf.validate().is_err());
        assert_eq!(neg_inf.clamped().volume, MIN_SPEAKER_VOLUME);

        let muted = SpeakerMixPreference {
            volume: 2.0,
            muted: true,
            split: false,
        };
        assert!(muted.validate().is_ok());
        assert_eq!(muted.effective_gain(), 0.0);

        let valid_edges = [0.0_f32, 1.0, 3.0];
        for v in valid_edges {
            let p = SpeakerMixPreference {
                volume: v,
                muted: false,
                split: false,
            };
            assert!(p.validate().is_ok());
            assert_eq!(p.effective_gain(), v);
        }
    }

    #[test]
    fn audio_mix_preferences_round_trip_and_validate_map_limits() {
        let wire = r#"{
            "channel_id": "general",
            "room_name": "mumbo-general",
            "listener_identity": "alice",
            "mode": "mixed",
            "reason": "default",
            "preferred_mode": "mixed",
            "mixer_identity": "mumbo-mixer",
            "mix_track_name": "mumbo-mix:alice",
            "sample_rate_hz": 48000,
            "channels": 2,
            "revision": 7,
            "applied_revision": 6,
            "sync_state": "pending",
            "speakers": {
                "bob": { "volume": 1.5, "muted": false, "split": true },
                "carol": { "volume": 0.0, "muted": true, "split": false }
            }
        }"#;
        let prefs: AudioMixPreferences = serde_json::from_str(wire).expect("parse full prefs");
        assert!(prefs.validate().is_ok());
        assert_eq!(prefs.mode, DownlinkAudioMode::Mixed);
        assert_eq!(prefs.revision, 7);
        assert_eq!(prefs.applied_revision, 6);
        assert_eq!(prefs.sync_state, AudioMixSyncState::Pending);
        assert_eq!(prefs.speakers.len(), 2);
        assert!(prefs.speakers["bob"].split);
        let round_trip: AudioMixPreferences =
            serde_json::from_str(&serde_json::to_string(&prefs).unwrap()).unwrap();
        assert_eq!(round_trip, prefs);

        // Minimal shape also parses cleanly.
        let minimal = r#"{"mode":"direct","revision":2,"speakers":{"bob":{"volume":1.2}}}"#;
        let parsed: AudioMixPreferences = serde_json::from_str(minimal).unwrap();
        assert_eq!(parsed.mode, DownlinkAudioMode::Direct);
        assert_eq!(parsed.revision, 2);
        assert_eq!(parsed.speakers["bob"].volume, 1.2);
        assert!(!parsed.speakers["bob"].muted);
        assert!(!parsed.speakers["bob"].split);
        assert!(parsed.validate().is_ok());

        // Oversized map (> 128) rejected.
        let mut oversized = AudioMixPreferences::default();
        for idx in 0..=MAX_SPEAKER_PREFERENCES {
            oversized
                .speakers
                .insert(format!("user-{idx}"), SpeakerMixPreference::default());
        }
        assert!(matches!(
            oversized.validate(),
            Err(AudioMixValidationError::TooManySpeakers {
                count: 129,
                max: 128
            })
        ));

        // Reserved mixer identity key rejected.
        let mut reserved = AudioMixPreferences::default();
        reserved
            .speakers
            .insert("MUMBO-MIXER".to_string(), SpeakerMixPreference::default());
        assert!(matches!(
            reserved.validate(),
            Err(AudioMixValidationError::InvalidSpeakerIdentity { .. })
        ));

        // Out-of-range volume rejected by map validate().
        let mut bad_vol = AudioMixPreferences::default();
        bad_vol.speakers.insert(
            "bob".to_string(),
            SpeakerMixPreference {
                volume: 3.5,
                muted: false,
                split: false,
            },
        );
        assert!(matches!(
            bad_vol.validate(),
            Err(AudioMixValidationError::InvalidVolume {
                speaker: Some(ref s)
            }) if s == "bob"
        ));
    }

    #[test]
    fn mixer_identity_matching_is_case_insensitive_and_trimmed() {
        assert!(is_mixer_identity("mumbo-mixer", DEFAULT_MIXER_IDENTITY));
        assert!(is_mixer_identity(" MUMBO-MIXER ", ""));
        assert!(is_mixer_identity("custom-mix", "custom-mix"));
        assert!(!is_mixer_identity("alice", DEFAULT_MIXER_IDENTITY));
        assert_eq!(mix_track_name_for("alice"), "mumbo-mix:alice");
    }
}
