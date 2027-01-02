//! Standalone 48 kHz stereo mix-minus DSP engine and optional LiveKit worker
//! (`--features livekit`) for Mumbo server-side mixed downlink audio (ADR-0009).
//!
//! Default features stay pure-Rust and zero-heavy-dependency (only `serde` and
//! `serde_json`) so offline CI builds and tests compile without WebRTC, a C++
//! toolchain, `tokio`, or an HTTP client.
//!
//! # Architecture
//!
//! - [`dsp`]: per-sample linear gain ramps, priority-speaker ducking envelope,
//!   C1-continuous soft-clip limiter, digital silence detection, and PCM
//!   conversion helpers.
//! - [`graph`]: [`MixerRoom`] room graph producing per-listener 48 kHz stereo
//!   20 ms (`960` frames/channel, `1_920` interleaved `f32` samples) mix-minus
//!   outputs with zero steady-state per-tick heap allocation.
//! - [`control`]: wire-compatible `serde` models for `mumbo-server`'s
//!   `/api/v1/internal/mixer/*` contract (ADR-0009 / `protocol/openapi.yaml`)
//!   and [`SecretString`] redaction wrappers.
//! - [`permissions`]: pure per-listener track subscription permission builder
//!   (`all_participants_allowed = false`, one entry per listener with only that
//!   listener's `mumbo-mix:<listener_identity>` track SID).
//! - [`room_state`]: pure room-session reconciliation state machine covering
//!   same-room `mixed` + `direct` coexistence, live in-room mode transitions,
//!   input track filtering, bounded 3-frame jitter queues, and zero-idle room
//!   teardown.
//! - `worker` (`#[cfg(feature = "livekit")]`): LiveKit room connections,
//!   internal control-plane client, permission enforcement, and graceful
//!   shutdown.

pub mod control;
pub mod dsp;
pub mod graph;
pub mod permissions;
pub mod room_state;

#[cfg(feature = "livekit")]
pub mod worker;

/// Audio sample rate used throughout the mixer pipeline (48 kHz).
pub const SAMPLE_RATE_HZ: u32 = 48_000;
/// Number of interleaved output audio channels (stereo).
pub const CHANNELS: usize = 2;
/// Mixer frame tick duration in milliseconds (20 ms).
pub const FRAME_MS: u32 = 20;
/// Number of frames per channel in one 20 ms tick (`48_000 * 20 / 1_000 = 960`).
pub const FRAMES_PER_CHANNEL: usize = 960;
/// Total interleaved `f32` samples per 20 ms stereo frame (`960 * 2 = 1_920`).
pub const INTERLEAVED_SAMPLES: usize = FRAMES_PER_CHANNEL * CHANNELS;

/// Reserved hidden LiveKit participant identity for the server-side mixer.
pub const MIXER_IDENTITY: &str = "mumbo-mixer";
/// Track name prefix for per-listener mixed downlink tracks (`mumbo-mix:<identity>`).
pub const MIX_TRACK_PREFIX: &str = "mumbo-mix:";

/// Minimum allowed linear speaker gain (`0.0`).
pub const MIN_SPEAKER_GAIN: f32 = 0.0;
/// Maximum allowed linear speaker gain (`3.0`).
pub const MAX_SPEAKER_GAIN: f32 = 3.0;
/// Default linear speaker gain when a speaker is absent from preferences (`1.0`).
pub const DEFAULT_SPEAKER_GAIN: f32 = 1.0;

/// Default Opus bitrate ceiling (bps) for published stereo mix tracks.
pub const DEFAULT_MIX_BITRATE_BPS: u64 = 96_000;

/// Formats the canonical per-listener mix track name (`mumbo-mix:<identity>`).
pub fn mix_track_name(listener_identity: &str) -> String {
    format!("{MIX_TRACK_PREFIX}{listener_identity}")
}

/// Reports whether `identity` matches the reserved `mumbo-mixer` identity
/// (case-insensitive, whitespace-trimmed, matching ADR-0009 §1).
pub fn is_mixer_identity(identity: &str) -> bool {
    identity.trim().eq_ignore_ascii_case(MIXER_IDENTITY)
}

pub use control::{
    is_valid_worker_id, ApiErrorDetail, ApiErrorEnvelope, AudioMixMode, AudioMixSpeakerPreference,
    ChannelAudioProfile, MixerAckRequest, MixerAckResponse, MixerAssignmentsResponse,
    MixerHeartbeatRequest, MixerHeartbeatResponse, MixerListenerAssignment, MixerRoomAssignment,
    MixerRoomTokenRequest, MixerRoomTokenResponse, SecretString,
};
pub use dsp::{
    frame_rms_stereo, is_digital_silence, sanitize_sample, soft_clip_limiter,
    validate_and_clamp_gain, DUCKING_ATTACK_MS, DUCKING_RELEASE_MS, DUCKING_TARGET_GAIN,
    DUCKING_THRESHOLD_DBFS, DUCKING_THRESHOLD_RMS, LIMITER_HEADROOM, LIMITER_KNEE,
};
pub use graph::{MixOutput, MixerError, MixerRoom, SpeakerMixConfig, TickResult};
pub use permissions::{
    build_listener_permissions, deny_all_permissions, ListenerTrackPermission,
    TrackSubscriptionPermissionSet,
};
pub use room_state::{
    should_subscribe_remote_track, ParticipantVisibility, RemoteTrackKind, RemoteTrackSource,
    RoomAction, RoomLeaveReason, RoomSessionState, SpeakerJitterQueue, MAX_JITTER_QUEUE_FRAMES,
};
