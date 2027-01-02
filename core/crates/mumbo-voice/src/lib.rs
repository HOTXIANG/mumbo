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

pub mod audio_mix;
pub mod channel_switch;
#[cfg(any(feature = "livekit", test))]
mod uplink;

pub use audio_mix::{
    clamp_speaker_volume, is_mixer_identity, mix_track_name_for, validate_speaker_identity,
    validate_speaker_preferences, AudioMixAction, AudioMixCoordinator, AudioMixEvent,
    AudioMixPreferences, AudioMixPreferencesUpdate, AudioMixReason, AudioMixSessionConfig,
    AudioMixStatus, AudioMixSubscriptionRouter, AudioMixSyncState, AudioMixValidationError,
    DownlinkAudioMode, RemoteAudioPublication, RemoteAudioTrackSource, RouteDecision,
    ServerCapabilities, SpeakerMixPreference, SubscriptionDecision, SubscriptionReason,
    TokenAudioMixConfig, AUDIO_MIX_ACK_TIMEOUT_MS, AUDIO_MIX_GRACE_MS, AUDIO_MIX_RETURN_STABLE_MS,
    DEFAULT_AUDIO_MIX_CHANNELS, DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ, DEFAULT_MIXER_IDENTITY,
    DEFAULT_SPEAKER_VOLUME, MAX_SPEAKER_IDENTITY_BYTES, MAX_SPEAKER_PREFERENCES,
    MAX_SPEAKER_VOLUME, MIN_SPEAKER_VOLUME, MIX_TRACK_NAME_PREFIX,
};
pub use mumbo_core::channel_switch::{
    ChannelSwitchAck, ChannelSwitchError, ChannelSwitchPayload, ChannelSwitchValidator,
    CHANNEL_SWITCH_RPC_METHOD,
};
pub use mumbo_core::vad::{compute_rms_level_i16, VadConfig, VadGate, VadGateState};

/// Native Opus sample rate used across all Mumbo audio profiles.
pub const DEFAULT_AUDIO_SAMPLE_RATE_HZ: u32 = 48_000;
/// Minimum Opus target bitrate in bits per second across Mumbo presets.
pub const MIN_OPUS_BITRATE_BPS: u64 = 12_000;
/// Default Opus target bitrate for standard voice channels (128 kbps).
pub const DEFAULT_VOICE_BITRATE_BPS: u64 = 128_000;
/// RFC 6716 Opus maximum bitrate ceiling in bits per second.
pub const MAX_OPUS_BITRATE_BPS: u64 = 510_000;
/// Selectable Opus bitrate tiers (bps) matching Apple `AudioProfilePreset.supportedBitrateTiersBps`.
pub const SUPPORTED_BITRATE_TIERS_BPS: [u64; 8] = [
    32_000, 64_000, 96_000, 128_000, 192_000, 256_000, 320_000, 510_000,
];

/// Clamps an Opus target bitrate to `[MIN_OPUS_BITRATE_BPS, MAX_OPUS_BITRATE_BPS]`.
#[inline]
pub fn clamp_bitrate_bps(raw: u64) -> u64 {
    raw.clamp(MIN_OPUS_BITRATE_BPS, MAX_OPUS_BITRATE_BPS)
}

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
                max_bitrate_bps: 128_000,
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
        clamp_bitrate_bps(self.max_bitrate_bps)
    }

    /// Effective policy ceiling when applying a user-selected target bitrate.
    /// Respects `low_bandwidth` caps and any server-supplied ceiling lower than
    /// the profile default; otherwise allows adjustment up to `510_000` bps.
    pub fn policy_max_bitrate_bps(&self) -> u64 {
        let clamped = self.clamped_bitrate_bps();
        if self.profile == AudioProfile::LowBandwidth {
            MIN_OPUS_BITRATE_BPS
        } else if clamped < self.profile.preset().max_bitrate_bps {
            clamped
        } else {
            MAX_OPUS_BITRATE_BPS
        }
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
    /// explicit `audio_preset` when present and layering user-selected
    /// `target_bitrate_bps` / `hi_res_audio` without violating channel ceilings.
    pub fn from_media_options(options: &VoiceMediaOptions) -> Self {
        let preset = match &options.audio_preset {
            Some(preset) => preset.clone(),
            None => options.audio_profile.preset(),
        };
        let mut params = Self::from_preset(&preset);
        let ceiling = preset.policy_max_bitrate_bps();
        if let Some(target_bps) = options.target_bitrate_bps {
            params.max_bitrate_bps = clamp_bitrate_bps(target_bps).min(ceiling);
        } else {
            params.max_bitrate_bps = params.max_bitrate_bps.min(ceiling);
        }
        if options.hi_res_audio {
            params.dtx = false;
            params.red = true;
            params.in_band_fec = true;
            params.channels = 2;
            params.sample_rate_hz = DEFAULT_AUDIO_SAMPLE_RATE_HZ;
        }
        params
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
/// HKDF info prefix for per-epoch SFrame key ratcheting (aligned with Apple `MumboCore`).
pub const E2EE_FS_EPOCH_INFO_PREFIX: &str = "mumbo-e2ee-epoch-";
/// Default Forward-Secrecy epoch rotation interval in seconds (5 minutes).
pub const E2EE_FS_DEFAULT_EPOCH_TTL_SECS: u64 = 300;
/// Domain separation prefix for Forward-Secrecy epoch verification fingerprints.
pub const E2EE_FS_FINGERPRINT_DOMAIN: &[u8] = b"mumbo-fs-epoch-fp-v1\0";

/// Minimal pure-Rust SHA-256 (FIPS 180-4) used for cross-platform SFrame HKDF
/// and Forward-Secrecy verification fingerprints without adding external crates.
fn sha256(data: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity((data.len() + 9 + 63) & !63);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    let mut w = [0u32; 64];
    for chunk in padded.as_chunks::<64>().0 {
        for (i, &word) in chunk.as_chunks::<4>().0.iter().enumerate() {
            w[i] = u32::from_be_bytes(word);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }

        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }

        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }

    zeroize_bytes(&mut padded);
    let mut out = [0u8; 32];
    for (i, word) in h.iter().enumerate() {
        out[i * 4..(i + 1) * 4].copy_from_slice(&word.to_be_bytes());
    }
    out
}

/// RFC 2104 HMAC-SHA256 with volatile zeroization of key blocks.
fn hmac_sha256(key: &[u8], data: &[u8]) -> [u8; 32] {
    let mut key_block = [0u8; 64];
    if key.len() > 64 {
        let hashed = sha256(key);
        key_block[..32].copy_from_slice(&hashed);
    } else {
        key_block[..key.len()].copy_from_slice(key);
    }

    let mut inner = Vec::with_capacity(64 + data.len());
    for &b in &key_block {
        inner.push(b ^ 0x36);
    }
    inner.extend_from_slice(data);
    let mut inner_hash = sha256(&inner);
    zeroize_bytes(&mut inner);

    let mut outer = Vec::with_capacity(64 + 32);
    for &b in &key_block {
        outer.push(b ^ 0x5c);
    }
    outer.extend_from_slice(&inner_hash);
    zeroize_bytes(&mut inner_hash);
    zeroize_bytes(&mut key_block);

    let out = sha256(&outer);
    zeroize_bytes(&mut outer);
    out
}

/// RFC 5869 HKDF-SHA256 Extract + Expand, matching Apple `CryptoKit.HKDF<SHA256>`.
pub fn hkdf_sha256(
    ikm: &[u8],
    salt: &[u8],
    info: &[u8],
    output_len: usize,
) -> Result<Vec<u8>, VoiceError> {
    if ikm.is_empty() {
        return Err(VoiceError::Unsupported(
            "HKDF input key material must not be empty".to_string(),
        ));
    }
    if output_len == 0 || output_len > 255 * 32 {
        return Err(VoiceError::Unsupported(format!(
            "invalid HKDF output length: {output_len}"
        )));
    }
    let effective_salt: &[u8] = if salt.is_empty() { &[0u8; 32] } else { salt };
    let mut prk = hmac_sha256(effective_salt, ikm);
    let mut okm = Vec::with_capacity(output_len);
    let mut prev: Vec<u8> = Vec::new();
    let mut counter: u8 = 1;
    while okm.len() < output_len {
        let mut msg = Vec::with_capacity(prev.len() + info.len() + 1);
        msg.extend_from_slice(&prev);
        msg.extend_from_slice(info);
        msg.push(counter);
        let mut t = hmac_sha256(&prk, &msg);
        zeroize_bytes(&mut msg);
        zeroize_bytes(&mut prev);
        prev = t.to_vec();
        let take = (output_len - okm.len()).min(t.len());
        okm.extend_from_slice(&t[..take]);
        zeroize_bytes(&mut t);
        counter = counter
            .checked_add(1)
            .ok_or_else(|| VoiceError::Unsupported("HKDF counter overflow".to_string()))?;
    }
    zeroize_bytes(&mut prev);
    zeroize_bytes(&mut prk);
    Ok(okm)
}

/// Derives a per-epoch SFrame symmetric key via HKDF-SHA256 using the cross-platform
/// info contract `mumbo-e2ee-epoch-<epoch>-index-<key_index>` and `ratchet_salt`
/// (default `"LKFrameEncryptionKey"`).
pub fn derive_sframe_epoch_key(
    input_key: &[u8],
    epoch: u64,
    key_index: i32,
    ratchet_salt: &[u8],
    output_len: usize,
) -> Result<Vec<u8>, VoiceError> {
    if input_key.len() < E2EE_KEY_SIZE_128_BYTES {
        return Err(VoiceError::Unsupported(format!(
            "epoch input key length {} is below minimum {}",
            input_key.len(),
            E2EE_KEY_SIZE_128_BYTES
        )));
    }
    if output_len != E2EE_KEY_SIZE_128_BYTES && output_len != E2EE_KEY_SIZE_256_BYTES {
        return Err(VoiceError::Unsupported(format!(
            "SFrame epoch key output_len must be {} or {}",
            E2EE_KEY_SIZE_128_BYTES, E2EE_KEY_SIZE_256_BYTES
        )));
    }
    if !(0..E2EE_MAX_KEY_RING_SIZE).contains(&key_index) {
        return Err(VoiceError::Unsupported(
            "E2EE key_index must be in 0..=255".to_string(),
        ));
    }
    let info = format!("{E2EE_FS_EPOCH_INFO_PREFIX}{epoch}-index-{key_index}");
    hkdf_sha256(input_key, ratchet_salt, info.as_bytes(), output_len)
}

/// Computes a deterministic, order-independent Forward-Secrecy verification fingerprint
/// formatted as 8 uppercase 4-hex groups (`XXXX-XXXX-...`), matching Apple `MumboCore`.
/// Never accepts or outputs raw symmetric key bytes.
pub fn compute_fs_epoch_fingerprint(
    room_name: &str,
    epoch: u64,
    key_index: i32,
    participants: &[(&str, &[u8])],
) -> String {
    let mut ordered: Vec<(&str, &[u8])> = participants.to_vec();
    ordered.sort_by(|a, b| a.0.cmp(b.0).then_with(|| a.1.cmp(b.1)));

    let mut material = Vec::new();
    material.extend_from_slice(E2EE_FS_FINGERPRINT_DOMAIN);
    let room_bytes = room_name.as_bytes();
    material.extend_from_slice(&(room_bytes.len() as u32).to_be_bytes());
    material.extend_from_slice(room_bytes);
    material.extend_from_slice(&epoch.to_be_bytes());
    material.extend_from_slice(&(key_index as u32).to_be_bytes());
    for (identity, pubkey) in ordered {
        let id_bytes = identity.as_bytes();
        material.extend_from_slice(&(id_bytes.len() as u32).to_be_bytes());
        material.extend_from_slice(id_bytes);
        material.extend_from_slice(&(pubkey.len() as u32).to_be_bytes());
        material.extend_from_slice(pubkey);
    }

    let digest = sha256(&material);
    let mut groups = Vec::with_capacity(8);
    for &[b0, b1] in digest[..16].as_chunks::<2>().0 {
        groups.push(format!("{b0:02X}{b1:02X}"));
    }
    groups.join("-")
}

/// Formats an opaque non-secret epoch identifier aligned with Apple `MumboCore`.
pub fn format_fs_epoch_id(epoch: u64, key_index: i32, fingerprint: &str) -> String {
    let prefix: String = fingerprint.chars().filter(|c| *c != '-').take(8).collect();
    if prefix.is_empty() {
        format!("ep-{epoch}-k{key_index}")
    } else {
        format!("ep-{epoch}-k{key_index}-{prefix}")
    }
}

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

/// Local audio transmission mode for microphone gating.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TransmitMode {
    #[default]
    Vad,
    Ptt,
}

/// Soft-knee limiter knee threshold matching Apple `MumboMicGainLimiter.knee`.
pub const MIC_SOFT_LIMIT_KNEE: f32 = 0.9;

/// Applies soft-knee limiting to a normalized sample so output stays finite in
/// `[-1.0, 1.0]` (matching Apple `MumboMicGainLimiter.softLimit`).
#[inline]
pub fn soft_limit_sample(sample: f32) -> f32 {
    if !sample.is_finite() {
        return 0.0;
    }
    let abs_x = sample.abs();
    if abs_x <= MIC_SOFT_LIMIT_KNEE {
        return sample;
    }
    let headroom = 1.0 - MIC_SOFT_LIMIT_KNEE;
    let excess = abs_x - MIC_SOFT_LIMIT_KNEE;
    let denom = headroom + excess;
    if !denom.is_finite() || denom <= 0.0 {
        return if sample >= 0.0 { 1.0 } else { -1.0 };
    }
    let limited = MIC_SOFT_LIMIT_KNEE + headroom * (excess / denom);
    if !limited.is_finite() {
        return if sample >= 0.0 { 1.0 } else { -1.0 };
    }
    let signed = if sample >= 0.0 { limited } else { -limited };
    signed.clamp(-1.0, 1.0)
}

/// Configuration for the lock-free, speech-only post-VAD AGC stage, matching
/// Apple's `MumboPostVADAGCConfig`.
///
/// Design invariants:
/// - Runs strictly after the VAD gate opens (`gate_open == true`).
/// - Averages RMS envelope only during active speech; completely freezes during
///   closed-gate silence, mute, or deafen.
/// - Applies smooth attack/release gain slewing bounded to `[min_gain, max_gain]`,
///   followed by [`soft_limit_sample`] and non-finite sanitization.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PostVadAgcConfig {
    pub target_rms: f32,
    pub min_gain: f32,
    pub max_gain: f32,
    pub envelope_time_s: f32,
    pub attack_time_s: f32,
    pub release_time_s: f32,
}

impl Default for PostVadAgcConfig {
    fn default() -> Self {
        Self {
            target_rms: 0.18,
            min_gain: 0.25,
            max_gain: 4.0,
            envelope_time_s: 0.12,
            attack_time_s: 0.08,
            release_time_s: 0.35,
        }
    }
}

impl PostVadAgcConfig {
    /// Minimum RMS amplitude treated as speech energy (`-120 dBFS`).
    pub const MIN_SPEECH_RMS: f32 = 1.0e-6;

    /// Returns a sanitized copy with finite, bounded parameters.
    pub fn sanitized(&self) -> Self {
        let target_rms = if self.target_rms.is_finite() {
            self.target_rms.clamp(0.01, 0.85)
        } else {
            0.18
        };
        let min_gain = if self.min_gain.is_finite() {
            self.min_gain.clamp(0.05, 1.0)
        } else {
            0.25
        };
        let max_gain = if self.max_gain.is_finite() {
            self.max_gain.clamp(min_gain, 8.0)
        } else {
            4.0
        };
        let envelope_time_s = if self.envelope_time_s.is_finite() {
            self.envelope_time_s.clamp(0.01, 2.0)
        } else {
            0.12
        };
        let attack_time_s = if self.attack_time_s.is_finite() {
            self.attack_time_s.clamp(0.005, 2.0)
        } else {
            0.08
        };
        let release_time_s = if self.release_time_s.is_finite() {
            self.release_time_s.clamp(0.01, 5.0)
        } else {
            0.35
        };
        Self {
            target_rms,
            min_gain,
            max_gain,
            envelope_time_s,
            attack_time_s,
            release_time_s,
        }
    }
}

/// Telemetry snapshot of the post-VAD AGC stage.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PostVadAgcSnapshot {
    pub enabled: bool,
    pub active: bool,
    pub envelope_rms: f32,
    pub gain: f32,
}

/// Zero-allocation-per-frame local capture gate combining [`VadGate`], PTT
/// state, speech-only post-VAD AGC, and the `deafened => muted` safety invariant.
#[derive(Debug, Clone, PartialEq)]
pub struct AudioTransmitGate {
    vad_gate: VadGate,
    mode: TransmitMode,
    ptt_active: bool,
    muted: bool,
    deafened: bool,
    post_vad_agc_enabled: bool,
    post_vad_agc_config: PostVadAgcConfig,
    agc_initialized: bool,
    agc_envelope_rms: f32,
    agc_current_gain: f32,
    agc_active: bool,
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
            post_vad_agc_enabled: false,
            post_vad_agc_config: PostVadAgcConfig::default(),
            agc_initialized: false,
            agc_envelope_rms: 0.0,
            agc_current_gain: 1.0,
            agc_active: false,
        }
    }

    /// Enables or disables the speech-only post-VAD AGC stage.
    /// Disabling resets the envelope and gain back to unity (`1.0`).
    pub fn set_post_vad_agc_enabled(&mut self, enabled: bool) {
        if self.post_vad_agc_enabled && !enabled {
            self.reset_post_vad_agc();
        }
        self.post_vad_agc_enabled = enabled;
    }

    /// Returns whether post-VAD AGC is enabled on this gate.
    pub fn is_post_vad_agc_enabled(&self) -> bool {
        self.post_vad_agc_enabled
    }

    /// Updates post-VAD AGC parameters (sanitized).
    pub fn set_post_vad_agc_config(&mut self, config: PostVadAgcConfig) {
        self.post_vad_agc_config = config.sanitized();
    }

    /// Returns the current post-VAD AGC snapshot.
    pub fn post_vad_agc_snapshot(&self) -> PostVadAgcSnapshot {
        PostVadAgcSnapshot {
            enabled: self.post_vad_agc_enabled,
            active: self.agc_active,
            envelope_rms: self.agc_envelope_rms,
            gain: self.agc_current_gain,
        }
    }

    fn reset_post_vad_agc(&mut self) {
        self.agc_initialized = false;
        self.agc_envelope_rms = 0.0;
        self.agc_current_gain = 1.0;
        self.agc_active = false;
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

    /// Clears transient session state on disconnect while preserving `vad_config`
    /// and `post_vad_agc_config`.
    pub fn reset_session(&mut self) {
        self.ptt_active = false;
        self.vad_gate.reset();
        self.reset_post_vad_agc();
    }

    /// Returns `true` when the active transmit gate is currently open.
    ///
    /// In [`TransmitMode::Ptt`], requires `ptt_active` (and unmuted/undeafened).
    /// In [`TransmitMode::Vad`], requires [`VadGate::is_open`].
    pub fn is_gate_open(&self) -> bool {
        if self.deafened || self.muted {
            return false;
        }
        match self.mode {
            TransmitMode::Ptt => self.ptt_active,
            TransmitMode::Vad => self.vad_gate.is_open(),
        }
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
    /// Uses the standardized logarithmic dBFS curve ([`compute_pcm_level_i16`])
    /// so VAD threshold comparisons match the UI meter 1:1. When post-VAD AGC is
    /// enabled, its envelope and gain update strictly while the gate is open on
    /// active speech and remain completely frozen during closed-gate silence.
    pub fn process_pcm_frame_in_place(&mut self, samples: &mut [i16], delta_ms: f64) -> bool {
        let level = if self.deafened || self.muted || self.mode == TransmitMode::Ptt {
            0.0
        } else {
            compute_pcm_level_i16(samples)
        };
        let transmit = self.evaluate_frame(level, delta_ms);
        if !transmit {
            samples.fill(0);
            self.agc_active = false;
            return false;
        }
        if self.post_vad_agc_enabled && !samples.is_empty() {
            let raw_rms = compute_rms_level_i16(samples);
            let cfg = self.post_vad_agc_config;
            let dt = if delta_ms.is_finite() && delta_ms > 0.0 {
                (delta_ms / 1000.0) as f32
            } else {
                0.01
            };
            if raw_rms.is_finite() && raw_rms > PostVadAgcConfig::MIN_SPEECH_RMS {
                if !self.agc_initialized {
                    self.agc_envelope_rms = raw_rms;
                    self.agc_initialized = true;
                } else {
                    let env_alpha = dt / (cfg.envelope_time_s + dt);
                    let next_env =
                        self.agc_envelope_rms + env_alpha * (raw_rms - self.agc_envelope_rms);
                    self.agc_envelope_rms = if next_env.is_finite() && next_env > 0.0 {
                        next_env
                    } else {
                        raw_rms
                    };
                }
                let desired_raw = cfg.target_rms / self.agc_envelope_rms;
                let desired_gain = if desired_raw.is_finite() {
                    desired_raw.clamp(cfg.min_gain, cfg.max_gain)
                } else {
                    1.0
                };
                let tau = if desired_gain < self.agc_current_gain {
                    cfg.attack_time_s
                } else {
                    cfg.release_time_s
                };
                let gain_alpha = dt / (tau + dt);
                let next_gain =
                    self.agc_current_gain + gain_alpha * (desired_gain - self.agc_current_gain);
                self.agc_current_gain = if next_gain.is_finite() {
                    next_gain.clamp(cfg.min_gain, cfg.max_gain)
                } else {
                    1.0
                };
            }
            let active_gain = if self.agc_current_gain.is_finite() {
                self.agc_current_gain.clamp(cfg.min_gain, cfg.max_gain)
            } else {
                1.0
            };
            for sample in samples.iter_mut() {
                let norm = (*sample as f32) / 32_768.0;
                let limited = soft_limit_sample(norm * active_gain);
                let scaled = (limited * 32_767.0).round();
                *sample = if scaled.is_finite() {
                    scaled.clamp(f32::from(i16::MIN), f32::from(i16::MAX)) as i16
                } else {
                    0
                };
            }
            self.agc_active = true;
        } else {
            self.agc_active = false;
        }
        true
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

/// Snapshot of voice session state including normalized local microphone level
/// and per-participant speaking/audio-level state.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct VoiceStateSnapshot {
    pub state: VoiceConnectionState,
    pub muted: bool,
    pub deafened: bool,
    pub transmitting: bool,
    #[serde(default)]
    pub local_audio_level: f32,
    #[serde(default)]
    pub local_input_monitor_level: f32,
    #[serde(default = "default_meter_floor_dbfs")]
    pub local_input_monitor_dbfs: f32,
    #[serde(default)]
    pub loopback_mode: LoopbackMode,
    #[serde(default = "default_loopback_gain")]
    pub loopback_gain: f32,
    pub participants: Vec<ParticipantState>,
}

fn default_meter_floor_dbfs() -> f32 {
    METER_FLOOR_DBFS
}

/// Maximum PCM16 sample count accepted by a single
/// `mumbo_voice_observe_local_input_monitor_pcm_i16` call (1 s at 48 kHz mono).
pub const MAX_LOCAL_INPUT_MONITOR_PCM_SAMPLES: usize = DEFAULT_AUDIO_SAMPLE_RATE_HZ as usize;

/// Default loopback monitoring gain (`0.8` = 80%) aligned with Apple benchmark.
pub const LOOPBACK_DEFAULT_GAIN: f32 = 0.8;
/// Minimum loopback monitoring gain.
pub const LOOPBACK_MIN_GAIN: f32 = 0.0;
/// Maximum loopback monitoring gain.
pub const LOOPBACK_MAX_GAIN: f32 = 1.0;

fn default_loopback_gain() -> f32 {
    LOOPBACK_DEFAULT_GAIN
}

/// Clamps loopback monitoring gain into `[0.0, 1.0]`, falling back to
/// [`LOOPBACK_DEFAULT_GAIN`] (`0.8`) for `NaN`.
#[inline]
pub fn clamp_loopback_gain(raw: f32) -> f32 {
    if raw.is_nan() {
        return LOOPBACK_DEFAULT_GAIN;
    }
    if !raw.is_finite() {
        return if raw.is_sign_positive() {
            LOOPBACK_MAX_GAIN
        } else {
            LOOPBACK_MIN_GAIN
        };
    }
    raw.clamp(LOOPBACK_MIN_GAIN, LOOPBACK_MAX_GAIN)
}

/// Mutually exclusive audio loopback monitoring mode aligned with
/// `MumboLoopbackMode` in `clients/apple/Sources/MumboCore/Models.swift`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LoopbackMode {
    #[default]
    Off,
    Local,
    Server,
}

impl LoopbackMode {
    /// Returns `true` when either `Local` or `Server` loopback monitoring is active.
    pub fn is_active(self) -> bool {
        self != Self::Off
    }

    /// Only `Local` mode zeroes the shared capture path in place.
    /// `Server` mode releases normal channel mic capture and publishes from its own
    /// dedicated `Room`, so global capture zeroing must not silence `pub_room`.
    pub fn pauses_global_capture_uplink(self) -> bool {
        self == Self::Local
    }

    /// Returns the wire identifier matching Apple/OpenAPI naming.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Local => "local",
            Self::Server => "server",
        }
    }
}

/// Dual-identity LiveKit SFU loopback parameters mapped from
/// `POST /api/v1/loopback/session` (`LoopbackSessionResponse`).
///
/// Redaction invariant: [`fmt::Debug`] strictly omits `publisher_token`,
/// `subscriber_token`, and `room_name`. [`Drop`] volatile-zeroizes sensitive fields.
#[derive(Clone, Deserialize)]
pub struct ServerLoopbackParams {
    pub session_id: String,
    pub room_name: String,
    pub url: String,
    pub publisher_token: String,
    pub subscriber_token: String,
    #[serde(default)]
    pub publisher_identity: String,
    #[serde(default)]
    pub subscriber_identity: String,
    #[serde(default)]
    pub audio_profile: AudioProfile,
}

impl fmt::Debug for ServerLoopbackParams {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ServerLoopbackParams")
            .field("session_id", &self.session_id)
            .field("room_name", &"[REDACTED]")
            .field("url", &self.url)
            .field("publisher_token", &"[REDACTED]")
            .field("subscriber_token", &"[REDACTED]")
            .field("publisher_identity", &self.publisher_identity)
            .field("subscriber_identity", &self.subscriber_identity)
            .field("audio_profile", &self.audio_profile)
            .finish()
    }
}

impl Drop for ServerLoopbackParams {
    fn drop(&mut self) {
        zeroize_string(&mut self.publisher_token);
        zeroize_string(&mut self.subscriber_token);
        zeroize_string(&mut self.room_name);
    }
}

/// Validates [`ServerLoopbackParams`] without ever echoing tokens or `room_name`
/// in returned error messages.
pub fn validate_server_loopback_params(params: &ServerLoopbackParams) -> Result<(), VoiceError> {
    if params.session_id.trim().is_empty() {
        return Err(VoiceError::InvalidEndpoint(
            "loopback session_id must be non-empty".to_string(),
        ));
    }
    let url = params.url.trim();
    if !(url.starts_with("ws://") || url.starts_with("wss://")) {
        return Err(VoiceError::InvalidEndpoint(
            "loopback url must start with ws:// or wss://".to_string(),
        ));
    }
    if params.room_name.trim().is_empty() {
        return Err(VoiceError::InvalidEndpoint(
            "loopback room_name must be non-empty".to_string(),
        ));
    }
    if params.publisher_token.trim().is_empty() {
        return Err(VoiceError::InvalidEndpoint(
            "loopback publisher_token must be non-empty".to_string(),
        ));
    }
    if params.subscriber_token.trim().is_empty() {
        return Err(VoiceError::InvalidEndpoint(
            "loopback subscriber_token must be non-empty".to_string(),
        ));
    }
    if params.publisher_token == params.subscriber_token {
        return Err(VoiceError::InvalidEndpoint(
            "loopback publisher_token and subscriber_token must be distinct".to_string(),
        ));
    }
    Ok(())
}

/// Strictly redacted SFU round-trip telemetry for Server Loopback mode.
/// Never carries candidate IPs, room names, or tokens.
#[derive(Debug, Clone, PartialEq, Default, Serialize, Deserialize)]
pub struct LoopbackTelemetry {
    pub rtt_ms: Option<u32>,
    pub jitter_ms: Option<f32>,
    pub packet_loss_pct: Option<f32>,
    pub bitrate_kbps: Option<u32>,
    pub audio_codec: Option<String>,
    pub audio_profile: Option<AudioProfile>,
}

/// Lock-free single-producer / single-consumer PCM16 ring buffer for local
/// audio loopback monitoring.
///
/// Safety invariants:
/// - Single producer calls [`Self::push`] (advances `write_idx`).
/// - Single consumer calls [`Self::pop`] (advances `read_idx`).
/// - Control threads call [`Self::request_reset`], which only sets an atomic
///   generation flag; the consumer drains cleanly on its next `pop()` without
///   cross-thread mutation of `read_idx`.
pub struct LockFreeSpscRingBuffer {
    buffer: Box<[std::sync::atomic::AtomicI16]>,
    mask: usize,
    write_idx: std::sync::atomic::AtomicUsize,
    read_idx: std::sync::atomic::AtomicUsize,
    reset_epoch: std::sync::atomic::AtomicU64,
    reset_target_write: std::sync::atomic::AtomicUsize,
    consumer_epoch: std::sync::atomic::AtomicU64,
}

impl LockFreeSpscRingBuffer {
    /// Creates a new ring buffer rounded up to a power-of-two capacity (minimum 2).
    pub fn new(requested_capacity: usize) -> Self {
        let capacity = requested_capacity.max(2).next_power_of_two();
        let mut vec = Vec::with_capacity(capacity);
        for _ in 0..capacity {
            vec.push(std::sync::atomic::AtomicI16::new(0));
        }
        Self {
            buffer: vec.into_boxed_slice(),
            mask: capacity - 1,
            write_idx: std::sync::atomic::AtomicUsize::new(0),
            read_idx: std::sync::atomic::AtomicUsize::new(0),
            reset_epoch: std::sync::atomic::AtomicU64::new(0),
            reset_target_write: std::sync::atomic::AtomicUsize::new(0),
            consumer_epoch: std::sync::atomic::AtomicU64::new(0),
        }
    }

    pub fn capacity(&self) -> usize {
        self.buffer.len()
    }

    /// Requests a thread-safe logical reset without touching `read_idx` from the
    /// control thread while a render callback may be active. Discards only samples
    /// written prior to this call so fresh samples written after entering a new
    /// session are preserved.
    pub fn request_reset(&self) {
        use std::sync::atomic::Ordering;
        let snapshot_write = self.write_idx.load(Ordering::Acquire);
        self.reset_target_write
            .store(snapshot_write, Ordering::Release);
        self.reset_epoch.fetch_add(1, Ordering::Release);
    }

    /// Writes as many samples from `input` as fit without blocking.
    /// Returns the number of samples written.
    pub fn push(&self, input: &[i16]) -> usize {
        use std::sync::atomic::Ordering;
        let write = self.write_idx.load(Ordering::Relaxed);
        let read = self.read_idx.load(Ordering::Acquire);
        let used = write.wrapping_sub(read);
        let free = self.buffer.len().saturating_sub(used);
        let count = input.len().min(free);
        for (i, &sample) in input.iter().take(count).enumerate() {
            self.buffer[(write.wrapping_add(i)) & self.mask].store(sample, Ordering::Relaxed);
        }
        self.write_idx
            .store(write.wrapping_add(count), Ordering::Release);
        count
    }

    /// Reads up to `output.len()` samples into `output`, applying `gain` and
    /// silencing immediately if `muted` is `true`. Pending reset epochs advance
    /// `read_idx` safely from the consumer side up to the pre-reset write cursor.
    /// Remaining slots in `output` are filled with zeroes.
    pub fn pop_scaled(&self, output: &mut [i16], gain: f32, muted: bool) -> usize {
        use std::sync::atomic::Ordering;
        let mut read = self.read_idx.load(Ordering::Relaxed);
        // Load `target_epoch` BEFORE `reset_target_write` and `write_idx` so any
        // observed reset cursor is strictly `<= write` under concurrent push/reset.
        let target_epoch = self.reset_epoch.load(Ordering::Acquire);
        let current_epoch = self.consumer_epoch.load(Ordering::Relaxed);
        let (target_read_opt, next_epoch) = if target_epoch != current_epoch {
            (
                Some(self.reset_target_write.load(Ordering::Acquire)),
                target_epoch,
            )
        } else {
            (None, current_epoch)
        };
        let write = self.write_idx.load(Ordering::Acquire);
        if let Some(target_read) = target_read_opt {
            let available = write.wrapping_sub(read);
            let skip = target_read.wrapping_sub(read);
            if skip > 0 && skip <= available {
                read = target_read;
                self.read_idx.store(read, Ordering::Release);
            }
            self.consumer_epoch.store(next_epoch, Ordering::Release);
        }

        let available = write.wrapping_sub(read);
        let count = output.len().min(available);
        let clamped_gain = if muted {
            0.0
        } else {
            clamp_loopback_gain(gain)
        };

        if clamped_gain == 0.0 {
            output.fill(0);
        } else {
            for (i, slot) in output.iter_mut().take(count).enumerate() {
                let sample =
                    self.buffer[(read.wrapping_add(i)) & self.mask].load(Ordering::Relaxed);
                let scaled = (sample as f32 * clamped_gain)
                    .round()
                    .clamp(-32_768.0, 32_767.0);
                *slot = scaled as i16;
            }
            if count < output.len() {
                output[count..].fill(0);
            }
        }

        self.read_idx
            .store(read.wrapping_add(count), Ordering::Release);
        count
    }
}

/// Strictly redacted loopback state snapshot shared between Rust transports and C ABI.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LoopbackState {
    pub mode: LoopbackMode,
    pub gain: f32,
    pub uplink_paused: bool,
    pub audio_level: f32,
    pub active_session_id: Option<String>,
    pub telemetry: Option<LoopbackTelemetry>,
}

impl Default for LoopbackState {
    fn default() -> Self {
        Self {
            mode: LoopbackMode::Off,
            gain: LOOPBACK_DEFAULT_GAIN,
            uplink_paused: false,
            audio_level: 0.0,
            active_session_id: None,
            telemetry: None,
        }
    }
}

/// Pure SDK-independent loopback state machine & local SPSC ring-buffer controller.
/// Enforces mutual exclusivity, gain clamping, deafen silencing, and zero token retention.
pub struct LoopbackController {
    mode: LoopbackMode,
    gain: f32,
    uplink_paused: bool,
    active_session_id: Option<String>,
    telemetry: Option<LoopbackTelemetry>,
    ring: LockFreeSpscRingBuffer,
    meter: AtomicAudioMeter,
}

impl Default for LoopbackController {
    fn default() -> Self {
        Self::new()
    }
}

impl LoopbackController {
    pub fn new() -> Self {
        Self {
            mode: LoopbackMode::Off,
            gain: LOOPBACK_DEFAULT_GAIN,
            uplink_paused: false,
            active_session_id: None,
            telemetry: None,
            ring: LockFreeSpscRingBuffer::new(4096),
            meter: AtomicAudioMeter::new(),
        }
    }

    pub fn mode(&self) -> LoopbackMode {
        self.mode
    }

    pub fn gain(&self) -> f32 {
        self.gain
    }

    pub fn is_uplink_paused(&self) -> bool {
        self.uplink_paused
    }

    pub fn set_gain(&mut self, gain: f32) -> f32 {
        self.gain = clamp_loopback_gain(gain);
        self.gain
    }

    pub fn set_local(&mut self, enabled: bool) {
        if enabled {
            // Transition cleanly from any prior mode (avoids dual-producer race).
            self.stop();
            self.mode = LoopbackMode::Local;
            self.uplink_paused = true;
            self.active_session_id = None;
            self.telemetry = None;
            self.ring.request_reset();
            self.meter.reset();
        } else if self.mode == LoopbackMode::Local {
            self.stop();
        }
    }

    pub fn start_server(&mut self, mut params: ServerLoopbackParams) -> Result<(), VoiceError> {
        validate_server_loopback_params(&params)?;
        // Transition cleanly from any prior mode before entering Server loopback.
        self.stop();
        let session_id = std::mem::take(&mut params.session_id);
        let audio_profile = params.audio_profile;
        // Explicitly zeroize sensitive fields immediately after validation.
        zeroize_string(&mut params.publisher_token);
        zeroize_string(&mut params.subscriber_token);
        zeroize_string(&mut params.room_name);
        self.mode = LoopbackMode::Server;
        self.uplink_paused = true;
        self.active_session_id = Some(session_id);
        self.telemetry = Some(LoopbackTelemetry {
            rtt_ms: None,
            jitter_ms: None,
            packet_loss_pct: None,
            bitrate_kbps: None,
            audio_codec: Some("opus".to_string()),
            audio_profile: Some(audio_profile),
        });
        self.meter.reset();
        Ok(())
    }

    pub fn stop(&mut self) {
        self.mode = LoopbackMode::Off;
        self.uplink_paused = false;
        self.active_session_id = None;
        self.telemetry = None;
        self.ring.request_reset();
        self.meter.reset();
    }

    pub fn push_local_pcm(&self, samples: &[i16], now_ms: u64) -> usize {
        if self.mode != LoopbackMode::Local {
            return 0;
        }
        let written = self.ring.push(samples);
        if written > 0 {
            self.meter.observe_pcm_i16(&samples[..written], now_ms);
        }
        written
    }

    pub fn pop_local_pcm(&self, output: &mut [i16], deafened: bool) -> usize {
        if self.mode != LoopbackMode::Local {
            output.fill(0);
            return 0;
        }
        if deafened {
            self.meter.reset();
        }
        self.ring.pop_scaled(output, self.gain, deafened)
    }

    pub fn snapshot(&self, deafened: bool) -> LoopbackState {
        let level = if !self.mode.is_active() || deafened {
            0.0
        } else {
            self.meter.snapshot().level
        };
        LoopbackState {
            mode: self.mode,
            gain: self.gain,
            uplink_paused: self.uplink_paused,
            audio_level: level,
            active_session_id: self.active_session_id.clone(),
            telemetry: self.telemetry.clone(),
        }
    }
}

/// Smoothing coefficient for fast rising audio-level attack.
pub const AUDIO_METER_ATTACK_ALPHA: f32 = 0.65;
/// Smoothing coefficient for natural decaying audio-level release.
pub const AUDIO_METER_RELEASE_ALPHA: f32 = 0.18;
/// Hysteresis threshold above which a participant transitions to speaking.
pub const AUDIO_SPEAKING_START_THRESHOLD: f32 = 0.045;
/// Hysteresis threshold below which a participant may exit speaking after hold.
pub const AUDIO_SPEAKING_STOP_THRESHOLD: f32 = 0.025;
/// Hold time in milliseconds before `is_speaking` clears after voice drops.
pub const AUDIO_SPEAKING_HOLD_MS: u64 = 180;
/// Maximum age in milliseconds for PCM frames before falling back to server
/// `ActiveSpeakersChanged` signaling.
pub const AUDIO_PCM_STALE_MS: u64 = 250;

/// Clamps and sanitizes a normalized audio level into `[0.0, 1.0]`.
#[inline]
pub fn sanitize_audio_level(level: f32) -> f32 {
    if level.is_finite() {
        level.clamp(0.0, 1.0)
    } else {
        0.0
    }
}

/// Computes normalized peak amplitude in `[0.0, 1.0]` for PCM16 samples with
/// zero heap allocation.
#[inline]
pub fn compute_peak_level_i16(samples: &[i16]) -> f32 {
    let mut max_abs: i32 = 0;
    for &sample in samples {
        let abs = i32::from(sample).abs();
        if abs > max_abs {
            max_abs = abs;
        }
    }
    ((max_abs as f32) / 32_768.0).clamp(0.0, 1.0)
}

/// Minimum decibel floor for normalized dBFS meter and VAD scaling (`-60.0 dBFS` -> `0.0`).
pub const METER_FLOOR_DBFS: f32 = -60.0;
/// Maximum decibel ceiling for normalized dBFS meter and VAD scaling (`0.0 dBFS` -> `1.0`).
pub const METER_CEILING_DBFS: f32 = 0.0;
/// Minimum linear amplitude clamped before `log10` so silence and denormals stay finite (`-120 dBFS`).
pub const MIN_LOG_AMPLITUDE: f32 = 1.0e-6;
/// Default normalized VAD close/silence threshold on the log dBFS scale (`-45 dBFS`).
pub const DEFAULT_VAD_LOWER_THRESHOLD_DBFS: f32 = 0.25;
/// Default normalized VAD open/speech threshold on the log dBFS scale (`-30 dBFS`).
pub const DEFAULT_VAD_UPPER_THRESHOLD_DBFS: f32 = 0.50;

/// Converts a normalized `[0.0, 1.0]` meter or VAD level to dBFS (`[-60.0, 0.0]`).
/// Non-finite inputs sanitize safely to [`METER_FLOOR_DBFS`].
#[inline]
pub fn normalized_to_dbfs(normalized: f32) -> f32 {
    if !normalized.is_finite() {
        return METER_FLOOR_DBFS;
    }
    let clamped = normalized.clamp(0.0, 1.0);
    METER_FLOOR_DBFS + clamped * (METER_CEILING_DBFS - METER_FLOOR_DBFS)
}

/// Converts a normalized `[0.0, 1.0]` local meter level to calibrated dBFS
/// (`[-60.0, 0.0]`), sanitizing non-finite values to [`METER_FLOOR_DBFS`].
#[inline]
pub fn local_meter_dbfs(normalized: f32) -> f32 {
    normalized_to_dbfs(normalized)
}

/// Converts a decibel value in `[-60.0, 0.0] dBFS` to the normalized `[0.0, 1.0]` scale.
/// Non-finite inputs sanitize safely to `0.0`.
#[inline]
pub fn dbfs_to_normalized(dbfs: f32) -> f32 {
    if !dbfs.is_finite() {
        return 0.0;
    }
    ((dbfs - METER_FLOOR_DBFS) / (METER_CEILING_DBFS - METER_FLOOR_DBFS)).clamp(0.0, 1.0)
}

/// Converts a linear amplitude (`[0.0, 1.0]`) onto the normalized logarithmic dBFS scale
/// covering `[-60.0 dBFS, 0.0 dBFS] -> [0.0, 1.0]` (`0 dBFS` = `1.0`).
/// Zero, negative, and non-finite inputs sanitize fail-safe to `0.0`.
#[inline]
pub fn amplitude_to_normalized_dbfs(amplitude: f32) -> f32 {
    if !amplitude.is_finite() || amplitude <= 0.0 {
        return 0.0;
    }
    let clamped = amplitude.clamp(MIN_LOG_AMPLITUDE, 1.0);
    let dbfs = 20.0 * clamped.log10();
    dbfs_to_normalized(dbfs)
}

/// Formats a normalized `[0.0, 1.0]` meter or VAD threshold level as a human-readable dBFS label.
pub fn formatted_dbfs(normalized: f32, show_infinity_at_floor: bool) -> String {
    let clamped = sanitize_audio_level(normalized);
    if show_infinity_at_floor && clamped <= 0.0 {
        return "-∞ dBFS".to_string();
    }
    let db = normalized_to_dbfs(clamped).round() as i32;
    format!("{db} dBFS")
}

/// Computes normalized logarithmic dBFS audio level in `[0.0, 1.0]` mapped over
/// `[-60.0 dBFS, 0.0 dBFS]` from PCM16 samples with zero heap allocation,
/// matching Apple `MumboAudioDSPHelpers.displayMeterLevel(rms:peak:)`.
#[inline]
pub fn compute_pcm_level_i16(samples: &[i16]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let rms = compute_rms_level_i16(samples);
    let peak = compute_peak_level_i16(samples);
    amplitude_to_normalized_dbfs(rms.max(peak))
}

/// Applies asymmetric attack/release exponential smoothing to an audio level.
#[inline]
pub fn smooth_audio_level(prev: f32, target: f32, attack_alpha: f32, release_alpha: f32) -> f32 {
    let prev = sanitize_audio_level(prev);
    let target = sanitize_audio_level(target);
    let alpha = if target >= prev {
        attack_alpha
    } else {
        release_alpha
    }
    .clamp(0.0, 1.0);
    sanitize_audio_level(prev + alpha * (target - prev))
}

/// Point-in-time snapshot read from [`AtomicAudioMeter`].
#[derive(Debug, Clone, Copy, PartialEq, Default)]
pub struct AudioLevelSnapshot {
    pub level: f32,
    pub is_speaking: bool,
    pub has_pcm: bool,
    pub last_pcm_ms: u64,
    pub last_voice_ms: u64,
}

/// Lock-free, allocation-free audio level meter and speaking state detector.
///
/// Safe to update directly from real-time capture or playback audio tasks
/// without blocking locks, sleeps, or per-frame heap allocations.
#[derive(Debug)]
pub struct AtomicAudioMeter {
    level_bits: std::sync::atomic::AtomicU32,
    is_speaking: std::sync::atomic::AtomicBool,
    has_pcm: std::sync::atomic::AtomicBool,
    last_pcm_ms: std::sync::atomic::AtomicU64,
    last_voice_ms: std::sync::atomic::AtomicU64,
}

impl Default for AtomicAudioMeter {
    fn default() -> Self {
        Self::new()
    }
}

impl AtomicAudioMeter {
    /// Creates a zeroed meter with no observed PCM frames yet.
    pub const fn new() -> Self {
        Self {
            level_bits: std::sync::atomic::AtomicU32::new(0.0_f32.to_bits()),
            is_speaking: std::sync::atomic::AtomicBool::new(false),
            has_pcm: std::sync::atomic::AtomicBool::new(false),
            last_pcm_ms: std::sync::atomic::AtomicU64::new(0),
            last_voice_ms: std::sync::atomic::AtomicU64::new(0),
        }
    }

    /// Resets the meter to silent zero state immediately using atomic stores.
    pub fn reset(&self) {
        use std::sync::atomic::Ordering;
        self.level_bits.store(0.0_f32.to_bits(), Ordering::Release);
        self.is_speaking.store(false, Ordering::Release);
        self.has_pcm.store(false, Ordering::Release);
        self.last_pcm_ms.store(0, Ordering::Release);
        self.last_voice_ms.store(0, Ordering::Release);
    }

    /// Observes a raw PCM16 frame and updates smoothed level and speaking state.
    pub fn observe_pcm_i16(&self, samples: &[i16], now_ms: u64) -> AudioLevelSnapshot {
        let raw_level = compute_pcm_level_i16(samples);
        self.observe_level(raw_level, now_ms)
    }

    /// Observes a normalized level in `[0.0, 1.0]` using fast attack/release
    /// smoothing and hysteresis speaking hold.
    pub fn observe_level(&self, raw_level: f32, now_ms: u64) -> AudioLevelSnapshot {
        use std::sync::atomic::Ordering;
        let target = sanitize_audio_level(raw_level);
        let prev = f32::from_bits(self.level_bits.load(Ordering::Acquire));
        let mut smoothed = smooth_audio_level(
            prev,
            target,
            AUDIO_METER_ATTACK_ALPHA,
            AUDIO_METER_RELEASE_ALPHA,
        );
        if smoothed < 0.001 && target == 0.0 {
            smoothed = 0.0;
        }

        let was_speaking = self.is_speaking.load(Ordering::Acquire);
        let mut last_voice_ms = self.last_voice_ms.load(Ordering::Acquire);
        let speaking = if target >= AUDIO_SPEAKING_START_THRESHOLD
            || (was_speaking && target > AUDIO_SPEAKING_STOP_THRESHOLD)
        {
            last_voice_ms = now_ms;
            self.last_voice_ms.store(now_ms, Ordering::Release);
            true
        } else {
            was_speaking && now_ms.saturating_sub(last_voice_ms) < AUDIO_SPEAKING_HOLD_MS
        };

        self.level_bits.store(smoothed.to_bits(), Ordering::Release);
        self.is_speaking.store(speaking, Ordering::Release);
        self.last_pcm_ms.store(now_ms, Ordering::Release);
        self.has_pcm.store(true, Ordering::Release);

        AudioLevelSnapshot {
            level: smoothed,
            is_speaking: speaking,
            has_pcm: true,
            last_pcm_ms: now_ms,
            last_voice_ms,
        }
    }

    /// Reads the current atomic snapshot without locking.
    pub fn snapshot(&self) -> AudioLevelSnapshot {
        use std::sync::atomic::Ordering;
        let has_pcm = self.has_pcm.load(Ordering::Acquire);
        let level = sanitize_audio_level(f32::from_bits(self.level_bits.load(Ordering::Acquire)));
        let is_speaking = self.is_speaking.load(Ordering::Acquire);
        let last_pcm_ms = self.last_pcm_ms.load(Ordering::Acquire);
        let last_voice_ms = self.last_voice_ms.load(Ordering::Acquire);
        AudioLevelSnapshot {
            level,
            is_speaking,
            has_pcm,
            last_pcm_ms,
            last_voice_ms,
        }
    }

    /// Reads the smoothed level only if a frame was observed within
    /// [`AUDIO_PCM_STALE_MS`], returning `0.0` once capture stops or goes stale.
    pub fn fresh_level(&self, now_ms: u64) -> f32 {
        let snap = self.snapshot();
        if !snap.has_pcm || now_ms.saturating_sub(snap.last_pcm_ms) > AUDIO_PCM_STALE_MS {
            return 0.0;
        }
        snap.level
    }

    /// Fuses real-time PCM metering with slower server `ActiveSpeakersChanged`
    /// fallback signaling while enforcing mute/deafen/disconnect zeroing.
    pub fn fused_state(
        &self,
        now_ms: u64,
        server_speaking: bool,
        server_level: f32,
        suppressed: bool,
    ) -> (f32, bool) {
        if suppressed {
            return (0.0, false);
        }
        let snap = self.snapshot();
        if snap.has_pcm && now_ms.saturating_sub(snap.last_pcm_ms) <= AUDIO_PCM_STALE_MS {
            let speaking = snap.is_speaking
                && now_ms.saturating_sub(snap.last_voice_ms) <= AUDIO_SPEAKING_HOLD_MS;
            return (snap.level, speaking);
        }
        let fallback_level = sanitize_audio_level(server_level);
        (fallback_level, server_speaking)
    }
}

/// Inputs for the deterministic post-VAD local speaking indicator resolver.
///
/// Mirrors Apple's `MumboLocalTalkingStateResolver` so local participant
/// `is_speaking` lights up **if and only if** post-gate audio is actively
/// eligible for upstream transmission to the active server channel.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LocalSpeakingInputs {
    pub connected: bool,
    pub is_muted: bool,
    pub is_deafened: bool,
    pub transmitting: bool,
    pub loopback_active: bool,
    pub transmit_mode: TransmitMode,
    pub ptt_active: bool,
    pub processor_active: bool,
    pub gate_open: bool,
}

/// Strictly resolves local `ParticipantState::is_speaking` from post-VAD /
/// post-PTT uplink state — never from pre-VAD raw microphone level or lagged
/// server `ActiveSpeakersChanged` events.
pub fn resolve_local_speaking(inputs: LocalSpeakingInputs) -> bool {
    if !inputs.connected
        || inputs.is_muted
        || inputs.is_deafened
        || !inputs.transmitting
        || inputs.loopback_active
    {
        return false;
    }
    match inputs.transmit_mode {
        TransmitMode::Vad => inputs.processor_active && inputs.gate_open,
        TransmitMode::Ptt => inputs.ptt_active && inputs.processor_active && inputs.gate_open,
    }
}

/// Zero-uplink, reference-counted local microphone preview lease controller.
///
/// Shared by Windows and Linux clients for live input level calibration inside
/// Preferences (Input/Audio tab), VAD Onboarding, and the standalone Audio
/// Mixer without ever touching a LiveKit room or publishing audio upstream.
#[derive(Debug)]
pub struct LocalMicPreviewController {
    lease_count: usize,
    selected_input_id: Option<String>,
    meter: AtomicAudioMeter,
}

impl Default for LocalMicPreviewController {
    fn default() -> Self {
        Self::new()
    }
}

impl Clone for LocalMicPreviewController {
    fn clone(&self) -> Self {
        let cloned = Self {
            lease_count: self.lease_count,
            selected_input_id: self.selected_input_id.clone(),
            meter: AtomicAudioMeter::new(),
        };
        if self.is_active() {
            let snap = self.meter.snapshot();
            if snap.has_pcm {
                cloned.meter.observe_level(snap.level, snap.last_pcm_ms);
            }
        }
        cloned
    }
}

impl LocalMicPreviewController {
    /// Creates an inactive preview controller (cold-start zero mic capture).
    pub const fn new() -> Self {
        Self {
            lease_count: 0,
            selected_input_id: None,
            meter: AtomicAudioMeter::new(),
        }
    }

    /// Acquires a preview lease. Returns `true` on the `0 -> 1` transition when
    /// the host should start local-only microphone capture.
    pub fn acquire(&mut self) -> bool {
        self.lease_count = self.lease_count.saturating_add(1);
        if self.lease_count == 1 {
            self.meter.reset();
            return true;
        }
        false
    }

    /// Releases a preview lease. Returns `true` on the `1 -> 0` transition when
    /// the host should stop local-only microphone capture.
    pub fn release(&mut self) -> bool {
        if self.lease_count == 0 {
            return false;
        }
        self.lease_count -= 1;
        if self.lease_count == 0 {
            self.meter.reset();
            return true;
        }
        false
    }

    /// Immediately clears all leases and zeroes the meter (e.g. before joining
    /// an active voice call to prevent dual-capture conflicts). Returns `true`
    /// if a preview was previously active.
    pub fn force_stop(&mut self) -> bool {
        let was_active = self.lease_count > 0;
        self.lease_count = 0;
        self.meter.reset();
        was_active
    }

    /// Whether at least one local preview lease is currently active.
    pub fn is_active(&self) -> bool {
        self.lease_count > 0
    }

    /// Current active lease reference count.
    pub fn lease_count(&self) -> usize {
        self.lease_count
    }

    /// Selected input device ID for preview capture (`None` = system default).
    pub fn selected_input_id(&self) -> Option<&str> {
        self.selected_input_id.as_deref()
    }

    /// Updates the preferred preview input device ID (normalized).
    pub fn set_input_device(&mut self, device_id: Option<&str>) {
        self.selected_input_id = normalize_audio_device_id(device_id);
    }

    /// Feeds a local-only PCM16 frame into the lock-free meter when active.
    pub fn observe_pcm_i16(&self, samples: &[i16], now_ms: u64) -> AudioLevelSnapshot {
        if !self.is_active() {
            return AudioLevelSnapshot::default();
        }
        self.meter.observe_pcm_i16(samples, now_ms)
    }

    /// Feeds a normalized local-only level in `[0.0, 1.0]` when active.
    pub fn observe_level(&self, raw_level: f32, now_ms: u64) -> AudioLevelSnapshot {
        if !self.is_active() {
            return AudioLevelSnapshot::default();
        }
        self.meter.observe_level(raw_level, now_ms)
    }

    /// Returns the latest normalized preview level, strictly `0.0` when inactive.
    pub fn level(&self) -> f32 {
        if !self.is_active() {
            return 0.0;
        }
        self.meter.snapshot().level
    }
}

/// Computes the exported `local_audio_level` while strictly enforcing
/// `muted || deafened || !transmitting || !connected => 0.0`.
pub fn compute_local_audio_level(
    participants: &[ParticipantState],
    local_identity: Option<&str>,
    transmitting: bool,
    muted: bool,
    deafened: bool,
    connected: bool,
) -> f32 {
    if !connected || muted || deafened || !transmitting {
        return 0.0;
    }
    let Some(local_id) = local_identity else {
        return 0.0;
    };
    participants
        .iter()
        .find(|p| p.identity == local_id)
        .map(|p| sanitize_audio_level(p.audio_level))
        .unwrap_or(0.0)
}

/// ICE transport policy mirrored with Apple `MumboIceTransportPolicy`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum IceTransportPolicy {
    #[default]
    All,
    Relay,
}

/// Audio session role controlling OS ducking and Bluetooth profile behavior.
///
/// Desktop clients default to [`Self::NonDuckingMedia`] to avoid OS
/// communications ducking and unwanted Bluetooth HFP/HSP downgrades:
/// - **Windows**: hosts resolve the concrete WASAPI `eConsole` endpoint ID
///   (`WinRtAudioDeviceRole.Default`, not `Communications`) and pass it to
///   `set_input_device` / `set_output_device` (`livekit-0.15.0` /
///   `webrtc-sys-0.4.2` do not expose `WindowsDeviceType` over Rust FFI).
/// - **Linux**: non-`phone` PulseAudio/PipeWire properties returned by
///   [`linux_audio_role_env_vars`] must be set before the first
///   `PlatformAudio::new()` call.
///
/// Mobile clients (iOS/iPadOS and Android) retain [`Self::SystemCallMode`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AudioRole {
    /// Non-ducking media/console role (`WASAPI eConsole`, PipeWire/PulseAudio non-`phone`).
    #[default]
    NonDuckingMedia,
    /// OS communications/call role (opt-in on desktop; standard on iOS/Android).
    SystemCallMode,
}

impl AudioRole {
    /// Parses a wire audio role string (`"non_ducking_media"` or `"system_call_mode"`).
    /// Rejects empty or unknown values.
    pub fn parse(raw: &str) -> Result<Self, VoiceError> {
        match raw.trim() {
            "non_ducking_media" => Ok(Self::NonDuckingMedia),
            "system_call_mode" => Ok(Self::SystemCallMode),
            other => Err(VoiceError::Unsupported(format!(
                "unsupported audio_role: {other}"
            ))),
        }
    }

    /// Returns the canonical snake_case wire identifier.
    pub fn as_str(self) -> &'static str {
        match self {
            Self::NonDuckingMedia => "non_ducking_media",
            Self::SystemCallMode => "system_call_mode",
        }
    }
}

/// Truthful active acoustic echo cancellation (AEC) mode.
///
/// Computed via [`resolve_active_aec_mode`] from
/// [`VoiceMediaOptions::effective_voice_processing`] and platform hardware AEC
/// availability rather than blindly trusting `PlatformAudio::active_aec_type()`,
/// which always returns `AudioProcessingType::Software` on desktop in
/// `livekit-0.15.0` even when echo cancellation is disabled.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ActiveAecMode {
    /// Echo cancellation is inactive (disconnected, `music_hifi`, `hi_res_audio`, or user opt-out).
    #[default]
    None,
    /// WebRTC software AEC3 echo cancellation is active.
    SoftwareAec3,
    /// Platform/hardware built-in echo cancellation is active.
    Hardware,
}

/// Strictly redacted diagnostic snapshot for desktop [`AudioRole`] and AEC3 state.
///
/// Contains only enum values, booleans, and static mechanism identifiers —
/// never full process environment variables, OS user paths, device IDs, or tokens.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioRoleStatus {
    pub audio_role: AudioRole,
    pub applied_mechanism: String,
    pub linux_pre_adm_env_applied: bool,
    pub windows_endpoint_pinned: bool,
    pub active_aec_mode: ActiveAecMode,
    pub effective_echo_cancellation: bool,
}

impl Default for AudioRoleStatus {
    fn default() -> Self {
        Self {
            audio_role: AudioRole::NonDuckingMedia,
            applied_mechanism: "uninitialized".to_string(),
            linux_pre_adm_env_applied: false,
            windows_endpoint_pinned: false,
            active_aec_mode: ActiveAecMode::None,
            effective_echo_cancellation: true,
        }
    }
}

/// Returns the static PulseAudio / PipeWire environment variable pairs that a
/// Linux desktop host should apply *before* the very first `PlatformAudio::new()`
/// call (never overwriting explicit user overrides).
///
/// - [`AudioRole::NonDuckingMedia`] yields non-`phone` properties
///   (`PULSE_PROP_media.role=game` and `PIPEWIRE_PROPS={ media.role = Game }`).
/// - [`AudioRole::SystemCallMode`] yields an empty slice.
pub fn linux_audio_role_env_vars(role: AudioRole) -> &'static [(&'static str, &'static str)] {
    match role {
        AudioRole::NonDuckingMedia => &[
            ("PULSE_PROP_media.role", "game"),
            ("PIPEWIRE_PROPS", "{ media.role = Game }"),
        ],
        AudioRole::SystemCallMode => &[],
    }
}

/// Resolves the truthful [`ActiveAecMode`] from effective voice-processing
/// options and whether the active audio backend reports hardware AEC support.
///
/// Always returns [`ActiveAecMode::None`] when `effective_echo_cancellation`
/// is `false` (`music_hifi`, `hi_res_audio`, or user-disabled AEC), avoiding
/// `livekit-0.15.0`'s `PlatformAudio::active_aec_type()` bug on desktop.
pub fn resolve_active_aec_mode(
    effective_echo_cancellation: bool,
    hardware_aec_available: bool,
) -> ActiveAecMode {
    if !effective_echo_cancellation {
        ActiveAecMode::None
    } else if hardware_aec_available {
        ActiveAecMode::Hardware
    } else {
        ActiveAecMode::SoftwareAec3
    }
}

/// Returns `true` when either selected input or output device ID carries a
/// concrete normalized WASAPI MMDevice endpoint identifier.
#[allow(dead_code)]
pub(crate) fn is_wasapi_endpoint_pinned(input_id: Option<&str>, output_id: Option<&str>) -> bool {
    input_id.is_some_and(|id| extract_wasapi_endpoint_id(id).is_some())
        || output_id.is_some_and(|id| extract_wasapi_endpoint_id(id).is_some())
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
    #[serde(default = "default_true")]
    pub auto_reconnect: bool,
    #[serde(default)]
    pub force_relay: bool,
    /// Optional user-selected target Opus bitrate in bps (`12_000..=510_000`, default `128_000`).
    #[serde(default)]
    pub target_bitrate_bps: Option<u64>,
    /// Enables Hi-Res audio publish options (`48 kHz`, stereo, `dtx: false`, `red: true`, `in_band_fec: true`).
    #[serde(default)]
    pub hi_res_audio: bool,
    /// Desktop audio session role (`non_ducking_media` by default for backward compatibility).
    #[serde(default)]
    pub audio_role: AudioRole,
}

impl VoiceMediaOptions {
    /// Returns the effective ICE transport policy derived from `force_relay`.
    pub fn ice_transport_policy(&self) -> IceTransportPolicy {
        if self.force_relay {
            IceTransportPolicy::Relay
        } else {
            IceTransportPolicy::All
        }
    }

    /// Returns whether speech-only post-VAD AGC should run for these options.
    /// Automatically bypassed in Hi-Res Audio and `music_hifi` channel profiles.
    pub fn effective_post_vad_agc(&self) -> bool {
        self.auto_gain_control
            && !self.hi_res_audio
            && self.audio_profile != AudioProfile::MusicHiFi
    }

    /// Returns whether WebRTC capture echo cancellation / noise suppression should run.
    pub fn effective_voice_processing(&self) -> (bool, bool) {
        if self.hi_res_audio || self.audio_profile == AudioProfile::MusicHiFi {
            (false, false)
        } else {
            (self.echo_cancellation, self.noise_suppression)
        }
    }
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
            auto_reconnect: true,
            force_relay: false,
            target_bitrate_bps: None,
            hi_res_audio: false,
            audio_role: AudioRole::default(),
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub voice_node_region: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_region: Option<String>,
    #[serde(default)]
    pub stream_split: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub live_room_name: Option<String>,
}

/// Connection parameters returned by `POST /api/v1/channels/{id}/live/token`
/// for joining an independent secondary Live-Stream room on a split media node.
///
/// The custom [`fmt::Debug`] implementation redacts `token` and strips URL
/// userinfo/query strings so secrets are never written to logs.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StreamRoomJoinParams {
    pub url: String,
    pub token: String,
    #[serde(default)]
    pub channel_id: String,
    pub room_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_region: Option<String>,
    #[serde(default)]
    pub identity: String,
    #[serde(default)]
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub role: Option<String>,
}

impl fmt::Debug for StreamRoomJoinParams {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let safe_url = channel_switch::sanitize_switch_error(&self.url);
        f.debug_struct("StreamRoomJoinParams")
            .field("url", &safe_url)
            .field("token", &"[redacted]")
            .field("channel_id", &self.channel_id)
            .field("room_name", &self.room_name)
            .field("stream_node_id", &self.stream_node_id)
            .field("stream_node_region", &self.stream_node_region)
            .field("identity", &self.identity)
            .field("display_name", &self.display_name)
            .field("role", &self.role)
            .finish()
    }
}

/// Strictly redacted status snapshot for the secondary Live-Stream room.
///
/// Never contains JWTs, raw tokens, WHIP stream keys, or URL query strings.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StreamRoomStatusSnapshot {
    pub state: VoiceConnectionState,
    pub stream_split: bool,
    pub stream_node_id: Option<String>,
    pub stream_node_region: Option<String>,
    pub room_name: Option<String>,
    pub last_error: Option<String>,
}

impl Default for StreamRoomStatusSnapshot {
    fn default() -> Self {
        Self {
            state: VoiceConnectionState::Disconnected,
            stream_split: false,
            stream_node_id: None,
            stream_node_region: None,
            room_name: None,
            last_error: None,
        }
    }
}

/// Returns the static wire label for a [`VoiceConnectionState`] without
/// exposing failure details or URLs.
pub(crate) fn stream_room_state_label(state: &VoiceConnectionState) -> &'static str {
    match state {
        VoiceConnectionState::Disconnected => "disconnected",
        VoiceConnectionState::Connecting => "connecting",
        VoiceConnectionState::Connected => "connected",
        VoiceConnectionState::Reconnecting { .. } => "reconnecting",
        VoiceConnectionState::Failed { .. } => "failed",
    }
}

/// Sanitizes stream-room errors by stripping URLs, query strings, userinfo,
/// JWTs, bearer headers, and stream keys before surfacing via snapshots or FFI.
pub(crate) fn sanitize_stream_room_error(raw: &str) -> String {
    if raw.trim().is_empty() {
        return "stream room operation failed".to_string();
    }
    let stage_clean = video_stage::sanitize_stage_error(raw);
    if stage_clean.trim().is_empty() {
        return "stream room operation failed".to_string();
    }
    let switch_clean = channel_switch::sanitize_switch_error(&stage_clean);
    if switch_clean.trim().is_empty() || switch_clean == "channel switch failed" {
        "stream room operation failed".to_string()
    } else {
        switch_clean
    }
}

/// Validates secondary Live-Stream room join parameters (`ws://` or `wss://`
/// URL, non-empty `room_name`, and non-empty `token`) without echoing secrets.
pub(crate) fn validate_stream_room_join_fields(
    url: &str,
    room_name: &str,
    token: &str,
) -> Result<(), VoiceError> {
    let url = url.trim();
    if !(url.starts_with("ws://") || url.starts_with("wss://")) {
        return Err(VoiceError::InvalidEndpoint(
            "stream room url must start with ws:// or wss://".to_string(),
        ));
    }
    if room_name.trim().is_empty() {
        return Err(VoiceError::InvalidEndpoint(
            "stream room_name must be non-empty".to_string(),
        ));
    }
    if token.trim().is_empty() {
        return Err(VoiceError::InvalidEndpoint(
            "stream room token must be non-empty".to_string(),
        ));
    }
    Ok(())
}

/// Validates secondary Live-Stream room join parameters without echoing secrets.
#[cfg_attr(not(feature = "livekit"), allow(dead_code))]
pub(crate) fn validate_stream_room_join_params(
    params: &StreamRoomJoinParams,
) -> Result<(), VoiceError> {
    validate_stream_room_join_fields(&params.url, &params.room_name, &params.token)
}

/// Returns `true` when a primary voice channel switch must deterministically
/// tear down any active secondary Live-Stream room.
pub(crate) fn should_teardown_stream_room_on_switch(
    same_server: bool,
    next: &VoiceJoinParams,
    active_stream_node_id: Option<&str>,
    active_stream_room_name: Option<&str>,
) -> bool {
    if !same_server || !next.stream_split {
        return true;
    }
    if next.stream_node_id.as_deref() != active_stream_node_id {
        return true;
    }
    if next.live_room_name.as_deref() != active_stream_room_name {
        return true;
    }
    false
}

/// Drop guard that volatile-zeroizes a sensitive `String` on every exit path,
/// including early returns, async cancellation, and panics.
#[cfg_attr(not(feature = "livekit"), allow(dead_code))]
pub(crate) struct ZeroizeStringGuard<'a>(&'a mut String);

#[cfg_attr(not(feature = "livekit"), allow(dead_code))]
impl<'a> ZeroizeStringGuard<'a> {
    pub(crate) fn new(secret: &'a mut String) -> Self {
        Self(secret)
    }

    pub(crate) fn as_str(&self) -> &str {
        self.0.as_str()
    }
}

impl Drop for ZeroizeStringGuard<'_> {
    fn drop(&mut self) {
        zeroize_string(self.0);
    }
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

/// Direction of an audio device (`input` for microphone, `output` for speaker/headset).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AudioDeviceKind {
    Input,
    Output,
}

/// Descriptor for an available audio input or output device.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioDeviceInfo {
    pub id: String,
    pub name: String,
    pub kind: AudioDeviceKind,
    pub index: usize,
    pub is_default: bool,
}

/// Snapshot of enumerated audio input/output devices and active selections.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioDeviceList {
    pub inputs: Vec<AudioDeviceInfo>,
    pub outputs: Vec<AudioDeviceInfo>,
    #[serde(default)]
    pub selected_input_id: Option<String>,
    #[serde(default)]
    pub selected_output_id: Option<String>,
    /// Optional diagnostic message when audio backend initialization or device
    /// enumeration failed. Omitted from JSON when `None` to preserve backward
    /// schema compatibility.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

/// Normalizes an optional device ID: trims whitespace and treats `None` or empty
/// strings as the OS default device (`None`).
pub(crate) fn normalize_audio_device_id(device_id: Option<&str>) -> Option<String> {
    device_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

/// Extracts a Windows WASAPI MMDevice endpoint ID (`{0.0.x.00000000}.{guid}`)
/// from either a raw WebRTC WASAPI ID or a WinRT `DeviceInformation.Id`
/// (`\\?\SWD#MMDEVAPI#{0.0.x.00000000}.{guid}#{interface-guid}`).
pub(crate) fn extract_wasapi_endpoint_id(device_id: &str) -> Option<&str> {
    let trimmed = device_id.trim();
    if trimmed.is_empty() {
        return None;
    }

    if trimmed.len() >= 5 && trimmed[..5].eq_ignore_ascii_case("{0.0.") && !trimmed.contains('#') {
        return Some(trimmed);
    }

    let mut segments = trimmed.split('#');
    while let Some(segment) = segments.next() {
        if segment.eq_ignore_ascii_case("MMDEVAPI") {
            let endpoint = segments.next()?.trim();
            if !endpoint.is_empty() {
                return Some(endpoint);
            }
            return None;
        }
    }

    None
}

/// Matches a requested device ID against enumerated devices using deterministic
/// priority:
/// 1. Exact ID match (after trimming whitespace)
/// 2. ASCII case-insensitive ID match (e.g. Windows GUID casing differences)
/// 3. Normalized WASAPI endpoint ID match (`SWD#MMDEVAPI#...` <-> `{0.0.x...}.{guid}`)
/// 4. ASCII case-insensitive display name fallback
pub(crate) fn match_audio_device_index<T, FId, FName>(
    devices: &[T],
    requested_id: &str,
    id_fn: FId,
    name_fn: FName,
) -> Option<usize>
where
    FId: Fn(&T) -> &str,
    FName: Fn(&T) -> &str,
{
    let req = requested_id.trim();
    if req.is_empty() {
        return None;
    }

    if let Some(idx) = devices.iter().position(|d| id_fn(d).trim() == req) {
        return Some(idx);
    }

    if let Some(idx) = devices
        .iter()
        .position(|d| id_fn(d).trim().eq_ignore_ascii_case(req))
    {
        return Some(idx);
    }

    if let Some(req_endpoint) = extract_wasapi_endpoint_id(req) {
        if let Some(idx) = devices.iter().position(|d| {
            let candidate_id = id_fn(d).trim();
            extract_wasapi_endpoint_id(candidate_id)
                .unwrap_or(candidate_id)
                .eq_ignore_ascii_case(req_endpoint)
        }) {
            return Some(idx);
        }
    }

    devices
        .iter()
        .position(|d| name_fn(d).trim().eq_ignore_ascii_case(req))
}

/// Formats a descriptive [`VoiceError::Transport`] message for audio backend
/// initialization or device switching failures.
pub(crate) fn format_audio_device_error(
    kind: AudioDeviceKind,
    operation: &str,
    requested_id: Option<&str>,
    detail: impl std::fmt::Display,
) -> VoiceError {
    let direction = match kind {
        AudioDeviceKind::Input => "input",
        AudioDeviceKind::Output => "output",
    };
    match requested_id {
        Some(id) => VoiceError::Transport(format!(
            "audio {direction} device {operation} failed for '{id}': {detail}"
        )),
        None => VoiceError::Transport(format!(
            "audio {direction} device {operation} failed (system default): {detail}"
        )),
    }
}

/// Formats a descriptive [`VoiceError::Transport`] message when a requested
/// audio device cannot be located among enumerated devices.
pub(crate) fn format_audio_device_not_found_error(
    kind: AudioDeviceKind,
    requested_id: &str,
    available_count: usize,
) -> VoiceError {
    let detail = if available_count == 0 {
        "device not found (0 devices enumerated by audio backend)".to_string()
    } else {
        format!("device not found among {available_count} enumerated device(s)")
    };
    format_audio_device_error(kind, "lookup", Some(requested_id), detail)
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

    /// Turns microphone noise suppression on or off, now and for later sessions.
    fn set_noise_suppression_enabled(&mut self, enabled: bool);

    /// Returns which noise suppressor is processing microphone audio right now.
    fn noise_suppression_status(&self) -> live_capture::NoiseSuppressionStatus;

    /// Disconnects from the active voice room.
    fn disconnect(&mut self) -> Result<(), VoiceError>;

    /// Updates the local microphone mute state.
    fn set_muted(&mut self, muted: bool) -> Result<(), VoiceError>;

    /// Updates the local output deafen state.
    fn set_deafened(&mut self, deafened: bool) -> Result<(), VoiceError>;

    /// Returns the active media options.
    fn media_options(&self) -> VoiceMediaOptions;

    /// Updates connection policy options (`auto_reconnect` and diagnostic `force_relay`).
    /// Implementations apply these on the next `connect(...)` call.
    fn set_connection_options(
        &mut self,
        _auto_reconnect: bool,
        _force_relay: bool,
    ) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Updates user-selectable audio quality options (`target_bitrate_bps`,
    /// `hi_res_audio`, and speech-only post-VAD `auto_gain_control`).
    /// Connected transports republish when encoding parameters change.
    fn set_audio_quality(
        &mut self,
        _target_bitrate_bps: Option<u64>,
        _hi_res_audio: bool,
        _auto_gain_control: bool,
    ) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Returns the configured session [`AudioRole`].
    fn audio_role(&self) -> AudioRole {
        self.media_options().audio_role
    }

    /// Updates the session [`AudioRole`] (defaults to no-op for external implementors).
    fn set_audio_role(&mut self, _role: AudioRole) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Returns a strictly redacted [`AudioRoleStatus`] snapshot.
    fn audio_role_status(&self) -> AudioRoleStatus {
        let opts = self.media_options();
        let effective_aec = opts.effective_voice_processing().0;
        let active_aec_mode = if matches!(self.state(), VoiceConnectionState::Connected) {
            resolve_active_aec_mode(effective_aec, false)
        } else {
            ActiveAecMode::None
        };
        AudioRoleStatus {
            audio_role: opts.audio_role,
            applied_mechanism: if opts.audio_role == AudioRole::SystemCallMode {
                "system_call_mode".to_string()
            } else {
                "default".to_string()
            },
            linux_pre_adm_env_applied: false,
            windows_endpoint_pinned: false,
            active_aec_mode,
            effective_echo_cancellation: effective_aec,
        }
    }

    /// Returns the current participant roster known to the transport.
    fn participants(&self) -> Vec<ParticipantState>;

    /// Returns the latest audio QoS metrics when connected.
    fn qos_stats(&self) -> Option<AudioQoSStats>;

    /// Performs a fast channel switch using newly issued join parameters.
    fn fast_switch_channel(&mut self, params: VoiceJoinParams) -> Result<(), VoiceError>;

    /// Connects an independent secondary Live-Stream room on a split media node.
    ///
    /// Implementations must never start microphone capture (`start_recording`)
    /// for the secondary stream room, must preserve the active primary voice
    /// session if connecting fails, and must scrub `params.token` on every exit.
    fn connect_stream_room(&mut self, mut params: StreamRoomJoinParams) -> Result<(), VoiceError> {
        zeroize_string(&mut params.token);
        Err(VoiceError::Unsupported(
            "secondary stream room is not supported by this transport".to_string(),
        ))
    }

    /// Disconnects the secondary Live-Stream room without disturbing the active
    /// primary voice session. Idempotent when already disconnected.
    fn disconnect_stream_room(&mut self) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Returns a strictly redacted status snapshot of the secondary Live-Stream room.
    fn stream_room_status(&self) -> StreamRoomStatusSnapshot {
        StreamRoomStatusSnapshot::default()
    }

    /// Enumerates available audio input and output devices along with the
    /// currently selected device IDs.
    fn list_audio_devices(&self) -> AudioDeviceList {
        AudioDeviceList::default()
    }

    /// Selects the preferred audio input (microphone) device by ID.
    /// Passing `None` or an empty string resets to the system default device.
    fn set_input_device(&mut self, device_id: Option<&str>) -> Result<(), VoiceError> {
        let _ = device_id;
        Err(VoiceError::Unsupported(
            "audio input device selection is not supported by this transport".to_string(),
        ))
    }

    /// Selects the preferred audio output (speaker/headset) device by ID.
    /// Passing `None` or an empty string resets to the system default device.
    fn set_output_device(&mut self, device_id: Option<&str>) -> Result<(), VoiceError> {
        let _ = device_id;
        Err(VoiceError::Unsupported(
            "audio output device selection is not supported by this transport".to_string(),
        ))
    }

    /// Acquires a local-only microphone preview lease (zero room uplink).
    /// Returns `Ok(true)` on the `0 -> 1` transition that should start capture.
    fn start_local_mic_preview(&mut self) -> Result<bool, VoiceError> {
        Ok(false)
    }

    /// Releases a local-only microphone preview lease.
    /// Returns `Ok(true)` on the `1 -> 0` transition that should stop capture.
    fn stop_local_mic_preview(&mut self) -> Result<bool, VoiceError> {
        Ok(false)
    }

    /// Whether a local-only microphone preview lease is currently active.
    fn is_local_mic_preview_active(&self) -> bool {
        false
    }

    /// Returns the normalized local-only microphone preview level in `[0.0, 1.0]`.
    fn local_mic_preview_level(&self) -> f32 {
        0.0
    }

    /// Returns the latest pre-mute normalized local input monitor level in `[0.0, 1.0]`.
    ///
    /// Distinct from uplink-gated `local_audio_level`: stays live while muted or
    /// deafened when pre-mute capture/monitor frames are observed, and returns
    /// `0.0` when disconnected, silent, or stale (> [`AUDIO_PCM_STALE_MS`]).
    fn local_input_monitor_level(&self) -> f32 {
        0.0
    }

    /// Returns the calibrated pre-mute local input monitor level in dBFS (`[-60.0, 0.0]`),
    /// matching [`Self::local_input_monitor_level`] (`-60.0` when disconnected or silent).
    fn local_input_monitor_dbfs(&self) -> f32 {
        METER_FLOOR_DBFS
    }

    /// Feeds a host-observed pre-mute normalized input level in `[0.0, 1.0]`
    /// into the local-only monitor meter without affecting uplink audio or
    /// speaking indicators.
    ///
    /// Note: in `webrtc-sys` v0.4.2, `NativeAudioStream` cannot attach to an
    /// `RtcAudioSource::Device` local audio track to pull Platform ADM capture
    /// PCM frames during a LiveKit call; host monitors should use this method
    /// or [`Self::observe_local_input_monitor_pcm_i16`].
    fn observe_local_input_monitor_level(&self, _raw_level: f32) {}

    /// Feeds a host-observed pre-mute PCM16 frame into the local-only monitor
    /// meter without affecting uplink audio or speaking indicators.
    fn observe_local_input_monitor_pcm_i16(&self, _samples: &[i16]) {}

    /// Configures server-side mixed downlink audio for the current or upcoming
    /// voice session without altering [`VoiceJoinParams`].
    ///
    /// Note: warm channel switches reset per-room audio-mix state; callers must
    /// invoke `configure_audio_mix` again for the target room's token (or pass
    /// `audio_mix` in `mumbo_voice_switch_connect`).
    fn configure_audio_mix(
        &mut self,
        _config: audio_mix::AudioMixSessionConfig,
    ) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Resets per-session audio-mix state and clears any queued actions (used
    /// when rolling back a pre-connect configuration after a failed connect).
    fn reset_audio_mix(&mut self) {}

    /// Feeds an [`audio_mix::AudioMixEvent`] into the transport's audio-mix
    /// coordinator using the transport's monotonic clock.
    fn push_audio_mix_event(&mut self, _event: audio_mix::AudioMixEvent) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Feeds an [`audio_mix::AudioMixEvent`] at an explicit monotonic timestamp
    /// `now_ms` (for deterministic offline testing without sleeping).
    fn push_audio_mix_event_at(
        &mut self,
        event: audio_mix::AudioMixEvent,
        _now_ms: u64,
    ) -> Result<(), VoiceError> {
        self.push_audio_mix_event(event)
    }

    /// Drains pending [`audio_mix::AudioMixAction`]s queued by the audio-mix
    /// coordinator for the host to execute.
    fn drain_audio_mix_actions(&mut self) -> Vec<audio_mix::AudioMixAction> {
        Vec::new()
    }

    /// Returns a strictly redacted [`audio_mix::AudioMixStatus`] snapshot.
    /// Never contains tokens or join secrets.
    fn audio_mix_status(&self) -> audio_mix::AudioMixStatus {
        audio_mix::AudioMixStatus::default()
    }
}

/// Lock-free pre-mute input monitor meter with monotonic staleness decay.
#[derive(Debug)]
struct LocalInputMonitorMeter {
    origin: std::time::Instant,
    meter: AtomicAudioMeter,
}

impl Clone for LocalInputMonitorMeter {
    fn clone(&self) -> Self {
        let cloned = Self {
            origin: self.origin,
            meter: AtomicAudioMeter::new(),
        };
        let snap = self.meter.snapshot();
        if snap.has_pcm {
            cloned.meter.observe_level(snap.level, snap.last_pcm_ms);
        }
        cloned
    }
}

impl LocalInputMonitorMeter {
    fn new() -> Self {
        Self {
            origin: std::time::Instant::now(),
            meter: AtomicAudioMeter::new(),
        }
    }

    fn now_ms(&self) -> u64 {
        (std::time::Instant::now()
            .saturating_duration_since(self.origin)
            .as_millis() as u64)
            .max(1)
    }

    fn reset(&self) {
        self.meter.reset();
    }

    fn observe_level(&self, raw_level: f32) {
        self.meter.observe_level(raw_level, self.now_ms());
    }

    fn observe_pcm_i16(&self, samples: &[i16]) {
        if samples.is_empty() {
            return;
        }
        self.meter.observe_pcm_i16(samples, self.now_ms());
    }

    fn fresh_level(&self) -> f32 {
        self.meter.fresh_level(self.now_ms())
    }
}

/// Join/leave notification recorded by [`MockVoiceTransport`] for participant
/// filtering regression tests.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MockParticipantNotification {
    Joined(String),
    Left(String),
}

/// Offline in-memory [`VoiceTransport`] implementation for desktop development
/// and deterministic unit/UI testing.
#[derive(Debug, Clone)]
pub struct MockVoiceTransport {
    state: VoiceConnectionState,
    active_join: Option<VoiceJoinParams>,
    options: VoiceMediaOptions,
    participants: Vec<ParticipantState>,
    participant_notifications: Vec<MockParticipantNotification>,
    qos: Option<AudioQoSStats>,
    available_inputs: Vec<AudioDeviceInfo>,
    available_outputs: Vec<AudioDeviceInfo>,
    selected_input_id: Option<String>,
    selected_output_id: Option<String>,
    reconnect_policy: ReconnectPolicy,
    mic_preview: LocalMicPreviewController,
    local_input_monitor: LocalInputMonitorMeter,
    noise_suppression_enabled: bool,
    room_generation: u64,
    switch_coordinator: std::sync::Arc<std::sync::Mutex<channel_switch::ChannelSwitchCoordinator>>,
    stream_room_state: VoiceConnectionState,
    stream_room_url: Option<String>,
    stream_room_name: Option<String>,
    stream_room_node_id: Option<String>,
    stream_room_node_region: Option<String>,
    stream_room_last_error: Option<String>,
    stream_room_generation: u64,
    stream_room_fail_next_error: Option<String>,
    cold_teardown_count: u64,
    recording_start_count: u64,
    audio_mix: audio_mix::AudioMixCoordinator,
    audio_mix_actions: Vec<audio_mix::AudioMixAction>,
    audio_mix_origin: std::time::Instant,
    subscribed_direct_tracks: std::collections::BTreeSet<String>,
    mix_track_last_level: f32,
}

impl Default for MockVoiceTransport {
    fn default() -> Self {
        Self::new()
    }
}

impl MockVoiceTransport {
    /// Creates a disconnected mock transport with default media, mock audio
    /// devices, and reconnect settings.
    pub fn new() -> Self {
        Self {
            state: VoiceConnectionState::Disconnected,
            active_join: None,
            options: VoiceMediaOptions::default(),
            participants: Vec::new(),
            participant_notifications: Vec::new(),
            qos: None,
            available_inputs: vec![AudioDeviceInfo {
                id: "mock-input-default".to_string(),
                name: "Default Microphone".to_string(),
                kind: AudioDeviceKind::Input,
                index: 0,
                is_default: true,
            }],
            available_outputs: vec![AudioDeviceInfo {
                id: "mock-output-default".to_string(),
                name: "Default Speakers".to_string(),
                kind: AudioDeviceKind::Output,
                index: 0,
                is_default: true,
            }],
            selected_input_id: None,
            selected_output_id: None,
            reconnect_policy: ReconnectPolicy::default(),
            mic_preview: LocalMicPreviewController::new(),
            local_input_monitor: LocalInputMonitorMeter::new(),
            noise_suppression_enabled: true,
            room_generation: 0,
            switch_coordinator: std::sync::Arc::new(std::sync::Mutex::new(
                channel_switch::ChannelSwitchCoordinator::new(),
            )),
            stream_room_state: VoiceConnectionState::Disconnected,
            stream_room_url: None,
            stream_room_name: None,
            stream_room_node_id: None,
            stream_room_node_region: None,
            stream_room_last_error: None,
            stream_room_generation: 0,
            stream_room_fail_next_error: None,
            cold_teardown_count: 0,
            recording_start_count: 0,
            audio_mix: audio_mix::AudioMixCoordinator::default(),
            audio_mix_actions: Vec::new(),
            audio_mix_origin: std::time::Instant::now(),
            subscribed_direct_tracks: std::collections::BTreeSet::new(),
            mix_track_last_level: 0.0,
        }
    }

    fn audio_mix_now_ms(&self) -> u64 {
        self.audio_mix_origin.elapsed().as_millis() as u64
    }

    fn is_hidden_mixer_identity(&self, identity: &str) -> bool {
        audio_mix::is_mixer_identity(identity, self.audio_mix.mixer_identity())
            || audio_mix::is_mixer_identity(identity, audio_mix::DEFAULT_MIXER_IDENTITY)
    }

    fn apply_mock_audio_mix_actions(&mut self, actions: Vec<audio_mix::AudioMixAction>) {
        for action in &actions {
            match action {
                audio_mix::AudioMixAction::SubscribeDirect { identity } => {
                    self.subscribed_direct_tracks.insert(identity.clone());
                }
                audio_mix::AudioMixAction::UnsubscribeDirect { identity } => {
                    self.subscribed_direct_tracks.remove(identity);
                }
                _ => {}
            }
        }
        self.audio_mix_actions.extend(actions);
    }

    /// Returns the set of remote human identities whose raw microphone tracks
    /// are currently subscribed in this mock transport.
    pub fn subscribed_direct_tracks(&self) -> &std::collections::BTreeSet<String> {
        &self.subscribed_direct_tracks
    }

    /// Returns a point-in-time subscription router derived from the mock
    /// transport's audio-mix coordinator.
    pub fn audio_mix_router(&self) -> audio_mix::AudioMixSubscriptionRouter {
        self.audio_mix.router()
    }

    /// Drains recorded participant join/leave notifications (hidden
    /// `mumbo-mixer` events are never emitted).
    pub fn drain_participant_notifications(&mut self) -> Vec<MockParticipantNotification> {
        std::mem::take(&mut self.participant_notifications)
    }

    /// Simulates a LiveKit `ParticipantConnected` event. If the participant is
    /// the hidden mixer service participant (`mumbo-mixer`), it is filtered out
    /// of `participants()` and join notifications and routed to
    /// `MixerPresence { present: true }` instead.
    pub fn simulate_participant_connected(&mut self, participant: ParticipantState, now_ms: u64) {
        if self.is_hidden_mixer_identity(&participant.identity) {
            let actions = self.audio_mix.handle_event(
                audio_mix::AudioMixEvent::MixerPresence { present: true },
                now_ms,
            );
            self.apply_mock_audio_mix_actions(actions);
            return;
        }
        let identity = participant.identity.clone();
        if let Some(existing) = self
            .participants
            .iter_mut()
            .find(|p| p.identity == participant.identity)
        {
            *existing = participant;
        } else {
            self.participants.push(participant);
        }
        self.participant_notifications
            .push(MockParticipantNotification::Joined(identity.clone()));
        let actions = self.audio_mix.handle_event(
            audio_mix::AudioMixEvent::RemoteParticipantJoined {
                identity: identity.clone(),
            },
            now_ms,
        );
        self.apply_mock_audio_mix_actions(actions);
        if self.audio_mix.effective_mode() == audio_mix::DownlinkAudioMode::Direct {
            self.subscribed_direct_tracks.insert(identity);
        }
    }

    /// Simulates a LiveKit `ParticipantDisconnected` event. Hidden mixer
    /// disconnects never emit leave notifications and instead feed
    /// `MixerPresence { present: false }`.
    pub fn simulate_participant_disconnected(&mut self, identity: &str, now_ms: u64) {
        if self.is_hidden_mixer_identity(identity) {
            let actions = self.audio_mix.handle_event(
                audio_mix::AudioMixEvent::MixerPresence { present: false },
                now_ms,
            );
            self.apply_mock_audio_mix_actions(actions);
            return;
        }
        self.participants.retain(|p| p.identity != identity);
        self.subscribed_direct_tracks.remove(identity);
        self.participant_notifications
            .push(MockParticipantNotification::Left(identity.to_string()));
        let actions = self.audio_mix.handle_event(
            audio_mix::AudioMixEvent::RemoteParticipantLeft {
                identity: identity.to_string(),
            },
            now_ms,
        );
        self.apply_mock_audio_mix_actions(actions);
    }

    /// Simulates observing decoded PCM energy on the server mix track
    /// (`mumbo-mix:<self>`). Mix track audio level must never attribute
    /// `is_speaking` or `audio_level` to any participant.
    pub fn simulate_mix_track_audio_level(&mut self, raw_level: f32) {
        self.mix_track_last_level = sanitize_audio_level(raw_level);
    }

    /// Simulates a LiveKit `RoomEvent::ActiveSpeakersChanged` report. Updates
    /// remote participants' `is_speaking` and `audio_level` identically in both
    /// Direct and Mixed mode (even when zero remote raw tracks are subscribed),
    /// clears absent remotes, and never lights up the local identity or mixer.
    pub fn simulate_active_speakers_changed(&mut self, speakers: &[(&str, f32)]) {
        let local_id = self.active_join.as_ref().map(|j| j.identity.as_str());
        let mut active = std::collections::HashMap::<&str, f32>::new();
        for &(id, level) in speakers {
            if local_id == Some(id) || self.is_hidden_mixer_identity(id) {
                continue;
            }
            active.insert(id, sanitize_audio_level(level));
        }
        let connected = matches!(self.state, VoiceConnectionState::Connected);
        let deafened = self.options.deafened;
        for p in &mut self.participants {
            if local_id == Some(p.identity.as_str()) {
                continue;
            }
            if !connected || deafened || p.is_muted {
                p.is_speaking = false;
                p.audio_level = 0.0;
            } else if let Some(&level) = active.get(p.identity.as_str()) {
                p.is_speaking = true;
                p.audio_level = level;
            } else {
                p.is_speaking = false;
                p.audio_level = 0.0;
            }
        }
    }

    /// Returns whether the active primary voice join configured split-node streaming.
    pub fn is_stream_split(&self) -> bool {
        self.active_join.as_ref().is_some_and(|j| j.stream_split)
    }

    /// Returns the monotonic generation counter for the secondary Live-Stream room.
    pub fn stream_room_generation(&self) -> u64 {
        self.stream_room_generation
    }

    /// Returns how many cross-node cold teardowns were executed on this mock transport.
    pub fn cold_teardown_count(&self) -> u64 {
        self.cold_teardown_count
    }

    /// Returns how many microphone recording sessions were started (always `0` for `stream_room`).
    pub fn recording_start_count(&self) -> u64 {
        self.recording_start_count
    }

    /// Injects a failure for the next [`VoiceTransport::connect_stream_room`] call
    /// to test Node B failure isolation and error redaction offline.
    #[cfg(test)]
    pub fn set_next_stream_room_error(&mut self, error: Option<String>) {
        self.stream_room_fail_next_error = error;
    }

    fn teardown_stream_room_state(&mut self) {
        self.stream_room_generation = self.stream_room_generation.wrapping_add(1);
        self.stream_room_state = VoiceConnectionState::Disconnected;
        self.stream_room_url = None;
        self.stream_room_name = None;
        self.stream_room_node_id = None;
        self.stream_room_node_region = None;
        self.stream_room_last_error = None;
    }

    /// Returns the shared [`channel_switch::ChannelSwitchCoordinator`] handle.
    pub fn switch_coordinator(
        &self,
    ) -> std::sync::Arc<std::sync::Mutex<channel_switch::ChannelSwitchCoordinator>> {
        std::sync::Arc::clone(&self.switch_coordinator)
    }

    /// Returns the monotonic room generation counter for this transport.
    pub fn room_generation(&self) -> u64 {
        self.room_generation
    }

    /// Starts or supersedes a warm channel switch transition (latest-wins).
    pub fn begin_warm_switch(
        &mut self,
        target_channel_id: &str,
        target_room_name: &str,
        target_server_url: &str,
    ) -> u64 {
        let same_server = self
            .active_join
            .as_ref()
            .is_some_and(|cur| channel_switch::is_same_server_origin(&cur.url, target_server_url));
        self.switch_coordinator
            .lock()
            .map(|mut coord| coord.begin(target_channel_id, target_room_name, same_server))
            .unwrap_or(0)
    }

    /// Returns whether `generation` matches the currently active switch.
    pub fn is_switch_generation_current(&self, generation: u64) -> bool {
        self.switch_coordinator
            .lock()
            .map(|coord| coord.is_current(generation))
            .unwrap_or(false)
    }

    /// Marks the active switch matching `generation` as failed with a redacted error.
    pub fn fail_warm_switch(&mut self, generation: u64, reason: &str) -> bool {
        self.switch_coordinator
            .lock()
            .map(|mut coord| coord.fail(generation, reason))
            .unwrap_or(false)
    }

    /// Cancels an active switch (`generation == 0` cancels the active switch).
    pub fn cancel_warm_switch(&mut self, generation: u64) -> bool {
        self.switch_coordinator
            .lock()
            .map(|mut coord| coord.cancel(generation))
            .unwrap_or(false)
    }

    /// Returns a strictly redacted snapshot of the latest switch transition.
    pub fn switch_status(&self) -> channel_switch::ChannelSwitchTransitionSnapshot {
        self.switch_coordinator
            .lock()
            .map(|coord| coord.snapshot())
            .unwrap_or_default()
    }

    /// Performs a generation-fenced warm channel switch on the mock transport.
    ///
    /// Returns `Ok(false)` as a safe no-op if `generation` is stale or cancelled,
    /// always zeroizing `params.token` before returning.
    pub fn switch_channel_warm(
        &mut self,
        generation: u64,
        mut params: VoiceJoinParams,
        mut options: VoiceMediaOptions,
    ) -> Result<bool, VoiceError> {
        let is_current = self
            .switch_coordinator
            .lock()
            .map(|coord| coord.is_current(generation))
            .unwrap_or(false);
        if !is_current {
            zeroize_string(&mut params.token);
            return Ok(false);
        }
        if params.url.trim().is_empty() || params.room_name.trim().is_empty() {
            zeroize_string(&mut params.token);
            let msg = "url and room_name must be non-empty".to_string();
            if let Ok(mut coord) = self.switch_coordinator.lock() {
                coord.fail(generation, &msg);
            }
            return Err(VoiceError::InvalidEndpoint(msg));
        }

        let same_server = matches!(self.state, VoiceConnectionState::Connected)
            && self
                .active_join
                .as_ref()
                .is_some_and(|cur| channel_switch::is_same_server_origin(&cur.url, &params.url));

        if let Ok(mut coord) = self.switch_coordinator.lock() {
            if !coord.advance(
                generation,
                channel_switch::ChannelSwitchPhase::ConnectingMedia,
                0.45,
                same_server,
            ) {
                zeroize_string(&mut params.token);
                return Ok(false);
            }
        }

        self.mic_preview.force_stop();

        if same_server {
            options.deafened |= self.options.deafened;
            options.muted |= self.options.muted || options.deafened;
        } else {
            if matches!(self.state, VoiceConnectionState::Connected) {
                self.cold_teardown_count = self.cold_teardown_count.wrapping_add(1);
            }
            options.muted |= options.deafened;
        }

        if should_teardown_stream_room_on_switch(
            same_server,
            &params,
            self.stream_room_node_id.as_deref(),
            self.stream_room_name.as_deref(),
        ) {
            self.teardown_stream_room_state();
        }

        if let Some(mut old) = self.active_join.take() {
            zeroize_string(&mut old.token);
        }
        zeroize_string(&mut params.token);

        let local = ParticipantState {
            identity: params.identity.clone(),
            display_name: params.display_name.clone(),
            is_muted: options.muted,
            is_speaking: false,
            is_deafened: options.deafened,
            audio_level: 0.0,
        };

        self.room_generation = self.room_generation.wrapping_add(1);
        self.audio_mix = audio_mix::AudioMixCoordinator::new(params.identity.clone());
        self.audio_mix_actions.clear();
        let e2ee_active = options.e2ee_enabled
            || options.e2ee_mode != "none"
            || options.e2ee_config.as_ref().is_some_and(|c| c.enabled);
        if e2ee_active {
            let now_ms = self.audio_mix_now_ms();
            let actions = self.audio_mix.enforce_e2ee_lock(now_ms);
            self.apply_mock_audio_mix_actions(actions);
        }
        self.options = options;
        self.active_join = Some(params);
        self.participants = vec![local];
        self.participant_notifications.clear();
        self.subscribed_direct_tracks.clear();
        self.mix_track_last_level = 0.0;
        self.qos = Some(AudioQoSStats {
            rtt_ms: 18,
            jitter_ms: 2.5,
            packet_loss_pct: 0.0,
            bitrate_kbps: 48,
            frames_lost: 0,
        });
        self.state = VoiceConnectionState::Connected;

        if let Ok(mut coord) = self.switch_coordinator.lock() {
            coord.advance(
                generation,
                channel_switch::ChannelSwitchPhase::Finalizing,
                0.85,
                same_server,
            );
            coord.complete(generation, same_server);
        }
        Ok(true)
    }

    /// Replaces the simulated audio input and output device lists.
    pub fn set_available_audio_devices(
        &mut self,
        inputs: Vec<AudioDeviceInfo>,
        outputs: Vec<AudioDeviceInfo>,
    ) {
        self.available_inputs = inputs;
        self.available_outputs = outputs;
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

    /// Replaces the simulated participant list (filtering out any hidden mixer
    /// service participant).
    pub fn set_participants(&mut self, participants: Vec<ParticipantState>) {
        self.participants = participants
            .into_iter()
            .filter(|p| !self.is_hidden_mixer_identity(&p.identity))
            .collect();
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
            if self.options.muted || self.options.deafened {
                local.is_speaking = false;
                local.audio_level = 0.0;
            }
        }
    }
}

impl VoiceTransport for MockVoiceTransport {
    fn set_noise_suppression_enabled(&mut self, enabled: bool) {
        self.noise_suppression_enabled = enabled;
    }

    fn noise_suppression_status(&self) -> live_capture::NoiseSuppressionStatus {
        live_capture::NoiseSuppressionStatus::idle(self.noise_suppression_enabled)
    }

    fn state(&self) -> VoiceConnectionState {
        self.state.clone()
    }

    fn connect(
        &mut self,
        params: VoiceJoinParams,
        mut options: VoiceMediaOptions,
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

        // Safely tear down any local-only mic preview lease before joining an active call.
        self.mic_preview.force_stop();
        self.local_input_monitor.reset();
        self.teardown_stream_room_state();

        options.deafened |= self.options.deafened;
        options.muted |= self.options.muted || options.deafened;

        let local = ParticipantState {
            identity: params.identity.clone(),
            display_name: params.display_name.clone(),
            is_muted: options.muted,
            is_speaking: false,
            is_deafened: options.deafened,
            audio_level: 0.0,
        };

        self.room_generation = self.room_generation.wrapping_add(1);
        let e2ee_active = options.e2ee_enabled
            || options.e2ee_mode != "none"
            || options.e2ee_config.as_ref().is_some_and(|c| c.enabled);
        self.audio_mix.set_own_identity(params.identity.clone());
        if e2ee_active {
            let now_ms = self.audio_mix_now_ms();
            let actions = self.audio_mix.enforce_e2ee_lock(now_ms);
            self.apply_mock_audio_mix_actions(actions);
        }
        self.options = options;
        self.active_join = Some(params);
        self.participants = vec![local];
        self.participant_notifications.clear();
        self.subscribed_direct_tracks.clear();
        self.mix_track_last_level = 0.0;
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
        self.room_generation = self.room_generation.wrapping_add(1);
        self.teardown_stream_room_state();
        if let Ok(mut coord) = self.switch_coordinator.lock() {
            coord.invalidate_for_disconnect();
        }
        self.state = VoiceConnectionState::Disconnected;
        self.options.e2ee_enabled = false;
        self.options.e2ee_mode = "none".to_string();
        self.options.e2ee_config = None;
        if let Some(mut old) = self.active_join.take() {
            zeroize_string(&mut old.token);
        }
        self.participants.clear();
        self.participant_notifications.clear();
        self.subscribed_direct_tracks.clear();
        self.mix_track_last_level = 0.0;
        self.audio_mix = audio_mix::AudioMixCoordinator::default();
        self.audio_mix_actions.clear();
        self.local_input_monitor.reset();
        self.qos = None;
        Ok(())
    }

    fn set_muted(&mut self, muted: bool) -> Result<(), VoiceError> {
        let effective_muted = muted || self.options.deafened;
        self.options.muted = effective_muted;
        self.sync_local_participant();
        Ok(())
    }

    fn set_deafened(&mut self, deafened: bool) -> Result<(), VoiceError> {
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

    fn set_connection_options(
        &mut self,
        auto_reconnect: bool,
        force_relay: bool,
    ) -> Result<(), VoiceError> {
        self.options.auto_reconnect = auto_reconnect;
        self.options.force_relay = force_relay;
        Ok(())
    }

    fn set_audio_quality(
        &mut self,
        target_bitrate_bps: Option<u64>,
        hi_res_audio: bool,
        auto_gain_control: bool,
    ) -> Result<(), VoiceError> {
        self.options.target_bitrate_bps = target_bitrate_bps.map(clamp_bitrate_bps);
        self.options.hi_res_audio = hi_res_audio;
        self.options.auto_gain_control = auto_gain_control;
        Ok(())
    }

    fn audio_role(&self) -> AudioRole {
        self.options.audio_role
    }

    fn set_audio_role(&mut self, role: AudioRole) -> Result<(), VoiceError> {
        self.options.audio_role = role;
        Ok(())
    }

    fn audio_role_status(&self) -> AudioRoleStatus {
        let effective_aec = self.options.effective_voice_processing().0;
        let active_aec_mode = if matches!(self.state, VoiceConnectionState::Connected) {
            resolve_active_aec_mode(effective_aec, false)
        } else {
            ActiveAecMode::None
        };
        AudioRoleStatus {
            audio_role: self.options.audio_role,
            applied_mechanism: if self.options.audio_role == AudioRole::SystemCallMode {
                "system_call_mode".to_string()
            } else {
                "mock".to_string()
            },
            linux_pre_adm_env_applied: false,
            windows_endpoint_pinned: is_wasapi_endpoint_pinned(
                self.selected_input_id.as_deref(),
                self.selected_output_id.as_deref(),
            ),
            active_aec_mode,
            effective_echo_cancellation: effective_aec,
        }
    }

    fn participants(&self) -> Vec<ParticipantState> {
        self.participants
            .iter()
            .filter(|p| !self.is_hidden_mixer_identity(&p.identity))
            .cloned()
            .collect()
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

        // Safely tear down any local-only mic preview lease before joining an active call.
        self.mic_preview.force_stop();

        let same_server = self
            .active_join
            .as_ref()
            .is_some_and(|cur| channel_switch::is_same_server_origin(&cur.url, &params.url));
        if !same_server {
            self.cold_teardown_count = self.cold_teardown_count.wrapping_add(1);
        }
        if should_teardown_stream_room_on_switch(
            same_server,
            &params,
            self.stream_room_node_id.as_deref(),
            self.stream_room_name.as_deref(),
        ) {
            self.teardown_stream_room_state();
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

    fn connect_stream_room(&mut self, mut params: StreamRoomJoinParams) -> Result<(), VoiceError> {
        let mut token = std::mem::take(&mut params.token);
        let token_guard = ZeroizeStringGuard::new(&mut token);
        if let Err(err) =
            validate_stream_room_join_fields(&params.url, &params.room_name, token_guard.as_str())
        {
            let sanitized = sanitize_stream_room_error(&err.to_string());
            if !matches!(self.stream_room_state, VoiceConnectionState::Connected) {
                self.stream_room_state = VoiceConnectionState::Failed {
                    reason: sanitized.clone(),
                };
                self.stream_room_url = None;
                self.stream_room_name = None;
                self.stream_room_node_id = None;
                self.stream_room_node_region = None;
                self.stream_room_last_error = Some(sanitized.clone());
            }
            return Err(VoiceError::InvalidEndpoint(sanitized));
        }

        if let Some(raw_err) = self.stream_room_fail_next_error.take() {
            let sanitized = sanitize_stream_room_error(&raw_err);
            self.stream_room_generation = self.stream_room_generation.wrapping_add(1);
            self.stream_room_state = VoiceConnectionState::Failed {
                reason: sanitized.clone(),
            };
            self.stream_room_url = None;
            self.stream_room_name = None;
            self.stream_room_node_id = None;
            self.stream_room_node_region = None;
            self.stream_room_last_error = Some(sanitized.clone());
            return Err(VoiceError::Transport(sanitized));
        }

        // Bump generation before replacing any prior stream room while keeping
        // primary Voice state and zero-capture invariant untouched.
        self.stream_room_generation = self.stream_room_generation.wrapping_add(1);
        self.stream_room_url = Some(params.url);
        self.stream_room_name = Some(params.room_name);
        self.stream_room_node_id = params.stream_node_id;
        self.stream_room_node_region = params.stream_node_region;
        self.stream_room_last_error = None;
        self.stream_room_state = VoiceConnectionState::Connected;
        drop(token_guard);
        Ok(())
    }

    fn disconnect_stream_room(&mut self) -> Result<(), VoiceError> {
        self.teardown_stream_room_state();
        Ok(())
    }

    fn stream_room_status(&self) -> StreamRoomStatusSnapshot {
        let primary_split = self.active_join.as_ref().is_some_and(|j| j.stream_split);
        let stream_split =
            primary_split || matches!(self.stream_room_state, VoiceConnectionState::Connected);
        StreamRoomStatusSnapshot {
            state: self.stream_room_state.clone(),
            stream_split,
            stream_node_id: self.stream_room_node_id.clone(),
            stream_node_region: self.stream_room_node_region.clone(),
            room_name: self.stream_room_name.clone(),
            last_error: self.stream_room_last_error.clone(),
        }
    }

    fn list_audio_devices(&self) -> AudioDeviceList {
        AudioDeviceList {
            inputs: self.available_inputs.clone(),
            outputs: self.available_outputs.clone(),
            selected_input_id: self.selected_input_id.clone(),
            selected_output_id: self.selected_output_id.clone(),
            error: None,
        }
    }

    fn set_input_device(&mut self, device_id: Option<&str>) -> Result<(), VoiceError> {
        let normalized = normalize_audio_device_id(device_id);
        let canonical = match normalized.as_deref() {
            Some(id) => {
                let idx = match_audio_device_index(
                    &self.available_inputs,
                    id,
                    |d| d.id.as_str(),
                    |d| d.name.as_str(),
                )
                .ok_or_else(|| {
                    format_audio_device_not_found_error(
                        AudioDeviceKind::Input,
                        id,
                        self.available_inputs.len(),
                    )
                })?;
                Some(self.available_inputs[idx].id.clone())
            }
            None => None,
        };
        self.selected_input_id = canonical;
        self.mic_preview
            .set_input_device(self.selected_input_id.as_deref());
        Ok(())
    }

    fn set_output_device(&mut self, device_id: Option<&str>) -> Result<(), VoiceError> {
        let normalized = normalize_audio_device_id(device_id);
        let canonical = match normalized.as_deref() {
            Some(id) => {
                let idx = match_audio_device_index(
                    &self.available_outputs,
                    id,
                    |d| d.id.as_str(),
                    |d| d.name.as_str(),
                )
                .ok_or_else(|| {
                    format_audio_device_not_found_error(
                        AudioDeviceKind::Output,
                        id,
                        self.available_outputs.len(),
                    )
                })?;
                Some(self.available_outputs[idx].id.clone())
            }
            None => None,
        };
        self.selected_output_id = canonical;
        Ok(())
    }

    fn start_local_mic_preview(&mut self) -> Result<bool, VoiceError> {
        Ok(self.mic_preview.acquire())
    }

    fn stop_local_mic_preview(&mut self) -> Result<bool, VoiceError> {
        Ok(self.mic_preview.release())
    }

    fn is_local_mic_preview_active(&self) -> bool {
        self.mic_preview.is_active()
    }

    fn local_mic_preview_level(&self) -> f32 {
        self.mic_preview.level()
    }

    fn local_input_monitor_level(&self) -> f32 {
        if !matches!(self.state, VoiceConnectionState::Connected) {
            return 0.0;
        }
        self.local_input_monitor.fresh_level()
    }

    fn local_input_monitor_dbfs(&self) -> f32 {
        local_meter_dbfs(self.local_input_monitor_level())
    }

    fn observe_local_input_monitor_level(&self, raw_level: f32) {
        if !matches!(self.state, VoiceConnectionState::Connected) {
            return;
        }
        self.local_input_monitor.observe_level(raw_level);
    }

    fn observe_local_input_monitor_pcm_i16(&self, samples: &[i16]) {
        if !matches!(self.state, VoiceConnectionState::Connected) {
            return;
        }
        self.local_input_monitor.observe_pcm_i16(samples);
    }

    fn configure_audio_mix(
        &mut self,
        mut config: audio_mix::AudioMixSessionConfig,
    ) -> Result<(), VoiceError> {
        config
            .validate()
            .map_err(|err| VoiceError::InvalidEndpoint(err.to_string()))?;
        if config
            .own_identity
            .as_deref()
            .is_none_or(|id| id.is_empty())
        {
            if let Some(join) = &self.active_join {
                config.own_identity = Some(join.identity.clone());
            }
        }
        let is_active = matches!(
            self.state,
            VoiceConnectionState::Connecting
                | VoiceConnectionState::Connected
                | VoiceConnectionState::Reconnecting { .. }
        );
        if is_active
            && (self.options.e2ee_enabled
                || self.options.e2ee_mode != "none"
                || self.options.e2ee_config.as_ref().is_some_and(|c| c.enabled))
        {
            config.e2ee_active = true;
        }
        let now_ms = self.audio_mix_now_ms();
        let actions = self
            .audio_mix
            .handle_event(audio_mix::AudioMixEvent::Configure { config }, now_ms);
        self.apply_mock_audio_mix_actions(actions);
        Ok(())
    }

    fn reset_audio_mix(&mut self) {
        self.audio_mix = audio_mix::AudioMixCoordinator::default();
        self.audio_mix_actions.clear();
        self.subscribed_direct_tracks.clear();
    }

    fn push_audio_mix_event(&mut self, event: audio_mix::AudioMixEvent) -> Result<(), VoiceError> {
        let now_ms = self.audio_mix_now_ms();
        self.push_audio_mix_event_at(event, now_ms)
    }

    fn push_audio_mix_event_at(
        &mut self,
        event: audio_mix::AudioMixEvent,
        now_ms: u64,
    ) -> Result<(), VoiceError> {
        if let audio_mix::AudioMixEvent::Configure { ref config } = event {
            config
                .validate()
                .map_err(|err| VoiceError::InvalidEndpoint(err.to_string()))?;
        }
        let actions = self.audio_mix.handle_event(event, now_ms);
        self.apply_mock_audio_mix_actions(actions);
        Ok(())
    }

    fn drain_audio_mix_actions(&mut self) -> Vec<audio_mix::AudioMixAction> {
        std::mem::take(&mut self.audio_mix_actions)
    }

    fn audio_mix_status(&self) -> audio_mix::AudioMixStatus {
        self.audio_mix.status()
    }
}

pub mod bvc_nearfield;
pub mod bvc_tse;
pub mod bvc_voiceprint;
pub mod bvc_voiceprint_store;
pub mod capture_pipeline;
pub mod dsp;
pub mod ffi;
pub mod live_capture;
pub mod lufs_agc;
pub mod neural_aes;
pub mod neural_ns;
pub mod video_stage;

pub use dsp::*;
pub use video_stage::{
    LiveTracksSnapshot, LiveVideoTrackInfo, LiveVideoTrackOrigin, LiveVideoTrackSource,
    LocalScreenShareState, RgbaFrameBuffer, ScreenAudioTrackInfo, ScreenAudioTrackSource,
    ScreenSharePreset, ScreenSharePublishConfig, VideoStageController, VideoStageError,
    MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS, MAX_VIDEO_HEIGHT, MAX_VIDEO_WIDTH,
    SCREEN_AUDIO_MUTE_THRESHOLD, SCREEN_AUDIO_VOLUME_BACKEND,
};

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
            voice_node_id: None,
            voice_node_region: None,
            stream_node_id: None,
            stream_node_region: None,
            stream_split: false,
            live_room_name: None,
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
    fn mock_transport_audio_device_enumeration_and_switching() {
        let mut transport = MockVoiceTransport::new();
        let initial = transport.list_audio_devices();
        assert_eq!(initial.inputs.len(), 1);
        assert_eq!(initial.outputs.len(), 1);
        assert_eq!(initial.inputs[0].kind, AudioDeviceKind::Input);
        assert_eq!(initial.outputs[0].kind, AudioDeviceKind::Output);
        assert!(initial.selected_input_id.is_none());
        assert!(initial.selected_output_id.is_none());

        transport.set_available_audio_devices(
            vec![
                AudioDeviceInfo {
                    id: "mic-1".to_string(),
                    name: "Built-in Mic".to_string(),
                    kind: AudioDeviceKind::Input,
                    index: 0,
                    is_default: true,
                },
                AudioDeviceInfo {
                    id: "mic-2".to_string(),
                    name: "USB Mic".to_string(),
                    kind: AudioDeviceKind::Input,
                    index: 1,
                    is_default: false,
                },
            ],
            vec![
                AudioDeviceInfo {
                    id: "spk-1".to_string(),
                    name: "Speakers".to_string(),
                    kind: AudioDeviceKind::Output,
                    index: 0,
                    is_default: true,
                },
                AudioDeviceInfo {
                    id: "spk-2".to_string(),
                    name: "Headset".to_string(),
                    kind: AudioDeviceKind::Output,
                    index: 1,
                    is_default: false,
                },
            ],
        );

        // Select valid devices before connecting.
        assert!(transport.set_input_device(Some("mic-2")).is_ok());
        assert!(transport.set_output_device(Some("spk-2")).is_ok());
        let selected = transport.list_audio_devices();
        assert_eq!(selected.selected_input_id.as_deref(), Some("mic-2"));
        assert_eq!(selected.selected_output_id.as_deref(), Some("spk-2"));

        // Reject unknown devices without clobbering active selection.
        assert!(transport.set_input_device(Some("missing-mic")).is_err());
        assert!(transport.set_output_device(Some("missing-spk")).is_err());
        let unchanged = transport.list_audio_devices();
        assert_eq!(unchanged.selected_input_id.as_deref(), Some("mic-2"));
        assert_eq!(unchanged.selected_output_id.as_deref(), Some("spk-2"));

        // Live switching while connected persists across disconnect.
        transport
            .connect(sample_join("gen", "room-gen"), VoiceMediaOptions::default())
            .expect("connect");
        assert!(transport.set_input_device(Some("mic-1")).is_ok());
        assert!(transport.set_output_device(Some("  ")).is_ok());
        let live = transport.list_audio_devices();
        assert_eq!(live.selected_input_id.as_deref(), Some("mic-1"));
        assert!(live.selected_output_id.is_none());

        assert!(transport.set_input_device(None).is_ok());
        transport.disconnect().expect("disconnect");
        assert!(transport.list_audio_devices().selected_input_id.is_none());

        // Serialization roundtrip matches expected JSON schema.
        let json = serde_json::to_value(&live).expect("serialize");
        assert!(json["inputs"].is_array());
        assert!(json["outputs"].is_array());
        assert_eq!(json["inputs"][0]["kind"], "input");
        assert_eq!(json["outputs"][0]["kind"], "output");
        assert_eq!(json["selected_input_id"], "mic-1");
        assert!(json["selected_output_id"].is_null());
        assert!(json.get("error").is_none());
    }

    #[test]
    fn audio_device_id_normalization_and_wasapi_endpoint_extraction() {
        assert_eq!(normalize_audio_device_id(None), None);
        assert_eq!(normalize_audio_device_id(Some("")), None);
        assert_eq!(normalize_audio_device_id(Some("   \t\n ")), None);
        assert_eq!(
            normalize_audio_device_id(Some("  {0.0.1.00000000}.{abc}  ")).as_deref(),
            Some("{0.0.1.00000000}.{abc}")
        );

        assert_eq!(
            extract_wasapi_endpoint_id("{0.0.1.00000000}.{11111111-2222-3333-4444-555555555555}"),
            Some("{0.0.1.00000000}.{11111111-2222-3333-4444-555555555555}")
        );
        assert_eq!(
            extract_wasapi_endpoint_id(
                r"\\?\SWD#MMDEVAPI#{0.0.1.00000000}.{11111111-2222-3333-4444-555555555555}#{e6327cad-dcec-4949-ae8a-991e976a79d2}"
            ),
            Some("{0.0.1.00000000}.{11111111-2222-3333-4444-555555555555}")
        );
        assert_eq!(
            extract_wasapi_endpoint_id(r"  \\?\swd#mmdevapi#{0.0.0.00000000}.{ABCDEF}#{iface}  "),
            Some("{0.0.0.00000000}.{ABCDEF}")
        );
        assert_eq!(extract_wasapi_endpoint_id("alsa_input.usb-mic"), None);
        assert_eq!(extract_wasapi_endpoint_id("   "), None);
    }

    #[test]
    fn audio_device_matching_priority_exact_case_insensitive_wasapi_and_name() {
        let devices = vec![
            AudioDeviceInfo {
                id: "{0.0.1.00000000}.{aaaabbbb-1111-2222-3333-444455556666}".to_string(),
                name: "USB Headset Mic".to_string(),
                kind: AudioDeviceKind::Input,
                index: 0,
                is_default: true,
            },
            AudioDeviceInfo {
                id: "Mic-Case".to_string(),
                name: "Studio Mic".to_string(),
                kind: AudioDeviceKind::Input,
                index: 1,
                is_default: false,
            },
            AudioDeviceInfo {
                id: "mic-case".to_string(),
                name: "Secondary Mic".to_string(),
                kind: AudioDeviceKind::Input,
                index: 2,
                is_default: false,
            },
        ];

        // Exact match takes precedence over case-insensitive match.
        assert_eq!(
            match_audio_device_index(&devices, "mic-case", |d| d.id.as_str(), |d| d.name.as_str()),
            Some(2)
        );
        assert_eq!(
            match_audio_device_index(
                &devices,
                "  Mic-Case  ",
                |d| d.id.as_str(),
                |d| d.name.as_str()
            ),
            Some(1)
        );

        // Case-insensitive GUID match works.
        assert_eq!(
            match_audio_device_index(
                &devices,
                "{0.0.1.00000000}.{AAAABBBB-1111-2222-3333-444455556666}",
                |d| d.id.as_str(),
                |d| d.name.as_str()
            ),
            Some(0)
        );

        // WinRT SWD#MMDEVAPI ID matches WebRTC WASAPI endpoint GUID.
        assert_eq!(
            match_audio_device_index(
                &devices,
                r"\\?\SWD#MMDEVAPI#{0.0.1.00000000}.{AAAABBBB-1111-2222-3333-444455556666}#{e6327cad-dcec-4949-ae8a-991e976a79d2}",
                |d| d.id.as_str(),
                |d| d.name.as_str()
            ),
            Some(0)
        );

        // Case-insensitive display name fallback works.
        assert_eq!(
            match_audio_device_index(
                &devices,
                "usb headset mic",
                |d| d.id.as_str(),
                |d| d.name.as_str()
            ),
            Some(0)
        );

        // Unknown / empty IDs return None.
        assert_eq!(
            match_audio_device_index(&devices, "missing", |d| d.id.as_str(), |d| d.name.as_str()),
            None
        );
        assert_eq!(
            match_audio_device_index(&devices, "   ", |d| d.id.as_str(), |d| d.name.as_str()),
            None
        );
    }

    #[test]
    fn audio_device_error_formatting_and_json_schema_compat() {
        let init_err = format_audio_device_error(
            AudioDeviceKind::Input,
            "backend initialization",
            Some("{0.0.1.00000000}.{guid}"),
            "COM MTA error",
        );
        assert_eq!(
            init_err.to_string(),
            "voice transport error: audio input device backend initialization failed for '{0.0.1.00000000}.{guid}': COM MTA error"
        );

        let reset_err = format_audio_device_error(
            AudioDeviceKind::Output,
            "reset to default",
            None,
            "playout switch failed",
        );
        assert_eq!(
            reset_err.to_string(),
            "voice transport error: audio output device reset to default failed (system default): playout switch failed"
        );

        let empty_not_found =
            format_audio_device_not_found_error(AudioDeviceKind::Input, "mic-x", 0);
        assert!(empty_not_found
            .to_string()
            .contains("0 devices enumerated by audio backend"));

        let non_empty_not_found =
            format_audio_device_not_found_error(AudioDeviceKind::Output, "spk-x", 3);
        assert!(non_empty_not_found
            .to_string()
            .contains("among 3 enumerated device(s)"));

        // Legacy JSON without `error` deserializes cleanly.
        let legacy_json =
            r#"{"inputs":[],"outputs":[],"selected_input_id":null,"selected_output_id":null}"#;
        let parsed: AudioDeviceList =
            serde_json::from_str(legacy_json).expect("deserialize legacy AudioDeviceList");
        assert_eq!(parsed.error, None);

        // When `error` is Some, it is serialized for diagnostic visibility.
        let with_err = AudioDeviceList {
            error: Some("PlatformAudio::new failed".to_string()),
            ..AudioDeviceList::default()
        };
        let serialized = serde_json::to_value(&with_err).expect("serialize");
        assert_eq!(serialized["error"], "PlatformAudio::new failed");
    }

    #[test]
    fn mock_transport_canonicalizes_case_insensitive_and_winrt_wasapi_ids() {
        let mut transport = MockVoiceTransport::new();
        transport.set_available_audio_devices(
            vec![AudioDeviceInfo {
                id: "{0.0.1.00000000}.{12345678-aaaa-bbbb-cccc-0123456789ab}".to_string(),
                name: "USB Mic".to_string(),
                kind: AudioDeviceKind::Input,
                index: 0,
                is_default: true,
            }],
            vec![AudioDeviceInfo {
                id: "{0.0.0.00000000}.{87654321-dddd-eeee-ffff-ba9876543210}".to_string(),
                name: "Headphones".to_string(),
                kind: AudioDeviceKind::Output,
                index: 0,
                is_default: true,
            }],
        );

        transport
            .set_input_device(Some(
                r"  \\?\SWD#MMDEVAPI#{0.0.1.00000000}.{12345678-AAAA-BBBB-CCCC-0123456789AB}#{e6327cad-dcec-4949-ae8a-991e976a79d2}  ",
            ))
            .expect("winrt input id should match wasapi endpoint");
        transport
            .set_output_device(Some(
                " {0.0.0.00000000}.{87654321-DDDD-EEEE-FFFF-BA9876543210} ",
            ))
            .expect("uppercase output guid should match");

        let list = transport.list_audio_devices();
        assert_eq!(
            list.selected_input_id.as_deref(),
            Some("{0.0.1.00000000}.{12345678-aaaa-bbbb-cccc-0123456789ab}")
        );
        assert_eq!(
            list.selected_output_id.as_deref(),
            Some("{0.0.0.00000000}.{87654321-dddd-eeee-ffff-ba9876543210}")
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
        assert_eq!(transport.set_muted(true), Ok(()));
        assert!(transport.media_options().muted);
        assert_eq!(transport.set_muted(false), Ok(()));
        assert!(!transport.media_options().muted);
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
    fn mock_transport_prejoin_mute_and_deafen_carry_over_on_connect() {
        let mut transport = MockVoiceTransport::new();
        assert_eq!(transport.state(), VoiceConnectionState::Disconnected);

        // Pre-join mute/unmute succeeds while disconnected.
        transport.set_muted(true).expect("pre-join mute succeeds");
        assert!(transport.media_options().muted);
        assert!(!transport.media_options().deafened);

        // Pre-join deafen enforces deafened => muted and blocks unmuting while deafened.
        transport
            .set_deafened(true)
            .expect("pre-join deafen succeeds");
        assert!(transport.media_options().deafened);
        assert!(transport.media_options().muted);
        transport
            .set_muted(false)
            .expect("set_muted while deafened returns Ok");
        assert!(
            transport.media_options().muted,
            "deafened => muted invariant must hold while disconnected"
        );

        // Connecting with default options applies the pre-join deafen/mute state.
        transport
            .connect(
                sample_join("general", "mumbo-general"),
                VoiceMediaOptions::default(),
            )
            .expect("connect succeeds");
        assert!(transport.media_options().deafened);
        assert!(transport.media_options().muted);
        assert_eq!(transport.participants().len(), 1);
        assert!(transport.participants()[0].is_deafened);
        assert!(transport.participants()[0].is_muted);
        assert!(!transport.participants()[0].is_speaking);
    }

    #[test]
    fn audio_transmit_gate_in_place_vad_ptt_and_deafen_implies_muted() {
        // Log-dBFS thresholds: 0.25 = -45 dBFS, 0.50 = -30 dBFS.
        let mut gate = AudioTransmitGate::new(VadConfig::new(
            DEFAULT_VAD_LOWER_THRESHOLD_DBFS,
            DEFAULT_VAD_UPPER_THRESHOLD_DBFS,
            100.0,
            2,
        ));

        // Very quiet frame (~-66 dBFS, amp=16/32768) is below -45 dBFS and zeroed in place.
        let mut silent = [16_i16; 160];
        assert!(!gate.process_pcm_frame_in_place(&mut silent, 20.0));
        assert!(silent.iter().all(|&s| s == 0));

        // First loud frame (half-scale ~-6 dBFS) attacks (still gated closed and zeroed).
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

        // Quiet frame (~-50 dBFS, amp=100/32768) is below -45 dBFS, enters Hold and passes through.
        let mut quiet_hold = [100_i16; 160];
        assert!(gate.process_pcm_frame_in_place(&mut quiet_hold, 40.0));
        assert_eq!(gate.vad_state(), VadGateState::Hold { elapsed_ms: 40.0 });
        assert!(quiet_hold.iter().all(|&s| s == 100));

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
    fn post_vad_agc_boosts_quiet_speech_and_freezes_during_closed_gate_silence() {
        let mut gate = AudioTransmitGate::new(VadConfig::new(
            DEFAULT_VAD_LOWER_THRESHOLD_DBFS,
            DEFAULT_VAD_UPPER_THRESHOLD_DBFS,
            40.0,
            2,
        ));
        gate.set_post_vad_agc_enabled(true);

        // Quiet speech (~-26 dBFS, amp=1638/32768 = 0.05 RMS) is well above -30 dBFS VAD open threshold.
        let mut attack = [1_638_i16; 480];
        assert!(!gate.process_pcm_frame_in_place(&mut attack, 10.0));
        assert!(attack.iter().all(|&s| s == 0));
        assert_eq!(gate.post_vad_agc_snapshot().gain, 1.0);

        let mut open = [1_638_i16; 480];
        assert!(gate.process_pcm_frame_in_place(&mut open, 10.0));
        assert!(gate.post_vad_agc_snapshot().active);
        let gain_after_open = gate.post_vad_agc_snapshot().gain;
        assert!(
            gain_after_open > 1.0,
            "expected post-VAD AGC to boost quiet speech, got {gain_after_open}"
        );

        for _ in 0..40 {
            let mut frame = [1_638_i16; 480];
            assert!(gate.process_pcm_frame_in_place(&mut frame, 10.0));
        }
        let settled = gate.post_vad_agc_snapshot();
        assert!(
            settled.gain > 2.5,
            "expected settled gain > 2.5, got {}",
            settled.gain
        );
        assert!(settled.envelope_rms > 0.0);

        // Drive past hold into closed-gate silence (~-66 dBFS).
        for _ in 0..20 {
            let mut silence = [16_i16; 480];
            let _ = gate.process_pcm_frame_in_place(&mut silence, 10.0);
        }
        assert!(!gate.is_gate_open());
        let frozen_start = gate.post_vad_agc_snapshot();
        assert!(!frozen_start.active);

        // Extended closed-gate silence must keep envelope and gain strictly frozen.
        for _ in 0..100 {
            let mut silence = [16_i16; 480];
            assert!(!gate.process_pcm_frame_in_place(&mut silence, 10.0));
        }
        let frozen_end = gate.post_vad_agc_snapshot();
        assert_eq!(frozen_end.envelope_rms, frozen_start.envelope_rms);
        assert_eq!(frozen_end.gain, frozen_start.gain);
    }

    #[test]
    fn audio_publish_params_default_128k_hi_res_and_low_bandwidth_cap() {
        let defaults = VoiceMediaOptions::default();
        assert_eq!(
            AudioPublishParams::from_media_options(&defaults).max_bitrate_bps,
            128_000
        );
        assert!(defaults.effective_post_vad_agc());

        let custom = VoiceMediaOptions {
            target_bitrate_bps: Some(320_000),
            hi_res_audio: true,
            ..VoiceMediaOptions::default()
        };
        let params = AudioPublishParams::from_media_options(&custom);
        assert_eq!(params.max_bitrate_bps, 320_000);
        assert!(!params.dtx);
        assert!(params.red);
        assert!(params.in_band_fec);
        assert_eq!(params.channels, 2);
        assert_eq!(params.sample_rate_hz, 48_000);
        assert!(!custom.effective_post_vad_agc());
        assert_eq!(custom.effective_voice_processing(), (false, false));

        // Low-bandwidth channel policy strictly caps user bitrate at 12 kbps.
        let low_bw = VoiceMediaOptions {
            audio_profile: AudioProfile::LowBandwidth,
            target_bitrate_bps: Some(510_000),
            ..VoiceMediaOptions::default()
        };
        assert_eq!(
            AudioPublishParams::from_media_options(&low_bw).max_bitrate_bps,
            12_000
        );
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
        assert_eq!(voice.max_bitrate_bps, 128_000);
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
    fn pcm_level_rms_peak_and_attack_release_transitions() {
        assert_eq!(compute_peak_level_i16(&[]), 0.0);
        assert_eq!(compute_peak_level_i16(&[0; 160]), 0.0);
        assert_eq!(compute_pcm_level_i16(&[]), 0.0);
        assert_eq!(compute_pcm_level_i16(&[0; 160]), 0.0);

        // Constant half-scale (0.5 amplitude) => ~-6.02 dBFS => ~0.90 normalized on [-60, 0] dBFS.
        let half = compute_pcm_level_i16(&[16_384; 160]);
        let expected_half = amplitude_to_normalized_dbfs(0.5);
        assert!(
            (half - expected_half).abs() < 1e-3 && half > 0.89 && half < 0.91,
            "expected ~{expected_half} (~-6 dBFS), got {half}"
        );

        // Full-scale negative minimum must not overflow i16::abs and maps to 1.0 (0 dBFS).
        let full = compute_pcm_level_i16(&[i16::MIN; 160]);
        assert!(
            (full - 1.0).abs() < 1e-3,
            "expected ~1.0 (0 dBFS), got {full}"
        );

        // -30 dBFS (~0.03162 linear) maps to ~0.50; -60 dBFS (~0.001 linear) maps to 0.0.
        assert!((dbfs_to_normalized(-45.0) - 0.25).abs() < 1e-5);
        assert!((dbfs_to_normalized(-30.0) - 0.50).abs() < 1e-5);
        assert!((amplitude_to_normalized_dbfs(0.031_622_78) - 0.50).abs() < 1e-3);
        assert_eq!(amplitude_to_normalized_dbfs(0.001), 0.0);
        assert_eq!(amplitude_to_normalized_dbfs(f32::NAN), 0.0);
        assert_eq!(amplitude_to_normalized_dbfs(-0.5), 0.0);
        assert_eq!(formatted_dbfs(0.0, true), "-∞ dBFS");
        assert_eq!(formatted_dbfs(0.5, false), "-30 dBFS");
        assert_eq!(formatted_dbfs(1.0, false), "0 dBFS");

        // Transient spike elevates dBFS meter above pure linear RMS.
        let mut spike = vec![0i16; 160];
        spike[0] = i16::MAX;
        assert!(compute_pcm_level_i16(&spike) > compute_rms_level_i16(&spike));

        // Fast attack and held release transitions on AtomicAudioMeter.
        let meter = AtomicAudioMeter::new();
        assert_eq!(meter.fused_state(100, true, 0.4, false), (0.4, true));
        assert_eq!(meter.fused_state(100, true, 0.4, true), (0.0, false));

        let loud = vec![12_000i16; 480];
        let s1 = meter.observe_pcm_i16(&loud, 100);
        assert!(s1.is_speaking);
        assert!(s1.level > 0.2);

        // Fresh PCM overrides stale ActiveSpeakersChanged=false.
        assert!(meter.fused_state(120, false, 0.0, false).1);

        // Silence decays gradually while staying speaking during hold window.
        let silence = vec![0i16; 480];
        let s2 = meter.observe_pcm_i16(&silence, 150);
        assert!(s2.level < s1.level);
        assert!(s2.is_speaking);

        // Once hold duration elapses, speaking drops back to false even if
        // server ActiveSpeakersChanged is still stuck true.
        let s3 = meter.observe_pcm_i16(&silence, 320);
        assert!(!s3.is_speaking);
        assert!(!meter.fused_state(320, true, 0.5, false).1);

        // Once PCM goes stale (> AUDIO_PCM_STALE_MS), fall back to server signaling.
        assert_eq!(
            meter.fused_state(320 + AUDIO_PCM_STALE_MS + 1, true, 0.5, false),
            (0.5, true)
        );

        // Suppressed (muted/deafened/PTT inactive/disconnected) always zeroes.
        assert_eq!(meter.fused_state(120, true, 0.9, true), (0.0, false));
        meter.reset();
        assert_eq!(meter.snapshot().level, 0.0);
        assert!(!meter.snapshot().is_speaking);
        assert!(!meter.snapshot().has_pcm);
    }

    #[test]
    fn compute_local_audio_level_respects_mute_deafen_ptt_and_disconnect() {
        let participants = vec![ParticipantState {
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            is_muted: false,
            is_speaking: true,
            is_deafened: false,
            audio_level: 0.72,
        }];
        assert_eq!(
            compute_local_audio_level(&participants, Some("alice"), true, false, false, true),
            0.72
        );
        assert_eq!(
            compute_local_audio_level(&participants, Some("alice"), false, false, false, true),
            0.0
        );
        assert_eq!(
            compute_local_audio_level(&participants, Some("alice"), true, true, false, true),
            0.0
        );
        assert_eq!(
            compute_local_audio_level(&participants, Some("alice"), true, false, true, true),
            0.0
        );
        assert_eq!(
            compute_local_audio_level(&participants, Some("alice"), true, false, false, false),
            0.0
        );
    }

    #[test]
    fn loopback_gain_clamping_and_mode_invariants() {
        assert_eq!(LOOPBACK_DEFAULT_GAIN, 0.8);
        assert_eq!(clamp_loopback_gain(f32::NAN), 0.8);
        assert_eq!(clamp_loopback_gain(-2.0), 0.0);
        assert_eq!(clamp_loopback_gain(f32::NEG_INFINITY), 0.0);
        assert_eq!(clamp_loopback_gain(1.5), 1.0);
        assert_eq!(clamp_loopback_gain(f32::INFINITY), 1.0);
        assert!((clamp_loopback_gain(0.42) - 0.42).abs() < 1e-6);

        assert!(!LoopbackMode::Off.is_active());
        assert!(LoopbackMode::Local.is_active());
        assert!(LoopbackMode::Server.is_active());
        assert!(LoopbackMode::Local.pauses_global_capture_uplink());
        assert!(!LoopbackMode::Server.pauses_global_capture_uplink());
    }

    #[test]
    fn lock_free_spsc_ring_buffer_scales_mutes_and_resets_safely() {
        let ring = LockFreeSpscRingBuffer::new(8);
        assert_eq!(ring.capacity(), 8);
        let input = [1000i16, -1000, 2000, -2000];
        assert_eq!(ring.push(&input), 4);

        let mut out = [0i16; 4];
        assert_eq!(ring.pop_scaled(&mut out, 0.5, false), 4);
        assert_eq!(out, [500, -500, 1000, -1000]);

        // Muted output zeroes immediately.
        assert_eq!(ring.push(&[4000i16, -4000]), 2);
        let mut muted_out = [1i16; 2];
        assert_eq!(ring.pop_scaled(&mut muted_out, 1.0, true), 2);
        assert_eq!(muted_out, [0, 0]);

        // Control-thread reset drains on next consumer pop without mutating read_idx directly.
        assert_eq!(ring.push(&[3000i16, -3000]), 2);
        ring.request_reset();
        let mut reset_out = [9i16; 2];
        assert_eq!(ring.pop_scaled(&mut reset_out, 0.8, false), 0);
        assert_eq!(reset_out, [0, 0]);

        // Regression: preempted request_reset() whose snapshot_write falls behind read_idx
        // must NOT underflow into skipping newly written samples.
        let r2 = LockFreeSpscRingBuffer::new(8);
        assert_eq!(r2.push(&[100, 200, 300, 400]), 4);
        let mut pre = [0i16; 4];
        assert_eq!(r2.pop_scaled(&mut pre, 1.0, false), 4);
        // Simulate stale reset target behind current read_idx (read_idx=4, target=2).
        r2.reset_target_write
            .store(2, std::sync::atomic::Ordering::Release);
        r2.reset_epoch
            .fetch_add(1, std::sync::atomic::Ordering::Release);
        assert_eq!(r2.push(&[500, 600]), 2);
        let mut fresh = [0i16; 2];
        assert_eq!(r2.pop_scaled(&mut fresh, 1.0, false), 2);
        assert_eq!(fresh, [500, 600]);
    }

    #[test]
    fn loopback_controller_transitions_deafen_and_token_redaction() {
        let mut ctrl = LoopbackController::new();
        assert_eq!(ctrl.mode(), LoopbackMode::Off);
        assert!((ctrl.gain() - 0.8).abs() < 1e-6);
        assert!(!ctrl.is_uplink_paused());

        ctrl.set_local(true);
        assert_eq!(ctrl.mode(), LoopbackMode::Local);
        assert!(ctrl.is_uplink_paused());
        assert_eq!(ctrl.push_local_pcm(&[10_000i16; 16], 100), 16);
        assert!(ctrl.snapshot(false).audio_level > 0.0);
        assert_eq!(ctrl.snapshot(true).audio_level, 0.0);

        let mut out = [1i16; 16];
        assert_eq!(ctrl.pop_local_pcm(&mut out, true), 16);
        assert!(out.iter().all(|&s| s == 0));

        let params = ServerLoopbackParams {
            session_id: "sess-123".to_string(),
            room_name: "mumbo-loopback-secret-room".to_string(),
            url: "wss://livekit.example.com".to_string(),
            publisher_token: "pub-secret-jwt-token".to_string(),
            subscriber_token: "sub-secret-jwt-token".to_string(),
            publisher_identity: "pub-alice".to_string(),
            subscriber_identity: "sub-alice".to_string(),
            audio_profile: AudioProfile::MusicHiFi,
        };
        let debug_text = format!("{params:?}");
        assert!(!debug_text.contains("pub-secret-jwt-token"));
        assert!(!debug_text.contains("sub-secret-jwt-token"));
        assert!(!debug_text.contains("mumbo-loopback-secret-room"));
        assert!(debug_text.contains("[REDACTED]"));

        ctrl.start_server(params).expect("start server loopback");
        let snap = ctrl.snapshot(false);
        assert_eq!(snap.mode, LoopbackMode::Server);
        assert!(snap.uplink_paused);
        assert_eq!(snap.active_session_id.as_deref(), Some("sess-123"));
        assert_eq!(
            snap.telemetry.as_ref().and_then(|t| t.audio_profile),
            Some(AudioProfile::MusicHiFi)
        );
        let serialized = serde_json::to_string(&snap).expect("serialize loopback snapshot");
        assert!(!serialized.contains("pub-secret-jwt-token"));
        assert!(!serialized.contains("sub-secret-jwt-token"));
        assert!(!serialized.contains("mumbo-loopback-secret-room"));

        ctrl.stop();
        assert_eq!(ctrl.mode(), LoopbackMode::Off);
        assert!(!ctrl.is_uplink_paused());
    }

    #[test]
    fn e2ee_forward_secrecy_cross_platform_golden_vectors() {
        // Cross-platform SFrame parameter alignment with Apple `MumboE2EEConfiguration`.
        let cfg = E2eeConfig::for_mode("sframe_ratchet").expect("sframe_ratchet config");
        assert_eq!(cfg.ratchet_salt, "LKFrameEncryptionKey");
        assert_eq!(cfg.ratchet_window_size, 16);
        assert_eq!(cfg.key_ring_size, 16);
        assert_eq!(cfg.key_size_bytes, 32);
        assert_eq!(cfg.failure_tolerance, -1);
        assert_eq!(cfg.key_derivation, E2eeKeyDerivation::Hkdf);
        assert_eq!(E2EE_FS_DEFAULT_EPOCH_TTL_SECS, 300);

        let to_hex = |bytes: &[u8]| -> String {
            bytes.iter().map(|b| format!("{b:02x}")).collect::<String>()
        };

        let ikm: Vec<u8> = (0x00u8..0x20u8).collect();
        let salt = E2EE_DEFAULT_RATCHET_SALT.as_bytes();

        let mut e1_k0_32 =
            derive_sframe_epoch_key(&ikm, 1, 0, salt, E2EE_KEY_SIZE_256_BYTES).expect("epoch 1");
        assert_eq!(
            to_hex(&e1_k0_32),
            "566234adbc42097e7466b6568c1cbfa7772ea689293227ab4cc647a501c906a8"
        );

        let mut e2_k0_32 = derive_sframe_epoch_key(&e1_k0_32, 2, 0, salt, E2EE_KEY_SIZE_256_BYTES)
            .expect("epoch 2");
        assert_eq!(
            to_hex(&e2_k0_32),
            "f056de9c846589917a241e74a06d4794e0b631fc5e024c7d004fb87c7fee4ada"
        );

        let mut e3_k1_32 = derive_sframe_epoch_key(&e2_k0_32, 3, 1, salt, E2EE_KEY_SIZE_256_BYTES)
            .expect("epoch 3");
        assert_eq!(
            to_hex(&e3_k1_32),
            "3cdc2361f9d3527c99250cff924a9e5f90cfccbf3c15d6842f0488896ef25d45"
        );

        let mut e1_k0_16 = derive_sframe_epoch_key(&ikm, 1, 0, salt, E2EE_KEY_SIZE_128_BYTES)
            .expect("epoch 1 128-bit");
        assert_eq!(to_hex(&e1_k0_16), "566234adbc42097e7466b6568c1cbfa7");

        // Order-independent Forward-Secrecy verification fingerprint vector.
        let pub_alice = [0x11u8; 32];
        let pub_bob = [0x22u8; 32];
        let fp_ab = compute_fs_epoch_fingerprint(
            "mumbo-vault",
            1,
            0,
            &[("alice", &pub_alice), ("bob", &pub_bob)],
        );
        let fp_ba = compute_fs_epoch_fingerprint(
            "mumbo-vault",
            1,
            0,
            &[("bob", &pub_bob), ("alice", &pub_alice)],
        );
        assert_eq!(fp_ab, "E43C-51B6-D2FE-31D2-1EAE-19B5-F6BE-F70C");
        assert_eq!(fp_ab, fp_ba);
        assert_eq!(format_fs_epoch_id(1, 0, &fp_ab), "ep-1-k0-E43C51B6");

        // Fail-closed validation checks.
        assert!(derive_sframe_epoch_key(&[0u8; 15], 1, 0, salt, 32).is_err());
        assert!(derive_sframe_epoch_key(&ikm, 1, 0, salt, 24).is_err());
        assert!(derive_sframe_epoch_key(&ikm, 1, 256, salt, 32).is_err());

        zeroize_bytes(&mut e1_k0_32);
        zeroize_bytes(&mut e2_k0_32);
        zeroize_bytes(&mut e3_k1_32);
        zeroize_bytes(&mut e1_k0_16);
    }

    #[test]
    fn voice_media_options_defaults_serde_compat_and_force_relay_policy() {
        let defaults = VoiceMediaOptions::default();
        assert!(defaults.auto_reconnect);
        assert!(!defaults.force_relay);
        assert_eq!(defaults.ice_transport_policy(), IceTransportPolicy::All);

        // Legacy JSON omitting `auto_reconnect` and `force_relay` must deserialize with safe defaults.
        let legacy_json = r#"{
            "muted": false,
            "deafened": false,
            "echo_cancellation": true,
            "noise_suppression": true,
            "auto_gain_control": true,
            "e2ee_enabled": false,
            "e2ee_mode": "none",
            "allow_screen_share": false,
            "allow_video": false
        }"#;
        let decoded: VoiceMediaOptions = serde_json::from_str(legacy_json).expect("legacy JSON");
        assert!(decoded.auto_reconnect);
        assert!(!decoded.force_relay);
        assert_eq!(decoded.ice_transport_policy(), IceTransportPolicy::All);

        let mut transport = MockVoiceTransport::new();
        transport
            .set_connection_options(false, true)
            .expect("set_connection_options");
        let opts = transport.media_options();
        assert!(!opts.auto_reconnect);
        assert!(opts.force_relay);
        assert_eq!(opts.ice_transport_policy(), IceTransportPolicy::Relay);
    }

    #[test]
    fn resolve_local_speaking_strictly_gates_on_post_vad_uplink() {
        let base = LocalSpeakingInputs {
            connected: true,
            is_muted: false,
            is_deafened: false,
            transmitting: true,
            loopback_active: false,
            transmit_mode: TransmitMode::Vad,
            ptt_active: false,
            processor_active: true,
            gate_open: true,
        };

        // Only true when all guards pass and post-VAD gate is open.
        assert!(resolve_local_speaking(base));

        // Disconnected, muted, deafened, uplink inactive, or loopback active => false.
        assert!(!resolve_local_speaking(LocalSpeakingInputs {
            connected: false,
            ..base
        }));
        assert!(!resolve_local_speaking(LocalSpeakingInputs {
            is_muted: true,
            ..base
        }));
        assert!(!resolve_local_speaking(LocalSpeakingInputs {
            is_deafened: true,
            ..base
        }));
        assert!(!resolve_local_speaking(LocalSpeakingInputs {
            transmitting: false,
            ..base
        }));
        assert!(!resolve_local_speaking(LocalSpeakingInputs {
            loopback_active: true,
            ..base
        }));

        // Closed gate or inactive processor => false (never pre-VAD or lagged server).
        assert!(!resolve_local_speaking(LocalSpeakingInputs {
            gate_open: false,
            ..base
        }));
        assert!(!resolve_local_speaking(LocalSpeakingInputs {
            processor_active: false,
            ..base
        }));

        // PTT requires ptt_active && processor_active && gate_open.
        assert!(resolve_local_speaking(LocalSpeakingInputs {
            transmit_mode: TransmitMode::Ptt,
            ptt_active: true,
            ..base
        }));
        assert!(!resolve_local_speaking(LocalSpeakingInputs {
            transmit_mode: TransmitMode::Ptt,
            ptt_active: false,
            ..base
        }));
        assert!(!resolve_local_speaking(LocalSpeakingInputs {
            transmit_mode: TransmitMode::Ptt,
            ptt_active: true,
            gate_open: false,
            ..base
        }));
    }

    #[test]
    fn local_mic_preview_lease_lifecycle_and_safe_teardown_on_connect() {
        let mut preview = LocalMicPreviewController::new();
        assert!(!preview.is_active());
        assert_eq!(preview.lease_count(), 0);
        assert_eq!(preview.level(), 0.0);

        // Observing frames while inactive stays strictly silent.
        preview.observe_level(0.85, 100);
        assert_eq!(preview.level(), 0.0);

        // Ref-counted 0 -> 1 -> 2 -> 1 -> 0 transitions.
        assert!(preview.acquire());
        assert!(preview.is_active());
        assert!(!preview.acquire());
        assert_eq!(preview.lease_count(), 2);

        let snap = preview.observe_level(0.6, 200);
        assert!(snap.level > 0.0);
        assert!(preview.level() > 0.0);

        assert!(!preview.release());
        assert!(preview.is_active());
        assert!(preview.release());
        assert!(!preview.is_active());
        assert_eq!(preview.level(), 0.0);
        // Underflow-safe release.
        assert!(!preview.release());

        // MockVoiceTransport safely tears down preview lease on connect().
        let mut transport = MockVoiceTransport::new();
        assert!(transport.start_local_mic_preview().expect("start preview"));
        assert!(transport.is_local_mic_preview_active());
        transport
            .connect(
                VoiceJoinParams {
                    url: "ws://127.0.0.1:7880".to_string(),
                    token: "tok".to_string(),
                    channel_id: "general".to_string(),
                    room_name: "mumbo-general".to_string(),
                    identity: "alice".to_string(),
                    display_name: "Alice".to_string(),
                    voice_node_id: None,
                    voice_node_region: None,
                    stream_node_id: None,
                    stream_node_region: None,
                    stream_split: false,
                    live_room_name: None,
                },
                VoiceMediaOptions::default(),
            )
            .expect("connect tears down preview");
        assert!(!transport.is_local_mic_preview_active());
        assert_eq!(transport.local_mic_preview_level(), 0.0);
    }

    #[test]
    fn mock_transport_warm_switch_generation_fencing_and_disconnect() {
        let mut transport = MockVoiceTransport::new();
        transport
            .connect(
                sample_join("root", "mumbo-root"),
                VoiceMediaOptions {
                    muted: true,
                    ..VoiceMediaOptions::default()
                },
            )
            .expect("initial connect");
        let gen0_room = transport.room_generation();
        assert!(gen0_room >= 1);

        // Rapid A -> B -> C superseding: stale A and B are safe no-ops.
        let sw_a = transport.begin_warm_switch("ch-a", "mumbo-a", "ws://localhost:7880");
        let sw_b = transport.begin_warm_switch("ch-b", "mumbo-b", "ws://localhost:7880/rtc");
        let sw_c = transport.begin_warm_switch("ch-c", "mumbo-c", "WS://LOCALHOST:7880");
        assert!(sw_a < sw_b && sw_b < sw_c);

        assert!(!transport
            .switch_channel_warm(
                sw_a,
                sample_join("ch-a", "mumbo-a"),
                VoiceMediaOptions::default()
            )
            .expect("stale switch A"));
        assert!(!transport.cancel_warm_switch(sw_b));
        assert_eq!(
            transport.active_join().map(|j| j.room_name.as_str()),
            Some("mumbo-root")
        );

        // Same-server switch C commits warm and preserves muted state.
        let mut params_c = sample_join("ch-c", "mumbo-c");
        params_c.url = "WS://LOCALHOST:7880/rtc?access_token=secret".to_string();
        params_c.token = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyIn0.signature12345".to_string();
        assert!(transport
            .switch_channel_warm(sw_c, params_c, VoiceMediaOptions::default())
            .expect("switch C"));
        assert_eq!(
            transport.active_join().map(|j| j.room_name.as_str()),
            Some("mumbo-c")
        );
        assert!(
            transport
                .active_join()
                .map(|j| j.token.is_empty())
                .unwrap_or(false),
            "mock transport must scrub stored token"
        );
        assert!(transport.media_options().muted);
        assert!(transport.room_generation() > gen0_room);
        let status_c = transport.switch_status();
        assert_eq!(status_c.phase, channel_switch::ChannelSwitchPhase::Ready);
        assert!(status_c.same_server);
        assert!(status_c.warm_audio_retained);

        // Cross-server switch marks warm_audio_retained = false.
        let sw_cross =
            transport.begin_warm_switch("ch-other", "mumbo-other", "wss://other.example.com");
        let mut params_cross = sample_join("ch-other", "mumbo-other");
        params_cross.url = "wss://other.example.com".to_string();
        assert!(transport
            .switch_channel_warm(sw_cross, params_cross, VoiceMediaOptions::default())
            .expect("cross-server switch"));
        let status_cross = transport.switch_status();
        assert_eq!(
            status_cross.phase,
            channel_switch::ChannelSwitchPhase::Ready
        );
        assert!(!status_cross.same_server);
        assert!(!status_cross.warm_audio_retained);

        // Pending switch is invalidated by disconnect().
        let sw_pending =
            transport.begin_warm_switch("ch-pending", "mumbo-pending", "wss://other.example.com");
        let room_before_disc = transport.room_generation();
        transport.disconnect().expect("disconnect");
        assert!(transport.room_generation() > room_before_disc);
        assert_eq!(
            transport.switch_status().phase,
            channel_switch::ChannelSwitchPhase::Idle
        );
        assert!(!transport
            .switch_channel_warm(
                sw_pending,
                sample_join("ch-pending", "mumbo-pending"),
                VoiceMediaOptions::default()
            )
            .expect("switch after disconnect"));
    }

    #[test]
    fn voice_state_snapshot_serde_defaults_for_local_input_monitor_fields() {
        let legacy = serde_json::json!({
            "state": "Connected",
            "muted": true,
            "deafened": false,
            "transmitting": false,
            "local_audio_level": 0.0,
            "participants": []
        });
        let snap: VoiceStateSnapshot =
            serde_json::from_value(legacy).expect("legacy JSON must deserialize cleanly");
        assert_eq!(snap.local_input_monitor_level, 0.0);
        assert_eq!(snap.local_input_monitor_dbfs, METER_FLOOR_DBFS);

        assert_eq!(local_meter_dbfs(0.0), METER_FLOOR_DBFS);
        assert_eq!(local_meter_dbfs(1.0), METER_CEILING_DBFS);
        assert_eq!(local_meter_dbfs(f32::NAN), METER_FLOOR_DBFS);
        assert_eq!(local_meter_dbfs(f32::INFINITY), METER_FLOOR_DBFS);
        assert_eq!(local_meter_dbfs(f32::NEG_INFINITY), METER_FLOOR_DBFS);
        assert_eq!(local_meter_dbfs(-0.5), METER_FLOOR_DBFS);
        assert_eq!(local_meter_dbfs(2.0), METER_CEILING_DBFS);
    }

    #[test]
    fn mock_transport_local_input_monitor_persists_through_mute_and_resets_on_disconnect() {
        let mut transport = MockVoiceTransport::new();
        assert_eq!(transport.local_input_monitor_level(), 0.0);
        assert_eq!(transport.local_input_monitor_dbfs(), METER_FLOOR_DBFS);

        // Disconnected observe is a safe no-op.
        transport.observe_local_input_monitor_level(0.9);
        assert_eq!(transport.local_input_monitor_level(), 0.0);

        transport
            .connect(
                sample_join("general", "mumbo-general"),
                VoiceMediaOptions {
                    muted: true,
                    ..VoiceMediaOptions::default()
                },
            )
            .expect("connect");

        let pcm = vec![12_000_i16; 960];
        transport.observe_local_input_monitor_pcm_i16(&pcm);
        let level = transport.local_input_monitor_level();
        let dbfs = transport.local_input_monitor_dbfs();
        assert!(level > 0.0 && level <= 1.0);
        assert!(dbfs > METER_FLOOR_DBFS && dbfs <= METER_CEILING_DBFS);

        // Mute / deafen toggles must NOT wipe the pre-mute monitor meter.
        transport.set_muted(true).expect("mute");
        transport.set_deafened(true).expect("deafen");
        assert!(transport.local_input_monitor_level() > 0.0);
        assert_eq!(
            transport.local_input_monitor_dbfs(),
            local_meter_dbfs(transport.local_input_monitor_level())
        );
        let alice = transport
            .participants()
            .into_iter()
            .find(|p| p.identity == "alice")
            .expect("alice present");
        assert_eq!(alice.audio_level, 0.0);
        assert!(!alice.is_speaking);

        // Disconnect resets the monitor to 0.0 / -60.0.
        transport.disconnect().expect("disconnect");
        assert_eq!(transport.local_input_monitor_level(), 0.0);
        assert_eq!(transport.local_input_monitor_dbfs(), METER_FLOOR_DBFS);
    }

    #[test]
    fn atomic_audio_meter_fresh_level_decays_to_zero_when_stale() {
        let meter = AtomicAudioMeter::new();
        assert_eq!(meter.fresh_level(100), 0.0);
        meter.observe_level(0.7, 1_000);
        assert!(meter.fresh_level(1_000 + AUDIO_PCM_STALE_MS) > 0.0);
        assert_eq!(meter.fresh_level(1_000 + AUDIO_PCM_STALE_MS + 1), 0.0);
    }

    #[test]
    fn audio_role_defaults_serde_backcompat_and_parse() {
        assert_eq!(AudioRole::default(), AudioRole::NonDuckingMedia);
        assert_eq!(AudioRole::NonDuckingMedia.as_str(), "non_ducking_media");
        assert_eq!(AudioRole::SystemCallMode.as_str(), "system_call_mode");
        assert_eq!(
            AudioRole::parse(" non_ducking_media ").unwrap(),
            AudioRole::NonDuckingMedia
        );
        assert_eq!(
            AudioRole::parse("system_call_mode").unwrap(),
            AudioRole::SystemCallMode
        );
        assert!(AudioRole::parse("").is_err());
        assert!(AudioRole::parse("phone").is_err());

        // Legacy payloads omitting `audio_role` default to `NonDuckingMedia`.
        let legacy = serde_json::json!({
            "muted": false,
            "deafened": false,
            "echo_cancellation": true,
            "noise_suppression": true,
            "auto_gain_control": true,
            "e2ee_enabled": false,
            "e2ee_mode": "none",
            "allow_screen_share": false,
            "allow_video": false
        });
        let opts: VoiceMediaOptions = serde_json::from_value(legacy).expect("legacy serde");
        assert_eq!(opts.audio_role, AudioRole::NonDuckingMedia);

        let serialized = serde_json::to_value(&opts).expect("serialize");
        assert_eq!(serialized["audio_role"], "non_ducking_media");
    }

    #[test]
    fn linux_audio_role_env_vars_avoid_phone_role() {
        let non_ducking = linux_audio_role_env_vars(AudioRole::NonDuckingMedia);
        assert_eq!(non_ducking.len(), 2);
        assert!(non_ducking
            .iter()
            .any(|(k, v)| *k == "PULSE_PROP_media.role" && !v.eq_ignore_ascii_case("phone")));
        assert!(non_ducking
            .iter()
            .any(|(k, v)| *k == "PIPEWIRE_PROPS" && !v.to_ascii_lowercase().contains("phone")));
        assert!(linux_audio_role_env_vars(AudioRole::SystemCallMode).is_empty());
    }

    #[test]
    fn resolve_active_aec_mode_respects_effective_echo_cancellation() {
        assert_eq!(resolve_active_aec_mode(false, false), ActiveAecMode::None);
        assert_eq!(resolve_active_aec_mode(false, true), ActiveAecMode::None);
        assert_eq!(
            resolve_active_aec_mode(true, false),
            ActiveAecMode::SoftwareAec3
        );
        assert_eq!(resolve_active_aec_mode(true, true), ActiveAecMode::Hardware);

        let music = VoiceMediaOptions {
            audio_profile: AudioProfile::MusicHiFi,
            echo_cancellation: true,
            ..VoiceMediaOptions::default()
        };
        assert_eq!(
            resolve_active_aec_mode(music.effective_voice_processing().0, false),
            ActiveAecMode::None
        );

        let hi_res = VoiceMediaOptions {
            hi_res_audio: true,
            echo_cancellation: true,
            ..VoiceMediaOptions::default()
        };
        assert_eq!(
            resolve_active_aec_mode(hi_res.effective_voice_processing().0, true),
            ActiveAecMode::None
        );

        let disabled = VoiceMediaOptions {
            echo_cancellation: false,
            ..VoiceMediaOptions::default()
        };
        assert_eq!(
            resolve_active_aec_mode(disabled.effective_voice_processing().0, false),
            ActiveAecMode::None
        );
    }

    #[test]
    fn mock_transport_audio_role_and_wasapi_pinning_status() {
        let mut transport = MockVoiceTransport::new();
        assert_eq!(transport.audio_role(), AudioRole::NonDuckingMedia);
        let disconnected = transport.audio_role_status();
        assert_eq!(disconnected.audio_role, AudioRole::NonDuckingMedia);
        assert_eq!(disconnected.active_aec_mode, ActiveAecMode::None);
        assert!(!disconnected.windows_endpoint_pinned);
        assert!(!disconnected.linux_pre_adm_env_applied);
        assert!(disconnected.effective_echo_cancellation);

        transport
            .connect(
                sample_join("general", "mumbo-general"),
                VoiceMediaOptions::default(),
            )
            .expect("connect");
        let connected = transport.audio_role_status();
        assert_eq!(connected.active_aec_mode, ActiveAecMode::SoftwareAec3);

        transport
            .set_audio_quality(None, true, false)
            .expect("enable hi-res");
        let hi_res = transport.audio_role_status();
        assert_eq!(hi_res.active_aec_mode, ActiveAecMode::None);
        assert!(!hi_res.effective_echo_cancellation);

        transport
            .set_audio_role(AudioRole::SystemCallMode)
            .expect("set role");
        assert_eq!(transport.audio_role(), AudioRole::SystemCallMode);
        assert_eq!(
            transport.audio_role_status().applied_mechanism,
            "system_call_mode"
        );

        let wasapi_id = r"\\?\SWD#MMDEVAPI#{0.0.0.00000000}.{11111111-2222-3333-4444-555555555555}#{e6327cad-dcec-4949-ae8a-991e976a79d2}";
        assert!(is_wasapi_endpoint_pinned(None, Some(wasapi_id)));
        assert!(!is_wasapi_endpoint_pinned(Some("mock-input-default"), None));
    }

    #[test]
    fn voice_and_stream_join_params_backward_compat_and_redacted_debug() {
        let legacy_json = r#"{
            "url": "wss://node-a.example.com:7880",
            "token": "eyJhbGciOiJIUzI1NiJ9.legacy.sig",
            "channel_id": "ch-1",
            "room_name": "mumbo-ch-1",
            "identity": "alice",
            "display_name": "Alice"
        }"#;
        let legacy: VoiceJoinParams = serde_json::from_str(legacy_json).expect("legacy json");
        assert!(!legacy.stream_split);
        assert_eq!(legacy.voice_node_id, None);
        assert_eq!(legacy.stream_node_id, None);
        assert_eq!(legacy.live_room_name, None);

        let split_json = r#"{
            "url": "wss://node-a.example.com:7880",
            "token": "eyJhbGciOiJIUzI1NiJ9.split.sig",
            "channel_id": "ch-2",
            "room_name": "mumbo-ch-2",
            "identity": "alice",
            "display_name": "Alice",
            "voice_node_id": "node-a",
            "voice_node_region": "us-east",
            "stream_node_id": "node-b",
            "stream_node_region": "eu-west",
            "stream_split": true,
            "live_room_name": "mumbo-live-ch-2"
        }"#;
        let split: VoiceJoinParams = serde_json::from_str(split_json).expect("split json");
        assert!(split.stream_split);
        assert_eq!(split.voice_node_id.as_deref(), Some("node-a"));
        assert_eq!(split.voice_node_region.as_deref(), Some("us-east"));
        assert_eq!(split.stream_node_id.as_deref(), Some("node-b"));
        assert_eq!(split.stream_node_region.as_deref(), Some("eu-west"));
        assert_eq!(split.live_room_name.as_deref(), Some("mumbo-live-ch-2"));

        let stream_params: StreamRoomJoinParams = serde_json::from_str(
            r#"{
                "url": "wss://node-b.example.com:7880/rtc?access_token=secret-query-jwt",
                "token": "eyJhbGciOiJIUzI1NiJ9.supersecret.sig",
                "channel_id": "ch-2",
                "room_name": "mumbo-live-ch-2",
                "stream_node_id": "node-b",
                "stream_node_region": "eu-west",
                "role": "viewer"
            }"#,
        )
        .expect("stream room json");
        let debug = format!("{stream_params:?}");
        assert!(!debug.contains("eyJhbGci"));
        assert!(!debug.contains("supersecret"));
        assert!(!debug.contains("secret-query-jwt"));
        assert!(debug.contains("[redacted]"));
    }

    #[test]
    fn mock_transport_split_node_lifecycle_cold_switch_and_failure_isolation() {
        let mut transport = MockVoiceTransport::new();
        let mut primary = sample_join("ch-1", "mumbo-ch-1");
        primary.url = "wss://node-a.example.com:7880".to_string();
        primary.voice_node_id = Some("node-a".to_string());
        primary.stream_node_id = Some("node-b".to_string());
        primary.stream_split = true;
        primary.live_room_name = Some("mumbo-live-ch-1".to_string());
        transport
            .connect(primary.clone(), VoiceMediaOptions::default())
            .expect("connect primary node A");

        let stream_join = StreamRoomJoinParams {
            url: "wss://node-b.example.com:7880".to_string(),
            token: "eyJhbGciOiJIUzI1NiJ9.nodeb.sig".to_string(),
            channel_id: "ch-1".to_string(),
            room_name: "mumbo-live-ch-1".to_string(),
            stream_node_id: Some("node-b".to_string()),
            stream_node_region: Some("eu-west".to_string()),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            role: Some("publisher".to_string()),
        };
        let gen_before = transport.stream_room_generation();
        transport
            .connect_stream_room(stream_join.clone())
            .expect("connect stream room node B");
        let gen_connected = transport.stream_room_generation();
        assert!(gen_connected > gen_before);
        assert_eq!(transport.recording_start_count(), 0);
        assert_eq!(transport.state(), VoiceConnectionState::Connected);
        let status = transport.stream_room_status();
        assert_eq!(status.state, VoiceConnectionState::Connected);
        assert!(status.stream_split);
        assert_eq!(status.stream_node_id.as_deref(), Some("node-b"));
        assert_eq!(status.stream_node_region.as_deref(), Some("eu-west"));
        assert_eq!(status.room_name.as_deref(), Some("mumbo-live-ch-1"));
        assert_eq!(status.last_error, None);

        // Invalid parameters while stream_room is already Connected must NOT
        // overwrite status to Failed or disturb the active Node B stream room.
        let bad_rejoin = StreamRoomJoinParams {
            url: "https://node-z.example.com:7880?access_token=eyJhbGciOiJIUzI1NiJ9.bad.sig"
                .to_string(),
            token: "eyJhbGciOiJIUzI1NiJ9.badtok.sig".to_string(),
            channel_id: "ch-1".to_string(),
            room_name: "mumbo-live-ch-1".to_string(),
            stream_node_id: Some("node-z".to_string()),
            stream_node_region: None,
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            role: Some("publisher".to_string()),
        };
        let invalid_err = transport
            .connect_stream_room(bad_rejoin)
            .expect_err("invalid rejoin URL rejected");
        assert!(!invalid_err.to_string().contains("eyJhbGci"));
        assert!(!invalid_err.to_string().contains("badtok"));
        let intact_status = transport.stream_room_status();
        assert_eq!(intact_status.state, VoiceConnectionState::Connected);
        assert_eq!(intact_status.stream_node_id.as_deref(), Some("node-b"));
        assert_eq!(intact_status.room_name.as_deref(), Some("mumbo-live-ch-1"));
        assert_eq!(intact_status.last_error, None);
        assert_eq!(transport.stream_room_generation(), gen_connected);

        // Same-origin primary switch keeping identical stream target retains stream_room.
        let g1 =
            transport.begin_warm_switch("ch-1", "mumbo-ch-1", "wss://node-a.example.com:7880/rtc");
        assert!(transport
            .switch_channel_warm(g1, primary.clone(), VoiceMediaOptions::default())
            .expect("same target switch"));
        assert_eq!(transport.cold_teardown_count(), 0);
        assert_eq!(transport.stream_room_generation(), gen_connected);
        assert_eq!(
            transport.stream_room_status().state,
            VoiceConnectionState::Connected
        );

        // Same-origin primary switch changing stream_node_id deterministically tears down stream_room.
        let mut changed_stream = primary.clone();
        changed_stream.channel_id = "ch-2".to_string();
        changed_stream.room_name = "mumbo-ch-2".to_string();
        changed_stream.stream_node_id = Some("node-c".to_string());
        changed_stream.live_room_name = Some("mumbo-live-ch-2".to_string());
        let g2 = transport.begin_warm_switch("ch-2", "mumbo-ch-2", "wss://node-a.example.com:7880");
        assert!(transport
            .switch_channel_warm(g2, changed_stream, VoiceMediaOptions::default())
            .expect("stream node change switch"));
        assert_eq!(transport.cold_teardown_count(), 0);
        assert!(transport.stream_room_generation() > gen_connected);
        assert_eq!(
            transport.stream_room_status().state,
            VoiceConnectionState::Disconnected
        );
        assert_eq!(transport.stream_room_status().stream_node_id, None);

        // Reconnect stream_room on node-c, then cross-node primary switch Node A -> Node B forces cold teardown.
        let mut node_c = stream_join.clone();
        node_c.stream_node_id = Some("node-c".to_string());
        node_c.room_name = "mumbo-live-ch-2".to_string();
        transport.connect_stream_room(node_c).expect("reconnect c");
        let gen_c = transport.stream_room_generation();

        let mut cross_node = primary;
        cross_node.url = "wss://node-d.example.com:7880".to_string();
        cross_node.voice_node_id = Some("node-d".to_string());
        cross_node.stream_node_id = Some("node-c".to_string());
        cross_node.live_room_name = Some("mumbo-live-ch-2".to_string());
        let g3 = transport.begin_warm_switch("ch-3", "mumbo-ch-3", "wss://node-d.example.com:7880");
        assert!(transport
            .switch_channel_warm(g3, cross_node, VoiceMediaOptions::default())
            .expect("cross node switch"));
        assert_eq!(transport.cold_teardown_count(), 1);
        assert!(transport.stream_room_generation() > gen_c);
        assert_eq!(
            transport.stream_room_status().state,
            VoiceConnectionState::Disconnected
        );

        // Node B connect failure preserves active primary Voice session and redacts secrets.
        transport.set_next_stream_room_error(Some(
            "connect failed wss://node-b.example.com:7880?access_token=eyJhbGciOiJIUzI1NiJ9.leak.sig&stream_key=sk_live_999"
                .to_string(),
        ));
        let err = transport
            .connect_stream_room(stream_join)
            .expect_err("injected node B failure");
        let err_msg = err.to_string();
        assert!(!err_msg.contains("eyJhbGci"));
        assert!(!err_msg.contains("leak"));
        assert!(!err_msg.contains("sk_live_999"));
        assert!(!err_msg.contains("access_token="));
        assert!(!err_msg.contains("wss://node-b.example.com"));
        assert_eq!(transport.state(), VoiceConnectionState::Connected);
        assert_eq!(
            transport.active_join().map(|j| j.room_name.as_str()),
            Some("mumbo-ch-1")
        );
        let failed_status = transport.stream_room_status();
        assert!(matches!(
            failed_status.state,
            VoiceConnectionState::Failed { .. }
        ));
        let last_err = failed_status.last_error.expect("sanitized last_error");
        assert!(!last_err.contains("eyJhbGci"));
        assert!(!last_err.contains("sk_live_999"));
        assert_eq!(transport.recording_start_count(), 0);

        // Primary disconnect deterministically clears secondary stream room state.
        transport.disconnect().expect("disconnect primary");
        let post_dc = transport.stream_room_status();
        assert_eq!(post_dc.state, VoiceConnectionState::Disconnected);
        assert!(!post_dc.stream_split);
        assert_eq!(post_dc.stream_node_id, None);
        assert_eq!(post_dc.room_name, None);
        assert_eq!(post_dc.last_error, None);
    }

    #[test]
    fn audio_mix_participant_filter_hides_mixer_from_roster_count_notifications_and_speaking() {
        let mut transport = MockVoiceTransport::new();
        transport
            .connect(
                VoiceJoinParams {
                    url: "ws://127.0.0.1:7880".to_string(),
                    token: "test-token".to_string(),
                    channel_id: "general".to_string(),
                    room_name: "mumbo-general".to_string(),
                    identity: "alice".to_string(),
                    display_name: "Alice".to_string(),
                    voice_node_id: None,
                    voice_node_region: None,
                    stream_node_id: None,
                    stream_node_region: None,
                    stream_split: false,
                    live_room_name: None,
                },
                VoiceMediaOptions::default(),
            )
            .expect("connect");

        transport
            .configure_audio_mix(audio_mix::AudioMixSessionConfig {
                token_config: audio_mix::TokenAudioMixConfig {
                    mode: audio_mix::DownlinkAudioMode::Mixed,
                    reason: audio_mix::AudioMixReason::Default,
                    mixer_identity: audio_mix::DEFAULT_MIXER_IDENTITY.to_string(),
                    mix_track_name: audio_mix::mix_track_name_for("alice"),
                    sample_rate_hz: audio_mix::DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
                    channels: audio_mix::DEFAULT_AUDIO_MIX_CHANNELS,
                },
                e2ee_active: false,
                has_e2ee_key: false,
                own_identity: Some("alice".to_string()),
                server_audio_mix_supported: Some(true),
                speakers: std::collections::BTreeMap::new(),
            })
            .expect("configure audio mix");

        // Hidden mixer joins -> never enters participants, count, or join notifications.
        transport.simulate_participant_connected(
            ParticipantState {
                identity: "mumbo-mixer".to_string(),
                display_name: "Mixer".to_string(),
                is_muted: false,
                is_speaking: true,
                is_deafened: false,
                audio_level: 0.9,
            },
            10,
        );
        transport.simulate_participant_connected(
            ParticipantState {
                identity: " MUMBO-MIXER ".to_string(),
                display_name: "Mixer".to_string(),
                is_muted: false,
                is_speaking: false,
                is_deafened: false,
                audio_level: 0.0,
            },
            15,
        );
        assert_eq!(transport.participants().len(), 1);
        assert_eq!(transport.participants()[0].identity, "alice");
        assert!(transport.drain_participant_notifications().is_empty());

        // Human remote joins -> appears normally.
        transport.simulate_participant_connected(
            ParticipantState {
                identity: "bob".to_string(),
                display_name: "Bob".to_string(),
                is_muted: false,
                is_speaking: false,
                is_deafened: false,
                audio_level: 0.0,
            },
            20,
        );
        assert_eq!(transport.participants().len(), 2);
        assert_eq!(
            transport.drain_participant_notifications(),
            vec![MockParticipantNotification::Joined("bob".to_string())]
        );

        // Mix track decoded PCM audio level must NEVER set is_speaking on any participant.
        transport.simulate_mix_track_audio_level(0.95);
        for p in transport.participants() {
            assert!(
                !p.is_speaking,
                "mix track PCM must not mark {} as speaking",
                p.identity
            );
            assert_eq!(p.audio_level, 0.0);
        }

        // Hidden mixer disconnects -> never emits leave notification, triggers fallback.
        transport.simulate_participant_disconnected("mumbo-mixer", 30);
        assert!(transport.drain_participant_notifications().is_empty());
        assert_eq!(transport.participants().len(), 2);
        let actions = transport.drain_audio_mix_actions();
        assert!(actions.iter().any(|a| matches!(
            a,
            audio_mix::AudioMixAction::FallbackToDirect {
                reason: audio_mix::AudioMixReason::MixerUnavailable
            }
        )));
    }

    #[test]
    fn audio_mix_speaking_indicators_work_in_mixed_mode_with_zero_raw_tracks_subscribed() {
        let mut transport = MockVoiceTransport::new();
        transport
            .connect(
                VoiceJoinParams {
                    url: "ws://127.0.0.1:7880".to_string(),
                    token: "test-token".to_string(),
                    channel_id: "general".to_string(),
                    room_name: "mumbo-general".to_string(),
                    identity: "alice".to_string(),
                    display_name: "Alice".to_string(),
                    voice_node_id: None,
                    voice_node_region: None,
                    stream_node_id: None,
                    stream_node_region: None,
                    stream_split: false,
                    live_room_name: None,
                },
                VoiceMediaOptions::default(),
            )
            .expect("connect");

        transport
            .configure_audio_mix(audio_mix::AudioMixSessionConfig {
                token_config: audio_mix::TokenAudioMixConfig {
                    mode: audio_mix::DownlinkAudioMode::Mixed,
                    reason: audio_mix::AudioMixReason::Default,
                    mixer_identity: audio_mix::DEFAULT_MIXER_IDENTITY.to_string(),
                    mix_track_name: audio_mix::mix_track_name_for("alice"),
                    sample_rate_hz: audio_mix::DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
                    channels: audio_mix::DEFAULT_AUDIO_MIX_CHANNELS,
                },
                e2ee_active: false,
                has_e2ee_key: false,
                own_identity: Some("alice".to_string()),
                server_audio_mix_supported: Some(true),
                speakers: std::collections::BTreeMap::new(),
            })
            .expect("configure mixed");

        transport
            .push_audio_mix_event_at(audio_mix::AudioMixEvent::MixTrackSubscribed, 20)
            .expect("mix subscribed");
        transport.simulate_participant_connected(
            ParticipantState {
                identity: "bob".to_string(),
                display_name: "Bob".to_string(),
                is_muted: false,
                is_speaking: false,
                is_deafened: false,
                audio_level: 0.0,
            },
            30,
        );

        // Zero raw tracks subscribed in Mixed mode.
        assert!(transport.subscribed_direct_tracks().is_empty());

        // Simulated SFU ActiveSpeakersChanged lights up bob, ignores local alice and mumbo-mixer.
        transport.simulate_active_speakers_changed(&[
            ("bob", 0.72),
            ("alice", 0.88),
            ("mumbo-mixer", 0.99),
        ]);
        let roster = transport.participants();
        let alice = roster.iter().find(|p| p.identity == "alice").unwrap();
        let bob = roster.iter().find(|p| p.identity == "bob").unwrap();
        assert!(!alice.is_speaking);
        assert_eq!(alice.audio_level, 0.0);
        assert!(bob.is_speaking);
        assert!((bob.audio_level - 0.72).abs() < 1e-6);

        // Absent from next ActiveSpeakersChanged clears bob's speaking indicator.
        transport.simulate_active_speakers_changed(&[]);
        let roster = transport.participants();
        let bob = roster.iter().find(|p| p.identity == "bob").unwrap();
        assert!(!bob.is_speaking);
        assert_eq!(bob.audio_level, 0.0);

        // With no PCM observed (Mixed mode), AtomicAudioMeter::fused_state falls
        // back to the server report identically to Direct mode.
        let meter = AtomicAudioMeter::new();
        assert_eq!(meter.fused_state(1_000, true, 0.65, false), (0.65, true));
        assert_eq!(meter.fused_state(1_000, false, 0.0, false), (0.0, false));
        assert_eq!(meter.fused_state(1_000, true, 0.65, true), (0.0, false));
    }
}
