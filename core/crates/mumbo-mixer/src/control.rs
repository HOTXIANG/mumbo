//! Wire-compatible `serde` models for `mumbo-server`'s internal mixer control
//! contract (`/api/v1/internal/mixer/*`) defined by ADR-0009 and
//! `protocol/openapi.yaml`.

use std::collections::BTreeMap;
use std::fmt;

use serde::{Deserialize, Deserializer, Serialize};

use crate::{DEFAULT_MIX_BITRATE_BPS, DEFAULT_SPEAKER_GAIN};

/// Redacted wrapper for secrets such as `MUMBO_MIXER_SHARED_SECRET` and
/// short-lived LiveKit room join JWTs.
///
/// Both [`fmt::Debug`] and [`fmt::Display`] always print `[REDACTED]` so secret
/// values can never leak into logs, panic messages, or error formatting.
#[derive(Clone, PartialEq, Eq)]
pub struct SecretString(String);

impl SecretString {
    /// Wraps a secret value.
    pub fn new(value: impl Into<String>) -> Self {
        Self(value.into())
    }

    /// Exposes the underlying secret value only at the explicit boundary where
    /// it is sent as an `Authorization: Bearer` header or passed to `Room::connect`.
    #[inline]
    pub fn expose(&self) -> &str {
        &self.0
    }

    /// Reports whether the wrapped secret is empty or whitespace-only.
    #[inline]
    pub fn is_empty(&self) -> bool {
        self.0.trim().is_empty()
    }
}

impl fmt::Debug for SecretString {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl fmt::Display for SecretString {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("[REDACTED]")
    }
}

impl<'de> Deserialize<'de> for SecretString {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        String::deserialize(deserializer).map(SecretString::new)
    }
}

/// Validates a `MixerWorkerID` against `protocol/openapi.yaml`:
/// `^[A-Za-z0-9._:-]{1,128}$`.
pub fn is_valid_worker_id(id: &str) -> bool {
    let bytes = id.as_bytes();
    if bytes.is_empty() || bytes.len() > 128 {
        return false;
    }
    bytes
        .iter()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b':' | b'-'))
}

/// Downlink audio mode matching `AudioMixMode` in `protocol/openapi.yaml`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AudioMixMode {
    #[default]
    Mixed,
    Direct,
}

/// Channel-level audio profile matching `ChannelAudioProfile` in
/// `protocol/openapi.yaml` and `server/internal/channel/audio_profile.go`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChannelAudioProfile {
    #[default]
    Voice,
    LowBandwidth,
    #[serde(rename = "music_hifi")]
    MusicHiFi,
    #[serde(other)]
    Unknown,
}

impl ChannelAudioProfile {
    /// Returns the stereo mix encoder bitrate ceiling (bps) bounded by the
    /// channel's `audio_profile` preset, defaulting to [`DEFAULT_MIX_BITRATE_BPS`].
    pub const fn max_mix_bitrate_bps(self) -> u64 {
        match self {
            Self::LowBandwidth => 12_000,
            Self::Voice | Self::Unknown => DEFAULT_MIX_BITRATE_BPS,
            Self::MusicHiFi => 256_000,
        }
    }
}

fn default_speaker_volume() -> f32 {
    DEFAULT_SPEAKER_GAIN
}

/// Per-speaker listener preference matching `AudioMixSpeakerPreference` in
/// `protocol/openapi.yaml`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct AudioMixSpeakerPreference {
    #[serde(default = "default_speaker_volume")]
    pub volume: f32,
    #[serde(default)]
    pub muted: bool,
    #[serde(default)]
    pub split: bool,
}

impl Default for AudioMixSpeakerPreference {
    fn default() -> Self {
        Self {
            volume: DEFAULT_SPEAKER_GAIN,
            muted: false,
            split: false,
        }
    }
}

/// Request body for `POST /api/v1/internal/mixer/heartbeat`
/// (`MixerHeartbeatRequest` in `protocol/openapi.yaml`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MixerHeartbeatRequest {
    pub worker_id: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub node_ids: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub active_rooms: Vec<String>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub version: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub capacity_rooms: Option<u32>,
}

/// Response body for `POST /api/v1/internal/mixer/heartbeat`
/// (`MixerHeartbeatResponse` in `protocol/openapi.yaml`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MixerHeartbeatResponse {
    pub accepted: bool,
    pub server_time: String,
    pub heartbeat_ttl_seconds: u64,
    #[serde(default)]
    pub assigned_rooms: Vec<String>,
}

/// Per-listener assignment entry matching `MixerListenerAssignment` in
/// `protocol/openapi.yaml`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MixerListenerAssignment {
    pub identity: String,
    pub mode: AudioMixMode,
    pub revision: u64,
    #[serde(default)]
    pub applied_revision: u64,
    #[serde(default)]
    pub speakers: BTreeMap<String, AudioMixSpeakerPreference>,
}

/// Per-room assignment entry matching `MixerRoomAssignment` in
/// `protocol/openapi.yaml`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MixerRoomAssignment {
    pub channel_id: String,
    pub room_name: String,
    pub node_id: String,
    pub ws_url: String,
    #[serde(default)]
    pub audio_profile: ChannelAudioProfile,
    #[serde(default)]
    pub max_users: u32,
    #[serde(default)]
    pub priority_speakers: Vec<String>,
    #[serde(default)]
    pub listeners: Vec<MixerListenerAssignment>,
    /// Defense-in-depth flag: the server already excludes E2EE rooms from
    /// assignments, but if an E2EE indicator is ever present, the worker refuses
    /// to join or immediately leaves.
    #[serde(default)]
    pub e2ee_enabled: bool,
    /// Defense-in-depth E2EE mode indicator (`None`, `""`, or `"none"` means
    /// non-E2EE; any other value is treated as E2EE fail-closed).
    #[serde(default)]
    pub e2ee_mode: Option<String>,
}

impl MixerRoomAssignment {
    /// Reports whether this assignment indicates an E2EE room (fail-closed).
    pub fn is_e2ee(&self) -> bool {
        if self.e2ee_enabled {
            return true;
        }
        match self.e2ee_mode.as_deref() {
            None => false,
            Some(mode) => {
                let trimmed = mode.trim();
                !trimmed.is_empty() && !trimmed.eq_ignore_ascii_case("none")
            }
        }
    }

    /// Reports whether at least one non-mixer listener in this assignment has
    /// `mode == AudioMixMode::Mixed`.
    pub fn has_mixed_listener(&self) -> bool {
        self.listeners.iter().any(|listener| {
            listener.mode == AudioMixMode::Mixed && !crate::is_mixer_identity(&listener.identity)
        })
    }
}

/// Response body for `GET /api/v1/internal/mixer/assignments`
/// (`MixerAssignmentsResponse` in `protocol/openapi.yaml`).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MixerAssignmentsResponse {
    pub worker_id: String,
    pub generation: u64,
    pub server_time: String,
    #[serde(default)]
    pub assignments: Vec<MixerRoomAssignment>,
}

/// Request body for `POST /api/v1/internal/mixer/room-token`
/// (`MixerRoomTokenRequest` in `protocol/openapi.yaml`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MixerRoomTokenRequest {
    pub worker_id: String,
    pub channel_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub room_name: Option<String>,
}

/// Response body for `POST /api/v1/internal/mixer/room-token`
/// (`MixerRoomTokenResponse` in `protocol/openapi.yaml`).
///
/// The `token` field is a [`SecretString`], so `Debug` output never reveals the
/// raw join JWT.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct MixerRoomTokenResponse {
    pub url: String,
    pub token: SecretString,
    pub channel_id: String,
    pub room_name: String,
    pub node_id: String,
    pub identity: String,
    pub expires_at: String,
    pub token_ttl_seconds: u64,
    pub server_time: String,
}

/// Request body for `POST /api/v1/internal/mixer/ack`
/// (`MixerAckRequest` in `protocol/openapi.yaml`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MixerAckRequest {
    pub worker_id: String,
    pub room_name: String,
    pub listener_identity: String,
    pub applied_revision: u64,
}

/// Response body for `POST /api/v1/internal/mixer/ack`
/// (`MixerAckResponse` in `protocol/openapi.yaml`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MixerAckResponse {
    pub acknowledged: bool,
    pub applied_revision: u64,
    pub revision: u64,
}

/// Standard `mumbo-server` error envelope (`ErrorResponse` in
/// `protocol/openapi.yaml`).
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ApiErrorEnvelope {
    pub error: ApiErrorDetail,
}

/// Detail inside [`ApiErrorEnvelope`].
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ApiErrorDetail {
    pub code: String,
    #[serde(default)]
    pub message: String,
}

impl MixerAssignmentsResponse {
    /// Parses a JSON payload from `GET /api/v1/internal/mixer/assignments`.
    pub fn from_json_str(raw: &str) -> Result<Self, serde_json::Error> {
        serde_json::from_str(raw)
    }
}

impl MixerHeartbeatRequest {
    /// Serializes a heartbeat payload for `POST /api/v1/internal/mixer/heartbeat`.
    pub fn to_json_string(&self) -> Result<String, serde_json::Error> {
        serde_json::to_string(self)
    }
}

impl MixerAckRequest {
    /// Serializes an acknowledgement payload for `POST /api/v1/internal/mixer/ack`.
    pub fn to_json_string(&self) -> Result<String, serde_json::Error> {
        serde_json::to_string(self)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn secret_string_redacts_debug_and_display() {
        let raw = "super-sensitive-mixer-secret-value-9999";
        let secret = SecretString::new(raw);
        let dbg = format!("{secret:?}");
        let disp = format!("{secret}");
        assert!(!dbg.contains(raw), "Debug leaked secret: {dbg}");
        assert!(!disp.contains(raw), "Display leaked secret: {disp}");
        assert_eq!(dbg, "[REDACTED]");
        assert_eq!(disp, "[REDACTED]");
        assert_eq!(secret.expose(), raw);
    }

    #[test]
    fn room_token_response_redacts_jwt_in_debug() {
        let jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.payload.signature";
        let payload = serde_json::json!({
            "url": "ws://livekit:7880",
            "token": jwt,
            "channel_id": "root",
            "room_name": "mumbo-root",
            "node_id": "default",
            "identity": "mumbo-mixer",
            "expires_at": "2027-01-02T05:00:00Z",
            "token_ttl_seconds": 7200,
            "server_time": "2027-01-02T03:00:00Z"
        });
        let parsed: MixerRoomTokenResponse = serde_json::from_value(payload).unwrap();
        let dbg = format!("{parsed:?}");
        assert!(!dbg.contains(jwt), "Debug leaked join JWT: {dbg}");
        assert!(dbg.contains("[REDACTED]"));
        assert_eq!(parsed.token.expose(), jwt);
    }

    #[test]
    fn wire_models_match_openapi_contract() {
        let heartbeat = MixerHeartbeatRequest {
            worker_id: "mixer-a.example-1".to_string(),
            node_ids: vec!["default".to_string()],
            active_rooms: vec!["mumbo-root".to_string()],
            version: "0.1.0".to_string(),
            capacity_rooms: Some(32),
        };
        let v = serde_json::to_value(&heartbeat).unwrap();
        assert_eq!(v["worker_id"], "mixer-a.example-1");
        assert_eq!(v["node_ids"], serde_json::json!(["default"]));
        assert_eq!(v["active_rooms"], serde_json::json!(["mumbo-root"]));
        assert_eq!(v["capacity_rooms"], 32);

        let assignments_json = r#"{
            "worker_id": "mixer-1",
            "generation": 42,
            "server_time": "2027-01-02T03:00:00Z",
            "assignments": [{
                "channel_id": "root",
                "room_name": "mumbo-root",
                "node_id": "default",
                "ws_url": "ws://127.0.0.1:7880",
                "audio_profile": "voice",
                "max_users": 64,
                "priority_speakers": ["mod1"],
                "listeners": [
                    {
                        "identity": "alice",
                        "mode": "mixed",
                        "revision": 7,
                        "applied_revision": 5,
                        "speakers": {
                            "bob": { "volume": 1.5, "muted": false, "split": true }
                        }
                    },
                    {
                        "identity": "bob",
                        "mode": "direct",
                        "revision": 3,
                        "applied_revision": 3,
                        "speakers": {}
                    }
                ]
            }]
        }"#;
        let parsed: MixerAssignmentsResponse = serde_json::from_str(assignments_json).unwrap();
        assert_eq!(parsed.generation, 42);
        assert_eq!(parsed.assignments.len(), 1);
        let room = &parsed.assignments[0];
        assert!(!room.is_e2ee());
        assert!(room.has_mixed_listener());
        assert_eq!(room.audio_profile, ChannelAudioProfile::Voice);
        assert_eq!(room.audio_profile.max_mix_bitrate_bps(), 96_000);
        assert_eq!(room.listeners[0].mode, AudioMixMode::Mixed);
        assert_eq!(room.listeners[1].mode, AudioMixMode::Direct);
        assert!(room.listeners[0].speakers["bob"].split);
    }

    #[test]
    fn e2ee_detection_is_fail_closed() {
        let base = MixerRoomAssignment {
            channel_id: "ch1".to_string(),
            room_name: "mumbo-ch1".to_string(),
            node_id: "default".to_string(),
            ws_url: "ws://127.0.0.1:7880".to_string(),
            audio_profile: ChannelAudioProfile::Voice,
            max_users: 0,
            priority_speakers: Vec::new(),
            listeners: Vec::new(),
            e2ee_enabled: false,
            e2ee_mode: None,
        };
        assert!(!base.is_e2ee());

        let mut with_flag = base.clone();
        with_flag.e2ee_enabled = true;
        assert!(with_flag.is_e2ee());

        let mut with_none_mode = base.clone();
        with_none_mode.e2ee_mode = Some("none".to_string());
        assert!(!with_none_mode.is_e2ee());

        let mut with_sframe = base;
        with_sframe.e2ee_mode = Some("sframe".to_string());
        assert!(with_sframe.is_e2ee());
    }

    #[test]
    fn worker_id_validation() {
        assert!(is_valid_worker_id("mixer-a.example_1:0"));
        assert!(!is_valid_worker_id(""));
        assert!(!is_valid_worker_id("bad id"));
        assert!(!is_valid_worker_id("bad/id"));
        assert!(!is_valid_worker_id(&"a".repeat(129)));
    }
}
