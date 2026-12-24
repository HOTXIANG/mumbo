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
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::time::Duration;

use serde::{Deserialize, Serialize};

pub use mumbo_core::channel_switch::{
    ChannelSwitchAck, ChannelSwitchError, ChannelSwitchPayload, ChannelSwitchValidator,
    CHANNEL_SWITCH_RPC_METHOD,
};
pub use mumbo_core::vad::{compute_rms_level_i16, VadConfig, VadGate, VadGateState};

/// Native Opus sample rate used across all Mumbo audio profiles.
pub const DEFAULT_AUDIO_SAMPLE_RATE_HZ: u32 = 48_000;
/// Minimum Opus target bitrate in bits per second across Mumbo presets.
pub const MIN_OPUS_BITRATE_BPS: u64 = 12_000;
/// RFC 6716 Opus maximum bitrate ceiling in bits per second.
pub const MAX_OPUS_BITRATE_BPS: u64 = 510_000;

/// Channel-level audio quality and resilience preset aligned with
/// `server/internal/channel/audio_profile.go` and
/// `clients/apple/Sources/MumboCore/AudioProfile.swift`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AudioProfile {
    #[default]
    Voice,
    LowBandwidth,
    #[serde(rename = "music_hifi")]
    MusicHiFi,
}

impl AudioProfile {
    /// Parses a wire profile string. Empty/whitespace defaults to [`Self::Voice`].
    pub fn parse(raw: &str) -> Result<Self, VoiceError> {
        match raw.trim() {
            "" | "voice" => Ok(Self::Voice),
            "low_bandwidth" => Ok(Self::LowBandwidth),
            "music_hifi" => Ok(Self::MusicHiFi),
            other => Err(VoiceError::Unsupported(format!(
                "unsupported audio_profile: {other}"
            ))),
        }
    }

    /// Returns the wire identifier matching `protocol/openapi.yaml`.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Voice => "voice",
            Self::LowBandwidth => "low_bandwidth",
            Self::MusicHiFi => "music_hifi",
        }
    }

    /// Returns the recommended OSS-compatible encoding and capture preset.
    pub fn preset(self) -> AudioProfilePreset {
        match self {
            Self::LowBandwidth => AudioProfilePreset {
                profile: Self::LowBandwidth,
                max_bitrate_bps: 12_000,
                stereo: false,
                dtx: true,
                red: true,
                in_band_fec: true,
                sample_rate_hz: DEFAULT_AUDIO_SAMPLE_RATE_HZ,
                recommended_aec: true,
                recommended_ns: true,
                recommended_agc: true,
                noise_cancellation_mode: "webrtc_ns".to_string(),
            },
            Self::MusicHiFi => AudioProfilePreset {
                profile: Self::MusicHiFi,
                max_bitrate_bps: 256_000,
                stereo: true,
                dtx: false,
                red: true,
                in_band_fec: true,
                sample_rate_hz: DEFAULT_AUDIO_SAMPLE_RATE_HZ,
                recommended_aec: false,
                recommended_ns: false,
                recommended_agc: false,
                noise_cancellation_mode: "none".to_string(),
            },
            Self::Voice => AudioProfilePreset {
                profile: Self::Voice,
                max_bitrate_bps: 32_000,
                stereo: false,
                dtx: true,
                red: true,
                in_band_fec: true,
                sample_rate_hz: DEFAULT_AUDIO_SAMPLE_RATE_HZ,
                recommended_aec: true,
                recommended_ns: true,
                recommended_agc: true,
                noise_cancellation_mode: "webrtc_ns".to_string(),
            },
        }
    }
}

/// Wire-compatible preset description aligned with Go `AudioProfilePreset` and
/// Apple `AudioProfilePreset`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioProfilePreset {
    pub profile: AudioProfile,
    pub max_bitrate_bps: u64,
    pub stereo: bool,
    pub dtx: bool,
    pub red: bool,
    #[serde(default = "default_true")]
    pub in_band_fec: bool,
    #[serde(default = "default_sample_rate_hz")]
    pub sample_rate_hz: u32,
    #[serde(default)]
    pub recommended_aec: bool,
    #[serde(default)]
    pub recommended_ns: bool,
    #[serde(default)]
    pub recommended_agc: bool,
    #[serde(default)]
    pub noise_cancellation_mode: String,
}

fn default_true() -> bool {
    true
}

fn default_sample_rate_hz() -> u32 {
    DEFAULT_AUDIO_SAMPLE_RATE_HZ
}

impl AudioProfilePreset {
    /// Returns the bitrate clamped to `[MIN_OPUS_BITRATE_BPS, MAX_OPUS_BITRATE_BPS]`.
    pub fn clamped_bitrate_bps(&self) -> u64 {
        self.max_bitrate_bps
            .clamp(MIN_OPUS_BITRATE_BPS, MAX_OPUS_BITRATE_BPS)
    }

    /// Mirrors LiveKit's `TF_NO_DTX` flag when DTX is disabled.
    pub fn disable_dtx(&self) -> bool {
        !self.dtx
    }

    /// Returns `2` for stereo presets and `1` for mono presets.
    pub fn channels(&self) -> u8 {
        if self.stereo {
            2
        } else {
            1
        }
    }
}

/// Pure SDK-independent audio publish options mapped from [`AudioProfile`] /
/// [`AudioProfilePreset`] and forwarded into `livekit::options::TrackPublishOptions`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioPublishParams {
    pub max_bitrate_bps: u64,
    pub dtx: bool,
    pub red: bool,
    pub channels: u8,
    pub in_band_fec: bool,
    pub sample_rate_hz: u32,
}

impl AudioPublishParams {
    /// Maps an [`AudioProfile`] directly into publish parameters.
    pub fn from_profile(profile: AudioProfile) -> Self {
        Self::from_preset(&profile.preset())
    }

    /// Maps an [`AudioProfilePreset`] into clamped publish parameters.
    pub fn from_preset(preset: &AudioProfilePreset) -> Self {
        Self {
            max_bitrate_bps: preset.clamped_bitrate_bps(),
            dtx: preset.dtx,
            red: preset.red,
            channels: preset.channels(),
            in_band_fec: preset.in_band_fec,
            sample_rate_hz: if preset.sample_rate_hz == 0 {
                DEFAULT_AUDIO_SAMPLE_RATE_HZ
            } else {
                preset.sample_rate_hz
            },
        }
    }

    /// Resolves publish parameters from [`VoiceMediaOptions`], preferring an
    /// explicit `audio_preset` when present.
    pub fn from_media_options(options: &VoiceMediaOptions) -> Self {
        match &options.audio_preset {
            Some(preset) => Self::from_preset(preset),
            None => Self::from_profile(options.audio_profile),
        }
    }
}

/// Default SFrame ratchet salt matching LiveKit Rust/Swift/Android/Web SDKs.
pub const E2EE_DEFAULT_RATCHET_SALT: &str = "LKFrameEncryptionKey";
/// Default SFrame ratchet window size matching LiveKit SDKs (`sframe_ratchet`).
pub const E2EE_DEFAULT_RATCHET_WINDOW_SIZE: i32 = 16;
/// Default decryption failure tolerance (`-1` = no tolerance / fail closed).
pub const E2EE_DEFAULT_FAILURE_TOLERANCE: i32 = -1;
/// Default SFrame key ring size matching LiveKit Rust/Swift SDKs.
pub const E2EE_DEFAULT_KEY_RING_SIZE: i32 = 16;
/// Maximum SFrame key ring size (1-byte key index trailer: slots `0..=255`).
pub const E2EE_MAX_KEY_RING_SIZE: i32 = 256;
/// AES-128-GCM key length in bytes.
pub const E2EE_KEY_SIZE_128_BYTES: usize = 16;
/// AES-256-GCM key length in bytes.
pub const E2EE_KEY_SIZE_256_BYTES: usize = 32;

/// Overwrites sensitive byte buffers using volatile writes so the compiler
/// cannot optimize zeroization away.
pub fn zeroize_bytes(buf: &mut [u8]) {
    for byte in buf.iter_mut() {
        // SAFETY: `byte` is a valid mutable reference to an initialized `u8`.
        unsafe { std::ptr::write_volatile(byte, 0) };
    }
    std::sync::atomic::compiler_fence(std::sync::atomic::Ordering::SeqCst);
}

/// Overwrites and clears a UTF-8 `String`'s backing bytes before freeing.
pub fn zeroize_string(s: &mut String) {
    // SAFETY: Writing all zeros preserves valid UTF-8 (`\0` bytes), and `clear()`
    // resets the length to 0 immediately afterward.
    unsafe { zeroize_bytes(s.as_bytes_mut()) };
    s.clear();
}

/// SFrame key derivation algorithm aligned with LiveKit SDKs.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum E2eeKeyDerivation {
    /// Used for UTF-8 passphrase inputs across Rust/Swift/Android/Web SDKs.
    #[default]
    Pbkdf2,
    /// Used for raw binary key byte inputs across Rust/Swift/Android/Web SDKs.
    Hkdf,
}

/// Explicit key input representation preventing silent cross-SDK PBKDF2/HKDF mismatches.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum E2eeKeyInputMode {
    /// String passphrase input (MUST pair with [`E2eeKeyDerivation::Pbkdf2`]).
    #[default]
    Passphrase,
    /// Raw binary key bytes (MUST pair with [`E2eeKeyDerivation::Hkdf`]).
    RawBytes,
}

impl E2eeKeyInputMode {
    /// Returns the mandatory KDF required for cross-SDK interoperability.
    pub fn key_derivation(self) -> E2eeKeyDerivation {
        match self {
            Self::Passphrase => E2eeKeyDerivation::Pbkdf2,
            Self::RawBytes => E2eeKeyDerivation::Hkdf,
        }
    }

    /// Parses a C ABI integer mode (`0` = passphrase/PBKDF2, `1` = raw bytes/HKDF).
    pub fn from_abi_code(code: i32) -> Result<Self, VoiceError> {
        match code {
            0 => Ok(Self::Passphrase),
            1 => Ok(Self::RawBytes),
            other => Err(VoiceError::Unsupported(format!(
                "unsupported E2EE key input mode code: {other}"
            ))),
        }
    }
}

/// Non-secret runtime state for client-side SFrame E2EE.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum E2eeRuntimeState {
    #[default]
    Disabled,
    Active,
    KeyMismatch,
    Error,
}

/// Cross-SDK SFrame E2EE parameters aligned with `livekit::e2ee::key_provider`,
/// `clients/apple` (`MumboE2EEConfiguration`), and `clients/web` (`validateE2EEConfig`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct E2eeConfig {
    pub enabled: bool,
    pub mode: String,
    #[serde(default)]
    pub input_mode: E2eeKeyInputMode,
    #[serde(default)]
    pub key_derivation: E2eeKeyDerivation,
    #[serde(default = "default_ratchet_salt")]
    pub ratchet_salt: String,
    #[serde(default)]
    pub ratchet_window_size: i32,
    #[serde(default = "default_key_ring_size")]
    pub key_ring_size: i32,
    #[serde(default = "default_key_size_bytes")]
    pub key_size_bytes: usize,
    #[serde(default = "default_failure_tolerance")]
    pub failure_tolerance: i32,
    #[serde(default = "default_true")]
    pub shared_key_mode: bool,
}

fn default_ratchet_salt() -> String {
    E2EE_DEFAULT_RATCHET_SALT.to_string()
}

fn default_key_ring_size() -> i32 {
    E2EE_DEFAULT_KEY_RING_SIZE
}

fn default_key_size_bytes() -> usize {
    E2EE_KEY_SIZE_256_BYTES
}

fn default_failure_tolerance() -> i32 {
    E2EE_DEFAULT_FAILURE_TOLERANCE
}

impl Default for E2eeConfig {
    fn default() -> Self {
        Self::disabled()
    }
}

impl E2eeConfig {
    /// Disabled E2EE configuration.
    pub fn disabled() -> Self {
        Self {
            enabled: false,
            mode: "none".to_string(),
            input_mode: E2eeKeyInputMode::RawBytes,
            key_derivation: E2eeKeyDerivation::Hkdf,
            ratchet_salt: default_ratchet_salt(),
            ratchet_window_size: 0,
            key_ring_size: E2EE_DEFAULT_KEY_RING_SIZE,
            key_size_bytes: E2EE_KEY_SIZE_256_BYTES,
            failure_tolerance: E2EE_DEFAULT_FAILURE_TOLERANCE,
            shared_key_mode: true,
        }
    }

    /// Builds a validated default configuration for `mode` matching Apple/Web presets:
    /// - `sframe_shared_key` -> `Passphrase` + `Pbkdf2`, `ratchet_window_size = 0`
    /// - `sframe_ratchet` -> `RawBytes` + `Hkdf`, `ratchet_window_size = 16`
    pub fn for_mode(mode: &str) -> Result<Self, VoiceError> {
        match mode.trim() {
            "" | "none" => Ok(Self::disabled()),
            "sframe_shared_key" => Ok(Self {
                enabled: true,
                mode: "sframe_shared_key".to_string(),
                input_mode: E2eeKeyInputMode::Passphrase,
                key_derivation: E2eeKeyDerivation::Pbkdf2,
                ratchet_salt: default_ratchet_salt(),
                ratchet_window_size: 0,
                key_ring_size: E2EE_DEFAULT_KEY_RING_SIZE,
                key_size_bytes: E2EE_KEY_SIZE_256_BYTES,
                failure_tolerance: E2EE_DEFAULT_FAILURE_TOLERANCE,
                shared_key_mode: true,
            }),
            "sframe_ratchet" => Ok(Self {
                enabled: true,
                mode: "sframe_ratchet".to_string(),
                input_mode: E2eeKeyInputMode::RawBytes,
                key_derivation: E2eeKeyDerivation::Hkdf,
                ratchet_salt: default_ratchet_salt(),
                ratchet_window_size: E2EE_DEFAULT_RATCHET_WINDOW_SIZE,
                key_ring_size: E2EE_DEFAULT_KEY_RING_SIZE,
                key_size_bytes: E2EE_KEY_SIZE_256_BYTES,
                failure_tolerance: E2EE_DEFAULT_FAILURE_TOLERANCE,
                shared_key_mode: true,
            }),
            other => Err(VoiceError::Unsupported(format!(
                "unsupported e2ee_mode: {other}"
            ))),
        }
    }

    /// Resolves and validates E2EE configuration from [`VoiceMediaOptions`].
    /// Fails closed if `e2ee_enabled` is true and the mode or parameters are invalid.
    pub fn from_media_options(options: &VoiceMediaOptions) -> Result<Self, VoiceError> {
        if !options.e2ee_enabled {
            return Ok(Self::disabled());
        }
        let cfg = match &options.e2ee_config {
            Some(explicit) => {
                let mut cloned = explicit.clone();
                cloned.enabled = true;
                if cloned.mode.trim().is_empty() {
                    cloned.mode = options.e2ee_mode.clone();
                }
                cloned
            }
            None => {
                let mode = options.e2ee_mode.trim();
                if mode.is_empty() || mode == "none" {
                    return Err(VoiceError::Unsupported(
                        "e2ee_enabled requires e2ee_mode to be 'sframe_shared_key' or 'sframe_ratchet'"
                            .to_string(),
                    ));
                }
                Self::for_mode(mode)?
            }
        };
        cfg.validate()?;
        Ok(cfg)
    }

    /// Validates all cross-SDK parameters fail-closed.
    pub fn validate(&self) -> Result<(), VoiceError> {
        if !self.enabled {
            return Ok(());
        }
        let mode = self.mode.trim();
        if mode != "sframe_shared_key" && mode != "sframe_ratchet" {
            return Err(VoiceError::Unsupported(format!(
                "unsupported e2ee_mode when enabled: {mode}"
            )));
        }
        let expected_kdf = self.input_mode.key_derivation();
        if self.key_derivation != expected_kdf {
            return Err(VoiceError::Unsupported(format!(
                "E2EE key derivation mismatch: input_mode={:?} requires {:?}, got {:?}",
                self.input_mode, expected_kdf, self.key_derivation
            )));
        }
        if self.ratchet_salt.trim().is_empty() {
            return Err(VoiceError::Unsupported(
                "E2EE ratchet_salt must not be empty".to_string(),
            ));
        }
        if self.ratchet_window_size < 0 {
            return Err(VoiceError::Unsupported(
                "E2EE ratchet_window_size must be non-negative".to_string(),
            ));
        }
        if !(1..=E2EE_MAX_KEY_RING_SIZE).contains(&self.key_ring_size) {
            return Err(VoiceError::Unsupported(format!(
                "E2EE key_ring_size must be in 1..={E2EE_MAX_KEY_RING_SIZE}"
            )));
        }
        if self.key_size_bytes != E2EE_KEY_SIZE_128_BYTES
            && self.key_size_bytes != E2EE_KEY_SIZE_256_BYTES
        {
            return Err(VoiceError::Unsupported(format!(
                "E2EE key_size_bytes must be {E2EE_KEY_SIZE_128_BYTES} or {E2EE_KEY_SIZE_256_BYTES}"
            )));
        }
        if self.failure_tolerance < -1 {
            return Err(VoiceError::Unsupported(
                "E2EE failure_tolerance must be >= -1".to_string(),
            ));
        }
        Ok(())
    }
}

/// Sensitive E2EE key material wrapper that redacts `Debug` output and
/// volatile-zeroizes backing bytes on explicit clear or [`Drop`].
pub struct E2eeKeyMaterial {
    bytes: Vec<u8>,
    key_index: i32,
    input_mode: E2eeKeyInputMode,
    epoch: u64,
    zeroized: bool,
}

impl fmt::Debug for E2eeKeyMaterial {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("E2eeKeyMaterial")
            .field("len", &self.bytes.len())
            .field("key_index", &self.key_index)
            .field("input_mode", &self.input_mode)
            .field("epoch", &self.epoch)
            .field("zeroized", &self.zeroized)
            .field("bytes", &"<redacted>")
            .finish()
    }
}

impl Drop for E2eeKeyMaterial {
    fn drop(&mut self) {
        self.zeroize();
    }
}

impl E2eeKeyMaterial {
    /// Creates key material from a non-empty UTF-8 passphrase (`PBKDF2`).
    pub fn from_passphrase(
        passphrase: &str,
        key_index: i32,
        epoch: u64,
    ) -> Result<Self, VoiceError> {
        if passphrase.is_empty() {
            return Err(VoiceError::Unsupported(
                "E2EE passphrase must not be empty".to_string(),
            ));
        }
        if !(0..E2EE_MAX_KEY_RING_SIZE).contains(&key_index) {
            return Err(VoiceError::Unsupported(
                "E2EE key_index must be in 0..=255".to_string(),
            ));
        }
        Ok(Self {
            bytes: passphrase.as_bytes().to_vec(),
            key_index,
            input_mode: E2eeKeyInputMode::Passphrase,
            epoch,
            zeroized: false,
        })
    }

    /// Creates key material from raw binary bytes (`HKDF`), enforcing minimum key length.
    pub fn from_raw_bytes(
        mut bytes: Vec<u8>,
        key_index: i32,
        required_key_size_bytes: usize,
        epoch: u64,
    ) -> Result<Self, VoiceError> {
        if bytes.is_empty() || bytes.len() < required_key_size_bytes {
            zeroize_bytes(&mut bytes);
            return Err(VoiceError::Unsupported(format!(
                "E2EE raw key length must be at least {required_key_size_bytes} bytes"
            )));
        }
        if !(0..E2EE_MAX_KEY_RING_SIZE).contains(&key_index) {
            zeroize_bytes(&mut bytes);
            return Err(VoiceError::Unsupported(
                "E2EE key_index must be in 0..=255".to_string(),
            ));
        }
        Ok(Self {
            bytes,
            key_index,
            input_mode: E2eeKeyInputMode::RawBytes,
            epoch,
            zeroized: false,
        })
    }

    /// Builds key material for the specified `input_mode` and validates size/index.
    pub fn from_bytes_for_mode(
        mut bytes: Vec<u8>,
        key_index: i32,
        input_mode: E2eeKeyInputMode,
        required_key_size_bytes: usize,
        epoch: u64,
    ) -> Result<Self, VoiceError> {
        match input_mode {
            E2eeKeyInputMode::Passphrase => {
                let res = match std::str::from_utf8(&bytes) {
                    Ok(text) => Self::from_passphrase(text, key_index, epoch),
                    Err(_) => Err(VoiceError::Unsupported(
                        "E2EE passphrase bytes must be valid UTF-8".to_string(),
                    )),
                };
                zeroize_bytes(&mut bytes);
                res
            }
            E2eeKeyInputMode::RawBytes => {
                Self::from_raw_bytes(bytes, key_index, required_key_size_bytes, epoch)
            }
        }
    }

    pub fn key_index(&self) -> i32 {
        self.key_index
    }

    pub fn input_mode(&self) -> E2eeKeyInputMode {
        self.input_mode
    }

    pub fn epoch(&self) -> u64 {
        self.epoch
    }

    pub fn is_zeroized(&self) -> bool {
        self.zeroized
    }

    /// Returns the byte length of the stored key material (`0` if zeroized).
    pub fn byte_len(&self) -> usize {
        if self.zeroized {
            0
        } else {
            self.bytes.len()
        }
    }

    /// Returns a cloned copy of the key bytes (caller must volatile-zeroize it).
    pub fn copy_bytes(&self) -> Option<Vec<u8>> {
        if self.zeroized {
            None
        } else {
            Some(self.bytes.clone())
        }
    }

    /// Volatile-zeroizes and clears all key bytes.
    pub fn zeroize(&mut self) {
        if !self.bytes.is_empty() {
            zeroize_bytes(&mut self.bytes);
            self.bytes.clear();
        }
        self.zeroized = true;
    }
}

/// Non-secret E2EE status snapshot safe for `mumbo_voice_state_json` and logs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct E2eeKeyStatus {
    pub state: E2eeRuntimeState,
    pub mode: String,
    pub input_mode: E2eeKeyInputMode,
    pub key_derivation: E2eeKeyDerivation,
    pub key_ring_size: i32,
    pub ratchet_window_size: i32,
    pub key_size_bytes: usize,
    pub key_index: i32,
    pub epoch: u64,
    pub ratchet_count: u64,
    pub has_key: bool,
    pub shared_key_mode: bool,
    pub ratchet_salt: String,
}

impl Default for E2eeKeyStatus {
    fn default() -> Self {
        Self::disabled()
    }
}

impl E2eeKeyStatus {
    pub fn disabled() -> Self {
        let cfg = E2eeConfig::disabled();
        Self {
            state: E2eeRuntimeState::Disabled,
            mode: cfg.mode,
            input_mode: cfg.input_mode,
            key_derivation: cfg.key_derivation,
            key_ring_size: cfg.key_ring_size,
            ratchet_window_size: cfg.ratchet_window_size,
            key_size_bytes: cfg.key_size_bytes,
            key_index: 0,
            epoch: 0,
            ratchet_count: 0,
            has_key: false,
            shared_key_mode: cfg.shared_key_mode,
            ratchet_salt: cfg.ratchet_salt,
        }
    }
}

/// Manages validated SFrame E2EE configuration, key slots, rotation epochs,
/// and strict zeroization on disconnect or drop.
#[derive(Debug, Default)]
pub struct E2eeSessionController {
    config: E2eeConfig,
    state: E2eeRuntimeState,
    shared_key: Option<E2eeKeyMaterial>,
    participant_keys: std::collections::HashMap<String, E2eeKeyMaterial>,
    current_key_index: i32,
    epoch: u64,
    ratchet_count: u64,
}

impl Drop for E2eeSessionController {
    fn drop(&mut self) {
        self.clear_and_zeroize();
    }
}

impl E2eeSessionController {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn config(&self) -> &E2eeConfig {
        &self.config
    }

    pub fn current_key_index(&self) -> i32 {
        self.current_key_index
    }

    pub fn shared_key(&self) -> Option<&E2eeKeyMaterial> {
        self.shared_key.as_ref()
    }

    pub fn participant_ids(&self) -> Vec<String> {
        self.participant_keys.keys().cloned().collect()
    }

    pub fn participant_key(&self, participant_id: &str) -> Option<&E2eeKeyMaterial> {
        self.participant_keys.get(participant_id)
    }

    /// Returns whether at least one active key is loaded for the configured mode.
    pub fn has_required_key(&self) -> bool {
        if self.config.shared_key_mode {
            self.shared_key
                .as_ref()
                .map(|k| !k.is_zeroized())
                .unwrap_or(false)
        } else {
            self.participant_keys.values().any(|k| !k.is_zeroized())
        }
    }

    fn validate_material_against_config(
        material: &E2eeKeyMaterial,
        config: &E2eeConfig,
        slot_label: &str,
    ) -> Result<(), VoiceError> {
        if material.is_zeroized() {
            return Err(VoiceError::Unsupported(format!(
                "E2EE key material for {slot_label} has been zeroized"
            )));
        }
        let actual_kdf = material.input_mode().key_derivation();
        if actual_kdf != config.key_derivation {
            return Err(VoiceError::Unsupported(format!(
                "E2EE pre-loaded key for {slot_label} uses {:?} ({:?}), but session requires {:?}",
                material.input_mode(),
                actual_kdf,
                config.key_derivation
            )));
        }
        let ring_size = config.key_ring_size.max(1);
        if material.key_index() < 0 || material.key_index() >= ring_size {
            return Err(VoiceError::Unsupported(format!(
                "E2EE pre-loaded key index {} for {slot_label} out of range 0..{ring_size}",
                material.key_index()
            )));
        }
        if material.input_mode() == E2eeKeyInputMode::RawBytes
            && material.byte_len() < config.key_size_bytes
        {
            return Err(VoiceError::Unsupported(format!(
                "E2EE pre-loaded raw key for {slot_label} is {} bytes, requires at least {} bytes",
                material.byte_len(),
                config.key_size_bytes
            )));
        }
        Ok(())
    }

    /// Applies a validated [`E2eeConfig`]. Disabling E2EE zeroizes all keys.
    /// When enabling E2EE, fails closed if any pre-loaded key violates the
    /// target KDF, ring size, or minimum raw key length.
    pub fn configure(&mut self, config: E2eeConfig) -> Result<(), VoiceError> {
        config.validate()?;
        if !config.enabled {
            self.clear_and_zeroize();
            self.config = E2eeConfig::disabled();
            self.state = E2eeRuntimeState::Disabled;
            return Ok(());
        }
        if let Some(shared) = &self.shared_key {
            Self::validate_material_against_config(shared, &config, "shared")?;
        }
        for (pid, mat) in &self.participant_keys {
            Self::validate_material_against_config(mat, &config, pid)?;
        }
        self.config = config;
        self.state = if self.has_required_key() {
            E2eeRuntimeState::Active
        } else {
            E2eeRuntimeState::KeyMismatch
        };
        Ok(())
    }

    /// Stores a key for the shared slot or a specific participant.
    ///
    /// When E2EE is not yet configured (`!self.config.enabled`), raw keys accept
    /// the AES-128 floor (`16` bytes) and full ring range (`0..=255`); exact
    /// KDF, ring size, and key length are enforced fail-closed by [`Self::configure`].
    pub fn set_key(
        &mut self,
        participant_id: Option<&str>,
        key_index: i32,
        mut key_bytes: Vec<u8>,
        input_mode: E2eeKeyInputMode,
    ) -> Result<(), VoiceError> {
        if self.config.enabled && self.config.key_derivation != input_mode.key_derivation() {
            zeroize_bytes(&mut key_bytes);
            return Err(VoiceError::Unsupported(format!(
                "E2EE key input mode {:?} requires {:?}, but session uses {:?}",
                input_mode,
                input_mode.key_derivation(),
                self.config.key_derivation
            )));
        }
        let ring_size = if self.config.enabled {
            self.config.key_ring_size.max(1)
        } else {
            E2EE_MAX_KEY_RING_SIZE
        };
        if key_index < 0 || key_index >= ring_size {
            zeroize_bytes(&mut key_bytes);
            return Err(VoiceError::Unsupported(format!(
                "E2EE key_index {key_index} out of range 0..{ring_size}"
            )));
        }
        let required_key_size = if self.config.enabled {
            self.config.key_size_bytes
        } else {
            E2EE_KEY_SIZE_128_BYTES
        };
        let material = E2eeKeyMaterial::from_bytes_for_mode(
            key_bytes,
            key_index,
            input_mode,
            required_key_size,
            self.epoch,
        )?;
        match participant_id.map(str::trim).filter(|id| !id.is_empty()) {
            None => {
                if let Some(mut old) = self.shared_key.take() {
                    old.zeroize();
                }
                self.shared_key = Some(material);
            }
            Some(pid) => {
                if let Some(mut old) = self.participant_keys.remove(pid) {
                    old.zeroize();
                }
                self.participant_keys.insert(pid.to_string(), material);
            }
        }
        self.current_key_index = key_index;
        if self.config.enabled {
            self.state = E2eeRuntimeState::Active;
        }
        Ok(())
    }

    /// Rotates key material, incrementing `epoch` and advancing `key_index` mod `key_ring_size`
    /// when `key_index` is `None`.
    pub fn rotate_key(
        &mut self,
        participant_id: Option<&str>,
        key_index: Option<i32>,
        key_bytes: Vec<u8>,
        input_mode: E2eeKeyInputMode,
    ) -> Result<i32, VoiceError> {
        let ring_size = self.config.key_ring_size.max(1);
        let target_index = match key_index {
            Some(idx) => idx,
            None => (self.current_key_index + 1).rem_euclid(ring_size),
        };
        let next_epoch = self.epoch.saturating_add(1);
        self.set_key(participant_id, target_index, key_bytes, input_mode)?;
        self.epoch = next_epoch;
        if let Some(pid) = participant_id.map(str::trim).filter(|id| !id.is_empty()) {
            if let Some(mat) = self.participant_keys.get_mut(pid) {
                mat.epoch = next_epoch;
            }
        } else if let Some(mat) = self.shared_key.as_mut() {
            mat.epoch = next_epoch;
        }
        Ok(target_index)
    }

    /// Validates and records a key ratchet step on the given slot.
    pub fn record_ratchet(
        &mut self,
        participant_id: Option<&str>,
        key_index: Option<i32>,
    ) -> Result<i32, VoiceError> {
        if !self.config.enabled {
            return Err(VoiceError::Unsupported("E2EE is not enabled".to_string()));
        }
        let ring_size = self.config.key_ring_size.max(1);
        let target_index = key_index.unwrap_or(self.current_key_index);
        if target_index < 0 || target_index >= ring_size {
            return Err(VoiceError::Unsupported(format!(
                "E2EE key_index {target_index} out of range 0..{ring_size}"
            )));
        }
        let has_slot_key = match participant_id.map(str::trim).filter(|id| !id.is_empty()) {
            Some(pid) => self
                .participant_keys
                .get(pid)
                .map(|k| !k.is_zeroized())
                .unwrap_or(false),
            None => self
                .shared_key
                .as_ref()
                .map(|k| !k.is_zeroized())
                .unwrap_or(false),
        };
        if !has_slot_key {
            return Err(VoiceError::Unsupported(
                "E2EE key material is missing for ratchet".to_string(),
            ));
        }
        self.current_key_index = target_index;
        self.ratchet_count = self.ratchet_count.saturating_add(1);
        Ok(target_index)
    }

    /// Volatile-zeroizes all loaded keys and resets runtime state to disabled/key_mismatch.
    pub fn clear_and_zeroize(&mut self) {
        if let Some(mut key) = self.shared_key.take() {
            key.zeroize();
        }
        for (_, mut key) in self.participant_keys.drain() {
            key.zeroize();
        }
        self.current_key_index = 0;
        self.epoch = 0;
        self.ratchet_count = 0;
        self.state = if self.config.enabled {
            E2eeRuntimeState::KeyMismatch
        } else {
            E2eeRuntimeState::Disabled
        };
    }

    /// Returns a strictly redacted status snapshot safe for serialization and logs.
    pub fn status(&self) -> E2eeKeyStatus {
        E2eeKeyStatus {
            state: self.state,
            mode: self.config.mode.clone(),
            input_mode: self.config.input_mode,
            key_derivation: self.config.key_derivation,
            key_ring_size: self.config.key_ring_size,
            ratchet_window_size: self.config.ratchet_window_size,
            key_size_bytes: self.config.key_size_bytes,
            key_index: self.current_key_index,
            epoch: self.epoch,
            ratchet_count: self.ratchet_count,
            has_key: self.has_required_key(),
            shared_key_mode: self.config.shared_key_mode,
            ratchet_salt: self.config.ratchet_salt.clone(),
        }
    }
}

/// Sanitized raw WebRTC audio stats record used to aggregate [`RtcStatsSample`]
/// with `rtc.id` deduplication across `room.get_stats()` and `track.get_stats()`.
#[derive(Debug, Clone, PartialEq)]
pub enum AudioRtpStatRecord<'a> {
    InboundAudio {
        id: &'a str,
        bytes_received: u64,
        packets_received: u64,
        packets_lost: i64,
        jitter_secs: f64,
        frames_dropped: u32,
    },
    OutboundAudio {
        id: &'a str,
        bytes_sent: u64,
    },
    RemoteInboundAudio {
        id: &'a str,
        round_trip_time_secs: f64,
    },
    CandidatePairRtt {
        id: &'a str,
        current_round_trip_time_secs: f64,
    },
}

/// Aggregates sanitized audio RTP/RTT records into a single [`RtcStatsSample`],
/// deduplicating any non-empty `id` so overlapping `room.get_stats()` and
/// `track.get_stats()` entries are never double-counted.
pub fn aggregate_audio_qos_sample<'a>(
    records: impl IntoIterator<Item = AudioRtpStatRecord<'a>>,
) -> RtcStatsSample {
    let mut sample = RtcStatsSample::default();
    let mut seen_ids = std::collections::HashSet::<&'a str>::new();

    for record in records {
        let id = match record {
            AudioRtpStatRecord::InboundAudio { id, .. }
            | AudioRtpStatRecord::OutboundAudio { id, .. }
            | AudioRtpStatRecord::RemoteInboundAudio { id, .. }
            | AudioRtpStatRecord::CandidatePairRtt { id, .. } => id,
        };
        if !id.is_empty() && !seen_ids.insert(id) {
            continue;
        }
        match record {
            AudioRtpStatRecord::InboundAudio {
                bytes_received,
                packets_received,
                packets_lost,
                jitter_secs,
                frames_dropped,
                ..
            } => {
                sample.bytes_received = sample.bytes_received.saturating_add(bytes_received);
                sample.packets_received = sample.packets_received.saturating_add(packets_received);
                sample.packets_lost = sample
                    .packets_lost
                    .saturating_add(packets_lost.max(0) as u64);
                if jitter_secs.is_finite() && jitter_secs > sample.max_jitter_secs {
                    sample.max_jitter_secs = jitter_secs;
                }
                sample.frames_lost = sample.frames_lost.saturating_add(u64::from(frames_dropped));
            }
            AudioRtpStatRecord::OutboundAudio { bytes_sent, .. } => {
                sample.bytes_sent = sample.bytes_sent.saturating_add(bytes_sent);
            }
            AudioRtpStatRecord::RemoteInboundAudio {
                round_trip_time_secs,
                ..
            } => {
                if round_trip_time_secs.is_finite() && round_trip_time_secs > sample.rtt_secs {
                    sample.rtt_secs = round_trip_time_secs;
                }
            }
            AudioRtpStatRecord::CandidatePairRtt {
                current_round_trip_time_secs,
                ..
            } => {
                if current_round_trip_time_secs.is_finite()
                    && current_round_trip_time_secs > 0.0
                    && sample.rtt_secs == 0.0
                {
                    sample.rtt_secs = current_round_trip_time_secs;
                }
            }
        }
    }
    sample
}

/// Sanitized raw WebRTC audio stats counters extracted from `room.get_stats()` /
/// `track.get_stats()`. Never stores IP addresses, ICE candidate addresses, or tokens.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct RtcStatsSample {
    pub rtt_secs: f64,
    pub max_jitter_secs: f64,
    pub bytes_received: u64,
    pub bytes_sent: u64,
    pub packets_received: u64,
    pub packets_lost: u64,
    pub frames_lost: u64,
}

/// Computes sanitized [`AudioQoSStats`] from two consecutive [`RtcStatsSample`]s.
/// Safely clamps NaN/Inf/negative deltas and avoids division by zero.
pub fn compute_audio_qos_stats(
    prev: Option<&RtcStatsSample>,
    current: &RtcStatsSample,
    elapsed_secs: f64,
) -> AudioQoSStats {
    let rtt_ms = if current.rtt_secs.is_finite() && current.rtt_secs > 0.0 {
        (current.rtt_secs * 1000.0)
            .round()
            .clamp(0.0, u32::MAX as f64) as u32
    } else {
        0
    };
    let jitter_ms = if current.max_jitter_secs.is_finite() && current.max_jitter_secs > 0.0 {
        (current.max_jitter_secs * 1000.0) as f32
    } else {
        0.0
    };

    let (packet_loss_pct, bitrate_kbps) = match prev {
        Some(p) => {
            let delta_rx_pkts = current.packets_received.saturating_sub(p.packets_received);
            let delta_lost_pkts = current.packets_lost.saturating_sub(p.packets_lost);
            let total_delta_pkts = delta_rx_pkts.saturating_add(delta_lost_pkts);
            let loss_pct = if total_delta_pkts > 0 {
                ((delta_lost_pkts as f64 / total_delta_pkts as f64) * 100.0).clamp(0.0, 100.0)
                    as f32
            } else {
                0.0
            };

            let kbps = if elapsed_secs.is_finite() && elapsed_secs > 0.0 {
                let delta_bytes = current
                    .bytes_received
                    .saturating_sub(p.bytes_received)
                    .saturating_add(current.bytes_sent.saturating_sub(p.bytes_sent));
                let raw_kbps = (delta_bytes as f64 * 8.0 / elapsed_secs) / 1000.0;
                if raw_kbps.is_finite() && raw_kbps >= 0.0 {
                    raw_kbps.round().clamp(0.0, u32::MAX as f64) as u32
                } else {
                    0
                }
            } else {
                0
            };
            (loss_pct, kbps)
        }
        None => {
            let total_pkts = current
                .packets_received
                .saturating_add(current.packets_lost);
            let loss_pct = if total_pkts > 0 {
                ((current.packets_lost as f64 / total_pkts as f64) * 100.0).clamp(0.0, 100.0) as f32
            } else {
                0.0
            };
            (loss_pct, 0)
        }
    };

    AudioQoSStats {
        rtt_ms,
        jitter_ms,
        packet_loss_pct,
        bitrate_kbps,
        frames_lost: current.frames_lost,
    }
}

/// Maps [`ChannelSwitchError`] to a custom LiveKit RPC application error code
/// strictly outside LiveKit's reserved `1001..=1999` range so errors are never
/// collapsed into `1500` (`ApplicationError`).
pub fn channel_switch_rpc_error_code(err: &ChannelSwitchError) -> u32 {
    match err {
        ChannelSwitchError::InvalidPayload => 4001,
        ChannelSwitchError::MissingRequiredField(_) => 4002,
        ChannelSwitchError::UntrustedCaller => 4003,
        ChannelSwitchError::SourceRoomMismatch => 4004,
        ChannelSwitchError::InvalidUrl => 4005,
        ChannelSwitchError::UntrustedOrigin => 4006,
        ChannelSwitchError::InvalidTimestamp => 4007,
        ChannelSwitchError::Expired => 4008,
        ChannelSwitchError::TtlTooLong => 4009,
        ChannelSwitchError::DuplicateRequest => 4010,
    }
}

/// Bounded queue holding validated inbound `mumbo.channel.switch` commands until
/// polled by the host client. Zeroizes all embedded JWTs on pop, clear, or [`Drop`].
pub struct ChannelSwitchInbox {
    max_items: usize,
    queue: std::collections::VecDeque<ChannelSwitchPayload>,
}

impl Default for ChannelSwitchInbox {
    fn default() -> Self {
        Self::new(16)
    }
}

impl Drop for ChannelSwitchInbox {
    fn drop(&mut self) {
        self.clear();
    }
}

impl ChannelSwitchInbox {
    pub fn new(max_items: usize) -> Self {
        Self {
            max_items: max_items.max(1),
            queue: std::collections::VecDeque::new(),
        }
    }

    pub fn push(&mut self, payload: ChannelSwitchPayload) {
        while self.queue.len() >= self.max_items {
            if let Some(mut dropped) = self.queue.pop_front() {
                zeroize_string(&mut dropped.token);
            }
        }
        self.queue.push_back(payload);
    }

    pub fn pop(&mut self) -> Option<ChannelSwitchPayload> {
        self.queue.pop_front()
    }

    pub fn len(&self) -> usize {
        self.queue.len()
    }

    pub fn is_empty(&self) -> bool {
        self.queue.is_empty()
    }

    pub fn clear(&mut self) {
        while let Some(mut item) = self.queue.pop_front() {
            zeroize_string(&mut item.token);
        }
    }
}

/// Default timeout in milliseconds after which a PCM meter with no incoming
/// frames (e.g., DTX silence) decays to `0.0` / not speaking.
pub const DEFAULT_PCM_STALE_TIMEOUT_MS: u64 = 500;

/// Computes the normalized peak amplitude in `[0.0, 1.0]` for a slice of PCM16
/// samples without allocating on the heap.
pub fn compute_peak_level_i16(samples: &[i16]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let max_abs = samples
        .iter()
        .map(|&s| i32::from(s).unsigned_abs())
        .max()
        .unwrap_or(0);
    ((max_abs as f32) / 32_768.0).clamp(0.0, 1.0)
}

/// Real-time normalized PCM16 audio level breakdown (`[0.0, 1.0]`).
#[derive(Debug, Clone, Copy, PartialEq, Default, Serialize, Deserialize)]
pub struct PcmAudioLevel {
    /// Normalized root-mean-square energy in `[0.0, 1.0]`.
    pub rms: f32,
    /// Normalized peak amplitude in `[0.0, 1.0]`.
    pub peak: f32,
    /// Combined normalized meter level in `[0.0, 1.0]`.
    pub level: f32,
}

/// Computes normalized RMS, peak, and combined meter level in `[0.0, 1.0]`
/// from PCM16 samples with zero heap allocations.
pub fn compute_pcm_audio_level_i16(samples: &[i16]) -> PcmAudioLevel {
    if samples.is_empty() {
        return PcmAudioLevel::default();
    }
    let rms = compute_rms_level_i16(samples);
    let peak = compute_peak_level_i16(samples);
    let level = rms.max(peak * 0.35).clamp(0.0, 1.0);
    PcmAudioLevel { rms, peak, level }
}

/// Configuration for [`PcmSpeakingMeter`] fast attack/release speaking
/// detection and visual level smoothing.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct PcmSpeakingMeterConfig {
    /// Combined level threshold at or above which attack frames accumulate.
    pub attack_threshold: f32,
    /// Combined level threshold below which release hold begins.
    pub release_threshold: f32,
    /// Consecutive frames at or above `attack_threshold` required to enter speaking.
    pub attack_frames: u32,
    /// Hold duration in milliseconds before `is_speaking` drops to `false`.
    pub release_hold_ms: f64,
    /// Exponential smoothing factor for rising levels in `(0.0, 1.0]`.
    pub level_attack_alpha: f32,
    /// Exponential smoothing factor for falling levels in `(0.0, 1.0]`.
    pub level_release_alpha: f32,
    /// Milliseconds without PCM frames before an [`AtomicAudioMeter`] decays to silent.
    pub stale_timeout_ms: u64,
}

impl Default for PcmSpeakingMeterConfig {
    fn default() -> Self {
        Self {
            attack_threshold: 0.04,
            release_threshold: 0.02,
            attack_frames: 2,
            release_hold_ms: 250.0,
            level_attack_alpha: 0.65,
            level_release_alpha: 0.25,
            stale_timeout_ms: DEFAULT_PCM_STALE_TIMEOUT_MS,
        }
    }
}

impl PcmSpeakingMeterConfig {
    /// Returns a sanitized copy with clamped thresholds and finite smoothing factors.
    pub fn sanitized(&self) -> Self {
        let vad = VadConfig::new(
            self.release_threshold,
            self.attack_threshold,
            self.release_hold_ms,
            self.attack_frames,
        );
        let attack_alpha = if self.level_attack_alpha.is_finite() {
            self.level_attack_alpha.clamp(0.05, 1.0)
        } else {
            0.65
        };
        let release_alpha = if self.level_release_alpha.is_finite() {
            self.level_release_alpha.clamp(0.05, 1.0)
        } else {
            0.25
        };
        Self {
            attack_threshold: vad.upper_threshold,
            release_threshold: vad.lower_threshold,
            attack_frames: vad.min_attack_frames,
            release_hold_ms: vad.hold_duration_ms,
            level_attack_alpha: attack_alpha,
            level_release_alpha: release_alpha,
            stale_timeout_ms: self.stale_timeout_ms.max(50),
        }
    }
}

/// Zero-allocation-per-frame PCM level smoother and fast attack/release
/// speaking detector owned by an audio capture or playback task.
#[derive(Debug, Clone, PartialEq)]
pub struct PcmSpeakingMeter {
    config: PcmSpeakingMeterConfig,
    vad_gate: VadGate,
    smoothed_level: f32,
}

impl Default for PcmSpeakingMeter {
    fn default() -> Self {
        Self::new(PcmSpeakingMeterConfig::default())
    }
}

impl PcmSpeakingMeter {
    pub fn new(config: PcmSpeakingMeterConfig) -> Self {
        let cfg = config.sanitized();
        let vad_cfg = VadConfig::new(
            cfg.release_threshold,
            cfg.attack_threshold,
            cfg.release_hold_ms,
            cfg.attack_frames,
        );
        Self {
            config: cfg,
            vad_gate: VadGate::new(vad_cfg),
            smoothed_level: 0.0,
        }
    }

    pub fn config(&self) -> PcmSpeakingMeterConfig {
        self.config
    }

    pub fn level(&self) -> f32 {
        self.smoothed_level
    }

    pub fn is_speaking(&self) -> bool {
        self.vad_gate.is_open()
    }

    pub fn reset(&mut self) {
        self.smoothed_level = 0.0;
        self.vad_gate.reset();
    }

    /// Processes a PCM16 frame in-place with zero allocations and returns
    /// `(smoothed_level, is_speaking)`.
    pub fn process_pcm_i16(&mut self, samples: &[i16], delta_ms: f64) -> (f32, bool) {
        let pcm = compute_pcm_audio_level_i16(samples);
        self.update_level(pcm.level, delta_ms)
    }

    /// Advances the level envelope and speaking hysteresis from a precomputed
    /// normalized level in `[0.0, 1.0]`.
    pub fn update_level(&mut self, raw_level: f32, delta_ms: f64) -> (f32, bool) {
        let sanitized = sanitize_audio_level(raw_level);
        let alpha = if sanitized >= self.smoothed_level {
            self.config.level_attack_alpha
        } else {
            self.config.level_release_alpha
        };
        let next =
            (self.smoothed_level + alpha * (sanitized - self.smoothed_level)).clamp(0.0, 1.0);
        self.smoothed_level = if next < 0.001 && sanitized == 0.0 {
            0.0
        } else {
            next
        };
        let speaking = self.vad_gate.update(sanitized, delta_ms);
        (self.smoothed_level, speaking)
    }
}

/// Lock-free atomic bridge storing the latest PCM-derived `(audio_level, is_speaking)`
/// written on real-time audio tasks and read by state snapshot pollers.
#[derive(Debug, Default)]
pub struct AtomicAudioMeter {
    level_bits: AtomicU32,
    is_speaking: AtomicBool,
    has_pcm_samples: AtomicBool,
    last_update_ms: AtomicU64,
}

impl AtomicAudioMeter {
    pub fn new() -> Self {
        Self::default()
    }

    /// Publishes a new PCM-derived level and speaking state without locking or allocating.
    pub fn store(&self, level: f32, is_speaking: bool, now_ms: u64) {
        let clamped = sanitize_audio_level(level);
        self.level_bits.store(clamped.to_bits(), Ordering::Release);
        self.is_speaking.store(is_speaking, Ordering::Release);
        self.last_update_ms.store(now_ms, Ordering::Release);
        self.has_pcm_samples.store(true, Ordering::Release);
    }

    /// Zeroes level and speaking state (e.g., on mute or deafen) while keeping
    /// the meter slot alive.
    pub fn reset_level(&self) {
        self.level_bits.store(0.0_f32.to_bits(), Ordering::Release);
        self.is_speaking.store(false, Ordering::Release);
    }

    /// Clears all state including PCM presence (e.g., on disconnect).
    pub fn clear(&self) {
        self.level_bits.store(0.0_f32.to_bits(), Ordering::Release);
        self.is_speaking.store(false, Ordering::Release);
        self.last_update_ms.store(0, Ordering::Release);
        self.has_pcm_samples.store(false, Ordering::Release);
    }

    /// Reads the latest PCM-derived `(audio_level, is_speaking)` snapshot.
    ///
    /// Returns `None` if no PCM samples have been observed yet (signaling the
    /// caller to fall back to `ActiveSpeakersChanged`). Returns `Some((0.0, false))`
    /// if PCM frames stopped arriving for longer than `stale_timeout_ms`.
    pub fn snapshot(&self, now_ms: u64, stale_timeout_ms: u64) -> Option<(f32, bool)> {
        if !self.has_pcm_samples.load(Ordering::Acquire) {
            return None;
        }
        let last_ms = self.last_update_ms.load(Ordering::Acquire);
        if now_ms.saturating_sub(last_ms) > stale_timeout_ms {
            return Some((0.0, false));
        }
        let level = sanitize_audio_level(f32::from_bits(self.level_bits.load(Ordering::Acquire)));
        let speaking = self.is_speaking.load(Ordering::Acquire);
        Some((level, speaking))
    }
}

/// Sanitizes an audio level to `[0.0, 1.0]`, mapping non-finite values to `0.0`.
pub fn sanitize_audio_level(value: f32) -> f32 {
    if !value.is_finite() {
        return 0.0;
    }
    value.clamp(0.0, 1.0)
}

/// Fuses PCM-derived `(audio_level, is_speaking)` with `ActiveSpeakersChanged`
/// fallback while strictly enforcing mute/deafen zeroing invariants.
pub fn fuse_audio_level_and_speaking(
    pcm_sample: Option<(f32, bool)>,
    fallback_level: f32,
    fallback_speaking: bool,
    is_muted: bool,
    is_deafened: bool,
) -> (f32, bool) {
    if is_muted || is_deafened {
        return (0.0, false);
    }
    match pcm_sample {
        Some((level, speaking)) => (sanitize_audio_level(level), speaking),
        None => (sanitize_audio_level(fallback_level), fallback_speaking),
    }
}

/// Local audio transmission mode for microphone gating.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TransmitMode {
    #[default]
    Vad,
    Ptt,
}

/// Zero-allocation-per-frame local capture gate combining [`VadGate`], PTT
/// state, and the `deafened => muted` safety invariant.
#[derive(Debug, Clone, PartialEq)]
pub struct AudioTransmitGate {
    vad_gate: VadGate,
    mode: TransmitMode,
    ptt_active: bool,
    muted: bool,
    deafened: bool,
}

impl Default for AudioTransmitGate {
    fn default() -> Self {
        Self::new(VadConfig::default())
    }
}

impl AudioTransmitGate {
    /// Creates a new capture gate with the given sanitized [`VadConfig`].
    pub fn new(vad_config: VadConfig) -> Self {
        Self {
            vad_gate: VadGate::new(vad_config),
            mode: TransmitMode::Vad,
            ptt_active: false,
            muted: false,
            deafened: false,
        }
    }

    pub fn vad_config(&self) -> VadConfig {
        self.vad_gate.configuration()
    }

    pub fn vad_state(&self) -> VadGateState {
        self.vad_gate.state()
    }

    pub fn mode(&self) -> TransmitMode {
        self.mode
    }

    pub fn is_ptt_active(&self) -> bool {
        self.ptt_active
    }

    pub fn is_muted(&self) -> bool {
        self.muted
    }

    pub fn is_deafened(&self) -> bool {
        self.deafened
    }

    /// Updates the dual-threshold VAD configuration while keeping invariants valid.
    pub fn set_vad_config(&mut self, config: VadConfig) {
        self.vad_gate.update_configuration(config);
    }

    /// Switches between VAD and PTT modes, clearing any latched PTT state.
    pub fn set_mode(&mut self, mode: TransmitMode) {
        if self.mode != mode {
            self.mode = mode;
            self.ptt_active = false;
            self.vad_gate.reset();
        }
    }

    /// Updates PTT trigger state. Ignored when muted or deafened.
    pub fn set_ptt_active(&mut self, active: bool) {
        if self.deafened || self.muted {
            self.ptt_active = false;
        } else {
            self.ptt_active = active;
        }
    }

    /// Updates local mute state. Muting clears PTT and resets the VAD gate.
    pub fn set_muted(&mut self, muted: bool) {
        self.muted = muted;
        if muted {
            self.ptt_active = false;
            self.vad_gate.reset();
        }
    }

    /// Updates local deafen state, enforcing `deafened => muted`.
    pub fn set_deafened(&mut self, deafened: bool) {
        self.deafened = deafened;
        if deafened {
            self.muted = true;
            self.ptt_active = false;
            self.vad_gate.reset();
        }
    }

    /// Synchronizes mute/deafen flags with zero allocation, enforcing `deafened => muted`.
    pub fn sync_flags(&mut self, muted: bool, deafened: bool) {
        self.deafened = deafened;
        self.muted = muted || deafened;
        if self.muted {
            self.ptt_active = false;
            self.vad_gate.reset();
        }
    }

    /// Synchronizes mute/deafen flags from [`VoiceMediaOptions`].
    pub fn sync_options(&mut self, options: &VoiceMediaOptions) {
        self.sync_flags(options.muted, options.deafened);
    }

    /// Clears transient session state on disconnect while preserving `vad_config`.
    pub fn reset_session(&mut self) {
        self.ptt_active = false;
        self.vad_gate.reset();
    }

    /// Evaluates whether the current audio frame should be transmitted.
    ///
    /// Invariants:
    /// - `deafened || muted` unconditionally returns `false`.
    /// - In [`TransmitMode::Ptt`], transmission requires `ptt_active`.
    /// - In [`TransmitMode::Vad`], transmission follows [`VadGate::update`].
    pub fn evaluate_frame(&mut self, level: f32, delta_ms: f64) -> bool {
        if self.deafened || self.muted {
            self.vad_gate.reset();
            return false;
        }
        match self.mode {
            TransmitMode::Ptt => self.ptt_active,
            TransmitMode::Vad => self.vad_gate.update(level, delta_ms),
        }
    }

    /// Gates a PCM16 capture frame strictly in place with zero heap allocation.
    ///
    /// Leaves `samples` intact (passthrough) when transmitting, or fills the
    /// slice with zeroes (silence) when gated closed.
    pub fn process_pcm_frame_in_place(&mut self, samples: &mut [i16], delta_ms: f64) -> bool {
        let level = if self.deafened || self.muted || self.mode == TransmitMode::Ptt {
            0.0
        } else {
            compute_rms_level_i16(samples)
        };
        let transmit = self.evaluate_frame(level, delta_ms);
        if !transmit {
            samples.fill(0);
        }
        transmit
    }
}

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
    #[serde(default)]
    pub e2ee_config: Option<E2eeConfig>,
    #[serde(default)]
    pub audio_profile: AudioProfile,
    #[serde(default)]
    pub audio_preset: Option<AudioProfilePreset>,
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
            e2ee_config: None,
            audio_profile: AudioProfile::Voice,
            audio_preset: None,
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

    /// Returns the latest normalized local microphone audio level in `[0.0, 1.0]`.
    fn local_audio_level(&self) -> f32 {
        0.0
    }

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
    local_audio_level: f32,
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
            local_audio_level: 0.0,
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

    /// Updates the simulated local microphone audio level, respecting
    /// disconnected/muted/deafened zeroing invariants.
    pub fn set_local_audio_level(&mut self, level: f32) {
        let effective = if matches!(self.state, VoiceConnectionState::Connected)
            && !self.options.muted
            && !self.options.deafened
        {
            sanitize_audio_level(level)
        } else {
            0.0
        };
        self.local_audio_level = effective;
        if let Some(join) = &self.active_join {
            if let Some(local) = self
                .participants
                .iter_mut()
                .find(|p| p.identity == join.identity)
            {
                local.audio_level = effective;
            }
        }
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
        if self.options.muted || self.options.deafened {
            self.local_audio_level = 0.0;
        }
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
            if self.options.muted || self.options.deafened {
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
        self.local_audio_level = 0.0;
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

    fn local_audio_level(&self) -> f32 {
        if matches!(self.state, VoiceConnectionState::Connected)
            && !self.options.muted
            && !self.options.deafened
        {
            self.local_audio_level
        } else {
            0.0
        }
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
        self.local_audio_level = 0.0;
        Ok(())
    }
}

pub mod ffi;

/// Optional LiveKit adapter boundary compiled only when `--features livekit` is
/// enabled. Keeps default desktop CI builds free of WebRTC/native dependencies.
#[cfg(feature = "livekit")]
pub mod livekit_adapter;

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

    #[test]
    fn audio_transmit_gate_in_place_vad_ptt_and_deafen_implies_muted() {
        let mut gate = AudioTransmitGate::new(VadConfig::new(0.10, 0.25, 100.0, 2));

        // Silent frame is zeroed in place.
        let mut silent = [500_i16; 160];
        assert!(!gate.process_pcm_frame_in_place(&mut silent, 20.0));
        assert!(silent.iter().all(|&s| s == 0));

        // First loud frame attacks (still gated closed and zeroed).
        let mut loud1 = [16_384_i16; 160];
        assert!(!gate.process_pcm_frame_in_place(&mut loud1, 20.0));
        assert_eq!(
            gate.vad_state(),
            VadGateState::Attacking {
                consecutive_frames: 1
            }
        );
        assert!(loud1.iter().all(|&s| s == 0));

        // Second loud frame opens gate and passes audio through unchanged.
        let mut loud2 = [16_384_i16; 160];
        assert!(gate.process_pcm_frame_in_place(&mut loud2, 20.0));
        assert_eq!(gate.vad_state(), VadGateState::Speaking);
        assert!(loud2.iter().all(|&s| s == 16_384));

        // Low frame enters Hold and still passes through.
        let mut quiet_hold = [1_000_i16; 160];
        assert!(gate.process_pcm_frame_in_place(&mut quiet_hold, 40.0));
        assert_eq!(gate.vad_state(), VadGateState::Hold { elapsed_ms: 40.0 });
        assert!(quiet_hold.iter().all(|&s| s == 1_000));

        // Deafen implies muted, resets VAD gate, and zeroes frame immediately.
        gate.set_deafened(true);
        assert!(gate.is_deafened());
        assert!(gate.is_muted());
        assert_eq!(gate.vad_state(), VadGateState::Silent);
        let mut deaf_frame = [20_000_i16; 160];
        assert!(!gate.process_pcm_frame_in_place(&mut deaf_frame, 20.0));
        assert!(deaf_frame.iter().all(|&s| s == 0));

        // Undeafening preserves muted until explicitly unmuted.
        gate.set_deafened(false);
        assert!(!gate.is_deafened());
        assert!(gate.is_muted());

        // PTT mode passes audio only when unmuted, undeafened, and active.
        gate.set_mode(TransmitMode::Ptt);
        gate.set_ptt_active(true);
        assert!(!gate.is_ptt_active());
        gate.set_muted(false);
        gate.set_ptt_active(true);
        let mut ptt_frame = [1_234_i16; 160];
        assert!(gate.process_pcm_frame_in_place(&mut ptt_frame, 20.0));
        assert!(ptt_frame.iter().all(|&s| s == 1_234));

        gate.set_ptt_active(false);
        let mut ptt_off = [1_234_i16; 160];
        assert!(!gate.process_pcm_frame_in_place(&mut ptt_off, 20.0));
        assert!(ptt_off.iter().all(|&s| s == 0));
    }

    #[test]
    fn audio_profile_presets_match_server_and_apple_mapper() {
        assert_eq!(AudioProfile::parse("").unwrap(), AudioProfile::Voice);
        assert_eq!(
            AudioProfile::parse("low_bandwidth").unwrap(),
            AudioProfile::LowBandwidth
        );
        assert_eq!(
            AudioProfile::parse("music_hifi").unwrap(),
            AudioProfile::MusicHiFi
        );
        assert!(AudioProfile::parse("ultra_hifi").is_err());

        let voice = AudioPublishParams::from_profile(AudioProfile::Voice);
        assert_eq!(voice.max_bitrate_bps, 32_000);
        assert_eq!(voice.channels, 1);
        assert!(voice.dtx);
        assert!(voice.red);
        assert!(voice.in_band_fec);
        assert_eq!(voice.sample_rate_hz, 48_000);

        let low = AudioPublishParams::from_profile(AudioProfile::LowBandwidth);
        assert_eq!(low.max_bitrate_bps, 12_000);
        assert_eq!(low.channels, 1);
        assert!(low.dtx);
        assert!(low.red);

        assert_eq!(
            serde_json::to_string(&AudioProfile::MusicHiFi).unwrap(),
            "\"music_hifi\""
        );
        assert_eq!(
            serde_json::from_str::<AudioProfile>("\"music_hifi\"").unwrap(),
            AudioProfile::MusicHiFi
        );
        let music_preset = AudioProfile::MusicHiFi.preset();
        assert!(music_preset.disable_dtx());
        assert!(!music_preset.recommended_aec);
        assert!(!music_preset.recommended_ns);
        assert!(!music_preset.recommended_agc);
        assert_eq!(music_preset.noise_cancellation_mode, "none");

        let music = AudioPublishParams::from_preset(&music_preset);
        assert_eq!(music.max_bitrate_bps, 256_000);
        assert_eq!(music.channels, 2);
        assert!(!music.dtx);
        assert!(music.red);

        // Bitrate clamping to [12_000, 510_000].
        let mut custom = AudioProfile::Voice.preset();
        custom.max_bitrate_bps = 1_000_000;
        assert_eq!(
            AudioPublishParams::from_preset(&custom).max_bitrate_bps,
            MAX_OPUS_BITRATE_BPS
        );
        custom.max_bitrate_bps = 1_000;
        assert_eq!(
            AudioPublishParams::from_preset(&custom).max_bitrate_bps,
            MIN_OPUS_BITRATE_BPS
        );
    }

    #[test]
    fn e2ee_cross_sdk_kdf_vectors_validation_and_zeroization() {
        // Cross-SDK defaults aligned with livekit-rs, Apple MumboE2EEConfiguration, and Web.
        let shared_cfg = E2eeConfig::for_mode("sframe_shared_key").unwrap();
        assert!(shared_cfg.enabled);
        assert_eq!(shared_cfg.input_mode, E2eeKeyInputMode::Passphrase);
        assert_eq!(shared_cfg.key_derivation, E2eeKeyDerivation::Pbkdf2);
        assert_eq!(shared_cfg.ratchet_salt, "LKFrameEncryptionKey");
        assert_eq!(shared_cfg.ratchet_window_size, 0);
        assert_eq!(shared_cfg.key_ring_size, 16);
        assert_eq!(shared_cfg.key_size_bytes, 32);
        assert_eq!(shared_cfg.failure_tolerance, -1);
        assert!(shared_cfg.validate().is_ok());

        let ratchet_cfg = E2eeConfig::for_mode("sframe_ratchet").unwrap();
        assert!(ratchet_cfg.enabled);
        assert_eq!(ratchet_cfg.input_mode, E2eeKeyInputMode::RawBytes);
        assert_eq!(ratchet_cfg.key_derivation, E2eeKeyDerivation::Hkdf);
        assert_eq!(ratchet_cfg.ratchet_salt, "LKFrameEncryptionKey");
        assert_eq!(ratchet_cfg.ratchet_window_size, 16);
        assert_eq!(ratchet_cfg.key_ring_size, 16);
        assert_eq!(ratchet_cfg.key_size_bytes, 32);
        assert_eq!(ratchet_cfg.failure_tolerance, -1);
        assert!(ratchet_cfg.validate().is_ok());

        // Cross-SDK PBKDF2 vs HKDF mismatch MUST fail closed.
        let mut mismatch = shared_cfg.clone();
        mismatch.key_derivation = E2eeKeyDerivation::Hkdf;
        assert!(mismatch.validate().is_err());

        let mut mismatch_raw = ratchet_cfg.clone();
        mismatch_raw.key_derivation = E2eeKeyDerivation::Pbkdf2;
        assert!(mismatch_raw.validate().is_err());

        // Invalid mode / empty salt / bad ring size / bad key size fail closed.
        assert!(E2eeConfig::for_mode("plaintext_fallback").is_err());
        let opts_missing_mode = VoiceMediaOptions {
            e2ee_enabled: true,
            e2ee_mode: "none".to_string(),
            ..VoiceMediaOptions::default()
        };
        assert!(E2eeConfig::from_media_options(&opts_missing_mode).is_err());

        let mut bad_ring = ratchet_cfg.clone();
        bad_ring.key_ring_size = 257;
        assert!(bad_ring.validate().is_err());
        bad_ring.key_ring_size = 0;
        assert!(bad_ring.validate().is_err());

        let mut bad_size = ratchet_cfg.clone();
        bad_size.key_size_bytes = 24;
        assert!(bad_size.validate().is_err());

        let mut bad_salt = ratchet_cfg.clone();
        bad_salt.ratchet_salt = "   ".to_string();
        assert!(bad_salt.validate().is_err());

        // Lifecycle: set, rotate, ratchet, redaction, and zeroization.
        let mut ctrl = E2eeSessionController::new();
        ctrl.configure(ratchet_cfg).unwrap();
        assert_eq!(ctrl.status().state, E2eeRuntimeState::KeyMismatch);
        assert!(!ctrl.has_required_key());

        // Wrong KDF input mode rejected fail-closed.
        assert!(ctrl
            .set_key(
                None,
                0,
                b"super-secret-passphrase".to_vec(),
                E2eeKeyInputMode::Passphrase
            )
            .is_err());

        // Too-short raw key rejected fail-closed.
        assert!(ctrl
            .set_key(None, 0, vec![0xAB; 16], E2eeKeyInputMode::RawBytes)
            .is_err());

        let sentinel = vec![0x5A; 32];
        ctrl.set_key(None, 2, sentinel.clone(), E2eeKeyInputMode::RawBytes)
            .unwrap();
        assert_eq!(ctrl.status().state, E2eeRuntimeState::Active);
        assert!(ctrl.has_required_key());
        assert_eq!(ctrl.current_key_index(), 2);

        // Debug & JSON status must never leak key bytes.
        let debug_str = format!("{:?}", ctrl.shared_key().unwrap());
        assert!(debug_str.contains("<redacted>"));
        assert!(!debug_str.contains("90, 90"));
        let status_json = serde_json::to_string(&ctrl.status()).unwrap();
        assert!(!status_json.contains("90"));
        assert!(!status_json.contains("5a5a"));

        // Rotate advances index & epoch.
        let next_idx = ctrl
            .rotate_key(None, None, vec![0xC3; 32], E2eeKeyInputMode::RawBytes)
            .unwrap();
        assert_eq!(next_idx, 3);
        assert_eq!(ctrl.status().epoch, 1);

        // Ratchet increments counter.
        assert_eq!(ctrl.record_ratchet(None, None).unwrap(), 3);
        assert_eq!(ctrl.status().ratchet_count, 1);

        // Clear zeroizes key material.
        ctrl.clear_and_zeroize();
        assert!(!ctrl.has_required_key());
        assert_eq!(ctrl.status().state, E2eeRuntimeState::KeyMismatch);
        assert_eq!(ctrl.status().epoch, 0);
        assert_eq!(ctrl.status().ratchet_count, 0);
    }

    #[test]
    fn e2ee_preloaded_keys_are_validated_fail_closed_on_configure() {
        // Pre-loaded Passphrase (PBKDF2) must be rejected when configuring sframe_ratchet (HKDF).
        let mut ctrl = E2eeSessionController::new();
        ctrl.set_key(
            None,
            0,
            b"valid-passphrase-value".to_vec(),
            E2eeKeyInputMode::Passphrase,
        )
        .unwrap();
        let ratchet_cfg = E2eeConfig::for_mode("sframe_ratchet").unwrap();
        assert!(ctrl.configure(ratchet_cfg).is_err());
        assert!(!ctrl.config().enabled);
        assert_eq!(ctrl.status().state, E2eeRuntimeState::Disabled);

        // Pre-loaded RawBytes (HKDF) must be rejected when configuring sframe_shared_key (PBKDF2).
        let mut ctrl2 = E2eeSessionController::new();
        ctrl2
            .set_key(None, 0, vec![0x11; 32], E2eeKeyInputMode::RawBytes)
            .unwrap();
        let shared_cfg = E2eeConfig::for_mode("sframe_shared_key").unwrap();
        assert!(ctrl2.configure(shared_cfg).is_err());
        assert!(!ctrl2.config().enabled);

        // Pre-loaded 16B RawBytes passes AES-128 config but fails closed on AES-256 config.
        let mut ctrl3 = E2eeSessionController::new();
        ctrl3
            .set_key(None, 0, vec![0x22; 16], E2eeKeyInputMode::RawBytes)
            .unwrap();
        let aes256_cfg = E2eeConfig::for_mode("sframe_ratchet").unwrap();
        assert!(ctrl3.configure(aes256_cfg.clone()).is_err());
        assert!(!ctrl3.config().enabled);

        let mut aes128_cfg = aes256_cfg;
        aes128_cfg.key_size_bytes = E2EE_KEY_SIZE_128_BYTES;
        assert!(ctrl3.configure(aes128_cfg).is_ok());
        assert_eq!(ctrl3.status().state, E2eeRuntimeState::Active);

        // Pre-loaded key index outside configured ring size fails closed.
        let mut ctrl4 = E2eeSessionController::new();
        ctrl4
            .set_key(None, 20, vec![0x33; 32], E2eeKeyInputMode::RawBytes)
            .unwrap();
        assert!(ctrl4
            .configure(E2eeConfig::for_mode("sframe_ratchet").unwrap())
            .is_err());
        assert!(!ctrl4.config().enabled);
    }

    #[test]
    fn aggregate_audio_qos_sample_deduplicates_overlapping_track_and_room_stats() {
        let records = [
            AudioRtpStatRecord::OutboundAudio {
                id: "OT1",
                bytes_sent: 10_000,
            },
            // Duplicate OutboundAudio from local_audio_track.get_stats() must NOT double count.
            AudioRtpStatRecord::OutboundAudio {
                id: "OT1",
                bytes_sent: 10_000,
            },
            AudioRtpStatRecord::InboundAudio {
                id: "IT1",
                bytes_received: 5_000,
                packets_received: 100,
                packets_lost: 2,
                jitter_secs: 0.005,
                frames_dropped: 1,
            },
            // Duplicate InboundAudio ignored.
            AudioRtpStatRecord::InboundAudio {
                id: "IT1",
                bytes_received: 5_000,
                packets_received: 100,
                packets_lost: 2,
                jitter_secs: 0.005,
                frames_dropped: 1,
            },
            // Distinct outbound track ID still sums.
            AudioRtpStatRecord::OutboundAudio {
                id: "OT2",
                bytes_sent: 2_000,
            },
            AudioRtpStatRecord::CandidatePairRtt {
                id: "CP1",
                current_round_trip_time_secs: 0.025,
            },
        ];
        let sample = aggregate_audio_qos_sample(records);
        assert_eq!(sample.bytes_sent, 12_000);
        assert_eq!(sample.bytes_received, 5_000);
        assert_eq!(sample.packets_received, 100);
        assert_eq!(sample.packets_lost, 2);
        assert_eq!(sample.frames_lost, 1);
        assert!((sample.rtt_secs - 0.025).abs() < 1e-6);

        let prev = RtcStatsSample::default();
        let qos = compute_audio_qos_stats(Some(&prev), &sample, 2.0);
        // (12_000 + 5_000) * 8 / 2 / 1000 = 68 kbps (not doubled to 128 kbps).
        assert_eq!(qos.bitrate_kbps, 68);
    }

    #[test]
    fn rtc_stats_qos_computation_deltas_and_clamping() {
        let s1 = RtcStatsSample {
            rtt_secs: 0.042,
            max_jitter_secs: 0.008,
            bytes_received: 10_000,
            bytes_sent: 5_000,
            packets_received: 100,
            packets_lost: 5,
            frames_lost: 2,
        };
        let first = compute_audio_qos_stats(None, &s1, 0.0);
        assert_eq!(first.rtt_ms, 42);
        assert!((first.jitter_ms - 8.0).abs() < 1e-4);
        assert!((first.packet_loss_pct - (5.0 / 105.0 * 100.0)).abs() < 1e-3);
        assert_eq!(first.bitrate_kbps, 0);
        assert_eq!(first.frames_lost, 2);

        let s2 = RtcStatsSample {
            rtt_secs: 0.030,
            max_jitter_secs: 0.004,
            bytes_received: 20_000,
            bytes_sent: 10_000,
            packets_received: 190,
            packets_lost: 15,
            frames_lost: 4,
        };
        // Delta bytes = 15_000 bytes over 2s = 60 kbps. Delta loss = 10 / 100 = 10%.
        let second = compute_audio_qos_stats(Some(&s1), &s2, 2.0);
        assert_eq!(second.rtt_ms, 30);
        assert!((second.jitter_ms - 4.0).abs() < 1e-4);
        assert!((second.packet_loss_pct - 10.0).abs() < 1e-3);
        assert_eq!(second.bitrate_kbps, 60);
        assert_eq!(second.frames_lost, 4);

        // Non-finite values and zero elapsed time clamp safely.
        let bad = RtcStatsSample {
            rtt_secs: f64::NAN,
            max_jitter_secs: f64::INFINITY,
            bytes_received: 500,
            bytes_sent: 0,
            packets_received: 0,
            packets_lost: 0,
            frames_lost: 4,
        };
        let clamped = compute_audio_qos_stats(Some(&s2), &bad, 0.0);
        assert_eq!(clamped.rtt_ms, 0);
        assert_eq!(clamped.jitter_ms, 0.0);
        assert_eq!(clamped.packet_loss_pct, 0.0);
        assert_eq!(clamped.bitrate_kbps, 0);
    }

    #[test]
    fn channel_switch_error_codes_avoid_reserved_range_and_inbox_bounds() {
        let errs = [
            ChannelSwitchError::InvalidPayload,
            ChannelSwitchError::MissingRequiredField("url"),
            ChannelSwitchError::UntrustedCaller,
            ChannelSwitchError::SourceRoomMismatch,
            ChannelSwitchError::InvalidUrl,
            ChannelSwitchError::UntrustedOrigin,
            ChannelSwitchError::InvalidTimestamp,
            ChannelSwitchError::Expired,
            ChannelSwitchError::TtlTooLong,
            ChannelSwitchError::DuplicateRequest,
        ];
        for err in &errs {
            let code = channel_switch_rpc_error_code(err);
            assert!(
                !(1001..=1999).contains(&code),
                "custom RPC error code {code} must not collide with reserved 1001..=1999"
            );
        }

        let mut inbox = ChannelSwitchInbox::new(2);
        for i in 0..3 {
            inbox.push(ChannelSwitchPayload {
                request_id: format!("req-{i}"),
                source_room: "room-a".to_string(),
                target_channel_id: "ch-b".to_string(),
                target_room_name: "room-b".to_string(),
                url: "wss://livekit.example.com".to_string(),
                token: format!("secret-jwt-{i}"),
                reason: None,
                issued_at: "2026-12-24T19:00:00Z".to_string(),
                expires_at: "2026-12-24T19:00:45Z".to_string(),
            });
        }
        assert_eq!(inbox.len(), 2);
        assert_eq!(inbox.pop().unwrap().request_id, "req-1");
        inbox.clear();
        assert!(inbox.is_empty());
    }

    #[test]
    fn pcm_audio_level_rms_peak_and_edge_cases() {
        assert_eq!(compute_peak_level_i16(&[]), 0.0);
        assert_eq!(compute_pcm_audio_level_i16(&[]), PcmAudioLevel::default());

        let silence = [0_i16; 320];
        let silent_lvl = compute_pcm_audio_level_i16(&silence);
        assert_eq!(silent_lvl.rms, 0.0);
        assert_eq!(silent_lvl.peak, 0.0);
        assert_eq!(silent_lvl.level, 0.0);

        // Handles i16::MIN without overflow.
        let full_neg = [i16::MIN; 160];
        let full_lvl = compute_pcm_audio_level_i16(&full_neg);
        assert!((full_lvl.rms - 1.0).abs() < 1e-5);
        assert!((full_lvl.peak - 1.0).abs() < 1e-5);
        assert!((full_lvl.level - 1.0).abs() < 1e-5);

        // Half-scale constant signal.
        let half = [16_384_i16; 160];
        let half_lvl = compute_pcm_audio_level_i16(&half);
        assert!((half_lvl.rms - 0.5).abs() < 1e-4);
        assert!((half_lvl.peak - 0.5).abs() < 1e-4);
        assert!((half_lvl.level - 0.5).abs() < 1e-4);
    }

    #[test]
    fn pcm_speaking_meter_fast_attack_release_and_reset() {
        let mut meter = PcmSpeakingMeter::new(PcmSpeakingMeterConfig {
            attack_threshold: 0.05,
            release_threshold: 0.02,
            attack_frames: 2,
            release_hold_ms: 100.0,
            level_attack_alpha: 0.7,
            level_release_alpha: 0.3,
            stale_timeout_ms: 400,
        });

        let quiet = [100_i16; 160];
        let (lvl0, spk0) = meter.process_pcm_i16(&quiet, 20.0);
        assert!(lvl0 < 0.02);
        assert!(!spk0);

        // First loud frame attacks (not yet speaking because attack_frames == 2).
        let loud = [8_192_i16; 160]; // ~0.25 RMS
        let (lvl1, spk1) = meter.process_pcm_i16(&loud, 20.0);
        assert!(lvl1 > 0.10);
        assert!(!spk1);

        // Second consecutive loud frame opens speaking state.
        let (lvl2, spk2) = meter.process_pcm_i16(&loud, 20.0);
        assert!(lvl2 > lvl1);
        assert!(spk2);
        assert!(meter.is_speaking());

        // Dropping to silence stays speaking during release_hold_ms (100ms).
        let silence = [0_i16; 160];
        let (lvl_hold1, spk_hold1) = meter.process_pcm_i16(&silence, 40.0);
        assert!(lvl_hold1 < lvl2);
        assert!(spk_hold1);
        let (_, spk_hold2) = meter.process_pcm_i16(&silence, 40.0);
        assert!(spk_hold2);

        // Exhausting release_hold_ms drops speaking back to false.
        let (_, spk_done) = meter.process_pcm_i16(&silence, 30.0);
        assert!(!spk_done);
        assert!(!meter.is_speaking());

        // Reset zeroes level and speaking immediately.
        let _ = meter.process_pcm_i16(&loud, 20.0);
        let _ = meter.process_pcm_i16(&loud, 20.0);
        assert!(meter.is_speaking());
        meter.reset();
        assert_eq!(meter.level(), 0.0);
        assert!(!meter.is_speaking());
    }

    #[test]
    fn atomic_audio_meter_fusion_fallback_and_mute_deafen_zeroing() {
        let atomic = AtomicAudioMeter::new();
        // Before any PCM samples, snapshot returns None -> falls back to ActiveSpeakersChanged.
        assert_eq!(atomic.snapshot(100, 500), None);
        assert_eq!(
            fuse_audio_level_and_speaking(None, 0.42, true, false, false),
            (0.42, true)
        );

        // Once PCM samples arrive, PCM overrides fallback.
        atomic.store(0.65, true, 100);
        let snap = atomic.snapshot(250, 500);
        assert_eq!(snap, Some((0.65, true)));
        assert_eq!(
            fuse_audio_level_and_speaking(snap, 0.0, false, false, false),
            (0.65, true)
        );

        // Mute or deafen strictly zeroes level and speaking regardless of PCM or fallback.
        assert_eq!(
            fuse_audio_level_and_speaking(snap, 0.8, true, true, false),
            (0.0, false)
        );
        assert_eq!(
            fuse_audio_level_and_speaking(snap, 0.8, true, false, true),
            (0.0, false)
        );

        // Stale PCM (DTX silence past timeout) decays to (0.0, false).
        assert_eq!(atomic.snapshot(700, 500), Some((0.0, false)));

        // Reset zeroes level/speaking; clear reverts to None (fallback mode).
        atomic.store(0.5, true, 710);
        atomic.reset_level();
        assert_eq!(atomic.snapshot(720, 500), Some((0.0, false)));
        atomic.clear();
        assert_eq!(atomic.snapshot(720, 500), None);
    }

    #[test]
    fn mock_transport_local_audio_level_respects_mute_deafen_and_disconnect() {
        let mut transport = MockVoiceTransport::new();
        transport.set_local_audio_level(0.7);
        assert_eq!(transport.local_audio_level(), 0.0);

        transport
            .connect(
                sample_join("general", "mumbo-general"),
                VoiceMediaOptions::default(),
            )
            .expect("connect");
        transport.set_local_audio_level(0.55);
        assert!((transport.local_audio_level() - 0.55).abs() < 1e-5);
        assert!((transport.participants()[0].audio_level - 0.55).abs() < 1e-5);

        transport.set_muted(true).expect("mute");
        assert_eq!(transport.local_audio_level(), 0.0);
        assert_eq!(transport.participants()[0].audio_level, 0.0);
        transport.set_local_audio_level(0.9);
        assert_eq!(transport.local_audio_level(), 0.0);

        transport.set_muted(false).expect("unmute");
        transport.set_local_audio_level(0.4);
        assert!((transport.local_audio_level() - 0.4).abs() < 1e-5);

        transport.set_deafened(true).expect("deafen");
        assert_eq!(transport.local_audio_level(), 0.0);

        transport.disconnect().expect("disconnect");
        assert_eq!(transport.local_audio_level(), 0.0);
    }
}
