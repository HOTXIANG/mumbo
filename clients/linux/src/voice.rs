//! Voice transport abstraction decoupling GTK4 UI and session logic from the
//! live LiveKit Rust SDK (`livekit` crate).
//!
//! Mirrors `VoiceTransport` in `clients/apple` and `IVoiceTransport` in
//! `clients/windows` so session and UI tests run offline and fast.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;
use std::time::Duration;

use mumbo_core::mcp::VoiceConnectionState;
use mumbo_core::JoinTokenResponse;
pub use mumbo_voice::audio_mix::{
    clamp_speaker_volume, is_mixer_identity, mix_track_name_for, validate_speaker_identity,
    validate_speaker_preferences, AudioMixAction, AudioMixCoordinator, AudioMixEvent,
    AudioMixPreferences, AudioMixPreferencesUpdate, AudioMixReason, AudioMixSessionConfig,
    AudioMixStatus, AudioMixSubscriptionRouter, AudioMixSyncState, AudioMixValidationError,
    DownlinkAudioMode, RemoteAudioPublication, RemoteAudioTrackSource, RouteDecision,
    SpeakerMixPreference, SubscriptionDecision, SubscriptionReason, TokenAudioMixConfig,
    AUDIO_MIX_ACK_TIMEOUT_MS, AUDIO_MIX_GRACE_MS, AUDIO_MIX_RETURN_STABLE_MS,
    DEFAULT_AUDIO_MIX_CHANNELS, DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ, DEFAULT_MIXER_IDENTITY,
    DEFAULT_SPEAKER_VOLUME, MAX_SPEAKER_IDENTITY_BYTES, MAX_SPEAKER_PREFERENCES,
    MAX_SPEAKER_VOLUME, MIN_SPEAKER_VOLUME, MIX_TRACK_NAME_PREFIX,
};
pub use mumbo_voice::channel_switch::{
    is_same_server_origin, sanitize_switch_error, ChannelSwitchPhase,
    ChannelSwitchTransitionSnapshot,
};
pub use mumbo_voice::{
    clamp_loopback_gain, linux_audio_role_env_vars, resolve_active_aec_mode,
    resolve_local_speaking, ActiveAecMode, AudioRole, AudioRoleStatus, LiveVideoTrackOrigin,
    LiveVideoTrackSource, LocalMicPreviewController, LocalSpeakingInputs, LoopbackMode,
    LoopbackState, LoopbackTelemetry, ScreenAudioTrackSource, ScreenSharePreset,
    ServerLoopbackParams, StreamRoomJoinParams, StreamRoomStatusSnapshot, LOOPBACK_DEFAULT_GAIN,
    MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS, SCREEN_AUDIO_VOLUME_BACKEND,
};
use serde::{Deserialize, Serialize};

/// Returns `true` when `identity` matches either `configured_mixer_identity` or
/// the reserved [`DEFAULT_MIXER_IDENTITY`] (`"mumbo-mixer"`).
pub fn is_hidden_mixer_participant(identity: &str, configured_mixer_identity: &str) -> bool {
    is_mixer_identity(identity, configured_mixer_identity)
        || is_mixer_identity(identity, DEFAULT_MIXER_IDENTITY)
}

/// Evaluates an ADR-0009 remote audio publication using identity-first routing:
/// `participant_identity == mixer_identity` is checked BEFORE `TrackSource`
/// because `mumbo-mixer` publishes `mumbo-mix:<listener>` with
/// `TrackSource::Microphone`.
pub fn route_remote_audio_publication(
    router: &AudioMixSubscriptionRouter,
    publication: &RemoteAudioPublication,
) -> RouteDecision {
    router.decide(publication)
}

/// Computes the Linux PulseAudio / PipeWire environment variable pairs from
/// [`linux_audio_role_env_vars`] that are currently unset according to `is_set`.
///
/// Never overrides explicit user-supplied values (including `phone` or custom
/// `PIPEWIRE_PROPS` strings).
pub fn missing_linux_audio_role_env_vars<F>(
    role: AudioRole,
    mut is_set: F,
) -> Vec<(&'static str, &'static str)>
where
    F: FnMut(&str) -> bool,
{
    linux_audio_role_env_vars(role)
        .iter()
        .copied()
        .filter(|(key, _)| !is_set(key))
        .collect()
}

/// Applies non-`phone` PulseAudio / PipeWire role environment variables at most
/// once per process on Linux before the first `PlatformAudio::new()` call,
/// strictly preserving explicit user environment overrides.
///
/// No-op on non-Linux platforms.
pub fn ensure_linux_pre_adm_audio_role_env_once(role: AudioRole) {
    #[cfg(target_os = "linux")]
    {
        use std::sync::Once;
        static APPLIED: Once = Once::new();
        APPLIED.call_once(|| {
            let missing =
                missing_linux_audio_role_env_vars(role, |key| std::env::var_os(key).is_some());
            for (key, value) in missing {
                std::env::set_var(key, value);
            }
        });
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = role;
    }
}

/// Metadata returned when polling an RGBA8888 video frame (`[R, G, B, A]`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VideoFrameMeta {
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub timestamp_us: i64,
}

/// Snapshot of local screen-share publishing state matching the `mumbo-voice` C ABI.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocalScreenShareSnapshot {
    pub enabled: bool,
    pub preset: ScreenSharePreset,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub max_bitrate_bps: u64,
    pub track_sid: Option<String>,
    pub last_error: Option<String>,
}

impl Default for LocalScreenShareSnapshot {
    fn default() -> Self {
        let preset = ScreenSharePreset::default();
        Self {
            enabled: false,
            preset,
            width: preset.width(),
            height: preset.height(),
            fps: preset.fps(),
            max_bitrate_bps: preset.max_bitrate_bps(),
            track_sid: None,
            last_error: None,
        }
    }
}

/// Redacted metadata for a discovered remote video track matching the C ABI schema.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LiveVideoTrackSnapshot {
    pub track_sid: String,
    pub participant_identity: String,
    pub participant_name: String,
    pub source: LiveVideoTrackSource,
    pub origin: LiveVideoTrackOrigin,
    pub subscribed: bool,
    pub muted: bool,
    pub width: u32,
    pub height: u32,
    pub simulcasted: bool,
    pub has_frame: bool,
    pub last_timestamp_us: i64,
    pub dropped_frames: u64,
    pub paired_audio_track_sid: Option<String>,
    pub screen_audio_volume: f32,
}

/// Redacted metadata for an independently controlled screen/WHIP audio track.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LiveScreenAudioTrackSnapshot {
    pub track_sid: String,
    pub participant_identity: String,
    pub source: ScreenAudioTrackSource,
    pub volume: f32,
    pub muted: bool,
    pub effective_enabled: bool,
    pub volume_backend: String,
}

/// Strictly redacted snapshot returned by `VoiceTransport::live_tracks_snapshot`,
/// matching `mumbo_voice_live_tracks_json` verbatim.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LiveTracksSnapshot {
    pub max_concurrent_streams: usize,
    pub subscribed_video_count: usize,
    pub default_screen_audio_volume: f32,
    pub local_screen_share: LocalScreenShareSnapshot,
    pub video_tracks: Vec<LiveVideoTrackSnapshot>,
    pub screen_audio_tracks: Vec<LiveScreenAudioTrackSnapshot>,
}

impl Default for LiveTracksSnapshot {
    fn default() -> Self {
        Self {
            max_concurrent_streams: MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS,
            subscribed_video_count: 0,
            default_screen_audio_volume: 1.0,
            local_screen_share: LocalScreenShareSnapshot::default(),
            video_tracks: Vec::new(),
            screen_audio_tracks: Vec::new(),
        }
    }
}

fn from_mumbo_voice_live_tracks_snapshot(
    raw: mumbo_voice::LiveTracksSnapshot,
) -> LiveTracksSnapshot {
    LiveTracksSnapshot {
        max_concurrent_streams: raw.max_concurrent_streams,
        subscribed_video_count: raw.subscribed_video_count,
        default_screen_audio_volume: raw.default_screen_audio_volume,
        local_screen_share: LocalScreenShareSnapshot {
            enabled: raw.local_screen_share.enabled,
            preset: raw.local_screen_share.preset,
            width: raw.local_screen_share.width,
            height: raw.local_screen_share.height,
            fps: raw.local_screen_share.fps,
            max_bitrate_bps: raw.local_screen_share.max_bitrate_bps,
            track_sid: raw.local_screen_share.track_sid,
            last_error: raw.local_screen_share.last_error,
        },
        video_tracks: raw
            .video_tracks
            .into_iter()
            .map(|t| LiveVideoTrackSnapshot {
                track_sid: t.track_sid,
                participant_identity: t.participant_identity,
                participant_name: t.participant_name,
                source: t.source,
                origin: t.origin,
                subscribed: t.subscribed,
                muted: t.muted,
                width: t.width,
                height: t.height,
                simulcasted: t.simulcasted,
                has_frame: t.has_frame,
                last_timestamp_us: t.last_timestamp_us,
                dropped_frames: t.dropped_frames,
                paired_audio_track_sid: t.paired_audio_track_sid,
                screen_audio_volume: t.screen_audio_volume,
            })
            .collect(),
        screen_audio_tracks: raw
            .screen_audio_tracks
            .into_iter()
            .map(|a| LiveScreenAudioTrackSnapshot {
                track_sid: a.track_sid,
                participant_identity: a.participant_identity,
                source: a.source,
                volume: a.volume,
                muted: a.muted,
                effective_enabled: a.effective_enabled,
                volume_backend: a.volume_backend,
            })
            .collect(),
    }
}

fn map_video_stage_error(err: mumbo_voice::VideoStageError) -> VoiceError {
    match err {
        mumbo_voice::VideoStageError::LimitExceeded(msg) => {
            VoiceError::LimitExceeded(sanitize_switch_error(&msg))
        }
        other => VoiceError::Transport(sanitize_switch_error(&other.to_string())),
    }
}

/// Strictly redacted snapshot of the latest channel switch transition.
///
/// Alias of [`ChannelSwitchTransitionSnapshot`] from `mumbo-voice` so no
/// JWTs, raw tokens, URL query strings, credentials, or E2EE keys ever appear
/// in `Debug`, `Display`, or serialized status payloads.
pub type ChannelSwitchStatus = ChannelSwitchTransitionSnapshot;

fn validate_join_token(token: &JoinTokenResponse) -> Result<(), VoiceError> {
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
    Ok(())
}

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

impl From<&ReconnectPolicy> for mumbo_voice::ReconnectPolicy {
    fn from(policy: &ReconnectPolicy) -> Self {
        Self {
            initial_delay_ms: policy.base_delay.as_millis().min(u64::MAX as u128) as u64,
            max_delay_ms: policy.max_delay.as_millis().min(u64::MAX as u128) as u64,
            multiplier: policy.multiplier,
            jitter_ratio: policy.jitter_ratio,
            max_attempts: Some(policy.max_attempts),
        }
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

impl TransmitMode {
    /// Returns `true` when transmission is controlled by push-to-talk hold/release.
    pub const fn is_push_to_talk(self) -> bool {
        matches!(self, Self::PushToTalk)
    }

    /// Maps the Linux transmit mode to the shared `mumbo_voice` enum.
    pub const fn to_voice_mode(self) -> mumbo_voice::TransmitMode {
        match self {
            Self::VoiceActivity => mumbo_voice::TransmitMode::Vad,
            Self::PushToTalk => mumbo_voice::TransmitMode::Ptt,
        }
    }
}

/// Errors returned by [`VoiceTransport`] operations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VoiceError {
    InvalidToken(String),
    NotConnected,
    /// Maps to `MUMBO_VOICE_ERR_LIMIT` (`-8`), e.g. subscribing to a 3rd video track.
    LimitExceeded(String),
    Transport(String),
}

impl fmt::Display for VoiceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidToken(msg) => write!(f, "invalid join token: {msg}"),
            Self::NotConnected => f.write_str("voice transport is not connected"),
            Self::LimitExceeded(msg) => write!(f, "limit exceeded: {msg}"),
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

    /// Pulls any asynchronous state updates (participants, reconnect state,
    /// speaking levels) from the underlying voice backend.
    fn sync_from_backend(&mut self) {}

    /// Begins or supersedes a warm channel switch transition (latest-wins).
    /// Returns a monotonic non-zero generation ID when supported.
    fn begin_channel_switch(
        &mut self,
        _target_channel_id: &str,
        _target_room_name: &str,
        _target_server_url: &str,
    ) -> u64 {
        0
    }

    /// Performs a generation-fenced warm channel switch using `token`.
    ///
    /// Returns `Ok(true)` when committed, `Ok(false)` when `generation` was
    /// stale or cancelled (safe no-op), or `Err(...)` on failure.
    fn switch_channel_warm(
        &mut self,
        _generation: u64,
        token: &JoinTokenResponse,
    ) -> Result<bool, VoiceError> {
        self.connect(token)?;
        Ok(true)
    }

    /// Cancels an active switch matching `generation` (`0` cancels the active switch).
    fn cancel_channel_switch(&mut self, _generation: u64) -> bool {
        false
    }

    /// Marks an active switch matching `generation` as failed with a redacted reason.
    fn fail_channel_switch(&mut self, _generation: u64, _reason: &str) -> bool {
        false
    }

    /// Returns a strictly redacted snapshot of the latest channel switch status.
    fn channel_switch_status(&self) -> ChannelSwitchStatus {
        ChannelSwitchStatus::default()
    }

    fn loopback_state(&self) -> LoopbackState {
        LoopbackState::default()
    }

    fn set_loopback_local(&mut self, _enabled: bool) -> Result<(), VoiceError> {
        Ok(())
    }

    fn start_server_loopback(&mut self, _params: ServerLoopbackParams) -> Result<(), VoiceError> {
        Ok(())
    }

    fn stop_loopback(&mut self) -> Result<(), VoiceError> {
        Ok(())
    }

    fn set_loopback_gain(&mut self, _gain: f32) -> f32 {
        LOOPBACK_DEFAULT_GAIN
    }

    /// Enumerates available audio input and output devices without opening the
    /// microphone on cold start.
    fn list_audio_devices(&self) -> mumbo_voice::AudioDeviceList {
        mumbo_voice::AudioDeviceList::default()
    }

    /// Selects the preferred audio input device (`None` resets to system default).
    fn set_input_device(&mut self, device_id: Option<&str>) -> Result<(), VoiceError> {
        let _ = device_id;
        Ok(())
    }

    /// Selects the preferred audio output device (`None` resets to system default).
    fn set_output_device(&mut self, device_id: Option<&str>) -> Result<(), VoiceError> {
        let _ = device_id;
        Ok(())
    }

    /// Acquires a zero-uplink local microphone preview lease. Returns `true`
    /// on the `0 -> 1` transition when local preview capture should start.
    fn start_local_mic_preview(&mut self) -> Result<bool, VoiceError> {
        Ok(false)
    }

    /// Releases a zero-uplink local microphone preview lease. Returns `true`
    /// on the `1 -> 0` transition when local preview capture should stop.
    fn stop_local_mic_preview(&mut self) -> Result<bool, VoiceError> {
        Ok(false)
    }

    /// Immediately clears all active local mic preview leases (e.g. before
    /// joining voice or tearing down the app). Returns `true` if a preview
    /// was previously active.
    fn force_stop_local_mic_preview(&mut self) -> bool {
        false
    }

    /// Returns whether any zero-uplink local mic preview lease is active.
    fn is_local_mic_preview_active(&self) -> bool {
        false
    }

    /// Returns the normalized local mic preview level in `[0.0, 1.0]`.
    fn local_mic_preview_level(&self) -> f32 {
        0.0
    }

    /// Returns the normalized uplink-gated local microphone level in `[0.0, 1.0]`.
    /// Strictly `0.0` when muted, deafened, not speaking, or disconnected.
    fn local_audio_level(&self) -> f32 {
        0.0
    }

    /// Returns the pre-mute normalized local input monitor level in `[0.0, 1.0]`.
    /// Stays live while muted or deafened; `0.0` when silent or disconnected.
    fn local_input_monitor_level(&self) -> f32 {
        0.0
    }

    /// Returns the calibrated pre-mute local input monitor level in dBFS (`[-60.0, 0.0]`).
    fn local_input_monitor_dbfs(&self) -> f32 {
        mumbo_voice::METER_FLOOR_DBFS
    }

    /// Updates user-selectable audio quality options (`target_bitrate_bps`,
    /// `hi_res_audio`, and speech-only post-VAD `auto_gain_control`).
    fn set_audio_quality(
        &mut self,
        _target_bitrate_bps: Option<u64>,
        _hi_res_audio: bool,
        _auto_gain_control: bool,
    ) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Returns the configured desktop audio session role.
    fn audio_role(&self) -> AudioRole {
        AudioRole::NonDuckingMedia
    }

    /// Updates the desktop audio session role.
    fn set_audio_role(&mut self, _role: AudioRole) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Returns a strictly redacted [`AudioRoleStatus`] snapshot.
    fn audio_role_status(&self) -> AudioRoleStatus {
        let audio_role = self.audio_role();
        AudioRoleStatus {
            audio_role,
            applied_mechanism: if audio_role == AudioRole::SystemCallMode {
                "system_call_mode".to_string()
            } else {
                "uninitialized".to_string()
            },
            ..AudioRoleStatus::default()
        }
    }

    /// Prepares non-capturing audio preferences/quality state ahead of channel
    /// media connect (never opens microphone or capture hardware while idle).
    /// Returns elapsed duration in milliseconds.
    fn prepare_audio_for_join(
        &mut self,
        target_bitrate_bps: Option<u64>,
        hi_res_audio: bool,
        auto_gain_control: bool,
    ) -> Result<u64, VoiceError> {
        let start = std::time::Instant::now();
        self.set_audio_quality(target_bitrate_bps, hi_res_audio, auto_gain_control)?;
        Ok(start.elapsed().as_millis() as u64)
    }

    /// Returns elapsed duration in ms of the most recent non-capturing audio
    /// prep step (if recorded by the transport).
    fn last_prep_ms(&self) -> Option<u64> {
        None
    }

    /// Returns elapsed duration in ms of the most recent media connect or warm
    /// channel switch (if recorded by the transport).
    fn last_media_connect_ms(&self) -> Option<u64> {
        None
    }

    /// Updates transmit mode and post-VAD gate state used by
    /// [`mumbo_voice::resolve_local_speaking`].
    fn set_local_speaking_context(
        &mut self,
        _transmit_mode: TransmitMode,
        _ptt_active: bool,
        _processor_active: bool,
        _gate_open: bool,
    ) {
    }

    /// Returns a strictly redacted snapshot of remote video tracks, screen/WHIP
    /// audio tracks, and local screen-share state.
    fn live_tracks_snapshot(&self) -> LiveTracksSnapshot {
        LiveTracksSnapshot::default()
    }

    /// Explicitly subscribes or unsubscribes a remote video track (`max = 2`).
    fn set_video_track_subscribed(
        &mut self,
        _track_sid: &str,
        _subscribed: bool,
    ) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Polls the latest decoded RGBA8888 frame into `dst`, auto-resizing `dst`
    /// on `MUMBO_VOICE_ERR_BUFFER_TOO_SMALL (-9)` and returning `Ok(None)` on
    /// `MUMBO_VOICE_NO_FRAME (1)`.
    fn poll_video_frame_rgba(
        &mut self,
        _track_sid: &str,
        _dst: &mut Vec<u8>,
    ) -> Result<Option<VideoFrameMeta>, VoiceError> {
        Ok(None)
    }

    /// Sets independent playback volume for a screen_share/WHIP audio track
    /// (`None` updates default for current and future tracks).
    fn set_screen_audio_volume(
        &mut self,
        _track_sid: Option<&str>,
        _volume: f32,
    ) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Enables or disables local Track 1 screen-share publishing.
    fn set_screen_share_enabled(
        &mut self,
        _enabled: bool,
        _preset_json: Option<&str>,
    ) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Passes optional split-node routing metadata for the upcoming
    /// [`connect`](Self::connect) or [`switch_channel_warm`](Self::switch_channel_warm)
    /// call without altering `mumbo_core::JoinTokenResponse`.
    fn set_join_node_routing(&mut self, _routing: &crate::api::JoinTokenNodeRouting) {}

    /// Connects an independent secondary Live-Stream room on a split media node.
    ///
    /// Implementations must never start microphone capture on the secondary
    /// stream room, must keep the primary voice session alive on failure, and
    /// must scrub `params.token` on every exit path.
    fn connect_stream_room(&mut self, mut params: StreamRoomJoinParams) -> Result<(), VoiceError> {
        mumbo_voice::zeroize_string(&mut params.token);
        Err(VoiceError::Transport(
            "secondary stream room is not supported by this transport".to_string(),
        ))
    }

    /// Disconnects the secondary Live-Stream room without disturbing primary voice.
    fn disconnect_stream_room(&mut self) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Returns a strictly redacted status snapshot for the secondary Live-Stream room.
    fn stream_room_status(&self) -> StreamRoomStatusSnapshot {
        StreamRoomStatusSnapshot::default()
    }

    /// Returns `true` when an independent secondary split Live-Stream room is connected.
    fn is_stream_room_split(&self) -> bool {
        let status = self.stream_room_status();
        status.stream_split && matches!(status.state, mumbo_voice::VoiceConnectionState::Connected)
    }

    /// Returns the active secondary stream node region label, if available.
    fn active_stream_node_region(&self) -> Option<String> {
        self.stream_room_status().stream_node_region
    }

    /// Configures server-side mixed downlink audio for the current voice session.
    fn configure_audio_mix(&mut self, _config: AudioMixSessionConfig) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Resets per-room audio-mix state and clears any queued actions (used on
    /// disconnect, channel leave, or failed room join).
    fn reset_audio_mix(&mut self) {}

    /// Feeds an [`AudioMixEvent`] into the transport's audio-mix coordinator
    /// using the transport's monotonic clock.
    fn push_audio_mix_event(&mut self, _event: AudioMixEvent) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Feeds an [`AudioMixEvent`] at an explicit monotonic timestamp `now_ms`
    /// for deterministic offline tests.
    fn push_audio_mix_event_at(
        &mut self,
        event: AudioMixEvent,
        _now_ms: u64,
    ) -> Result<(), VoiceError> {
        self.push_audio_mix_event(event)
    }

    /// Drains pending [`AudioMixAction`]s queued by the audio-mix coordinator.
    fn drain_audio_mix_actions(&mut self) -> Vec<AudioMixAction> {
        Vec::new()
    }

    /// Returns a strictly redacted [`AudioMixStatus`] diagnostic snapshot.
    fn audio_mix_status(&self) -> AudioMixStatus {
        AudioMixStatus::default()
    }

    /// Returns a point-in-time [`AudioMixSubscriptionRouter`] snapshot.
    fn audio_mix_router(&self) -> AudioMixSubscriptionRouter {
        AudioMixSubscriptionRouter::default()
    }

    /// Returns whether the local listener's `mumbo-mix:<self>` track is
    /// currently subscribed.
    fn is_mix_track_subscribed(&self) -> bool {
        false
    }

    /// Returns the number of currently subscribed remote human direct audio tracks.
    fn subscribed_direct_track_count(&self) -> usize {
        self.participants()
            .iter()
            .filter(|p| {
                !p.is_local && !is_hidden_mixer_participant(&p.identity, DEFAULT_MIXER_IDENTITY)
            })
            .count()
    }

    /// Applies a local linear gain (`0.0..=3.0`) for a direct or split-out
    /// remote speaker without touching server-mixed speakers.
    fn set_remote_speaker_local_gain(
        &mut self,
        _identity: &str,
        _gain: f32,
    ) -> Result<(), VoiceError> {
        Ok(())
    }

    /// Returns the currently applied local linear gain for a remote speaker, if any.
    fn remote_speaker_local_gain(&self, _identity: &str) -> Option<f32> {
        None
    }

    /// Returns the number of single-speaker split ACK timeouts observed in the
    /// active voice session.
    fn audio_mix_ack_timeout_count(&self) -> u64 {
        0
    }
}

/// Offline in-memory [`VoiceTransport`] used for unit tests and UI previews
/// until the LiveKit Rust SDK (`livekit = "0.7"`) adapter is wired.
pub struct MockVoiceTransport {
    connection_state: VoiceConnectionState,
    active_channel_id: Option<String>,
    active_room_name: Option<String>,
    active_url: Option<String>,
    is_muted: bool,
    is_deafened: bool,
    is_transmitting: bool,
    transmit_mode: TransmitMode,
    ptt_active: bool,
    processor_active: Option<bool>,
    gate_open: Option<bool>,
    target_bitrate_bps: Option<u64>,
    hi_res_audio: bool,
    auto_gain_control: bool,
    audio_role: AudioRole,
    mock_audio_role_status: Option<AudioRoleStatus>,
    mock_hardware_aec_available: bool,
    participants: Vec<ParticipantState>,
    loopback: mumbo_voice::LoopbackController,
    mic_preview: LocalMicPreviewController,
    mock_audio_level: f32,
    mock_input_monitor_level: f32,
    switch_coordinator: mumbo_voice::channel_switch::ChannelSwitchCoordinator,
    video_stage: mumbo_voice::VideoStageController,
    allow_screen_share: bool,
    stream_room_status: StreamRoomStatusSnapshot,
    active_stream_url: Option<String>,
    pending_node_routing: Option<crate::api::JoinTokenNodeRouting>,
    mock_stream_room_role: Option<String>,
    mock_stream_room_fail_next: Option<String>,
    stream_room_connect_count: u64,
    stream_room_disconnect_count: u64,
    stream_room_mic_capture_count: u64,
    warm_switch_count: u64,
    disconnect_count: u64,
    last_prep_ms: Option<u64>,
    last_media_connect_ms: Option<u64>,
    prep_call_count: u64,
    audio_quality_call_count: u64,
    audio_role_call_count: u64,
    audio_mix: AudioMixCoordinator,
    audio_mix_actions: Vec<AudioMixAction>,
    audio_mix_origin: std::time::Instant,
    subscribed_direct_tracks: BTreeSet<String>,
    mix_track_subscribed: bool,
    mix_track_sid: Option<String>,
    local_speaker_gains: BTreeMap<String, f32>,
    e2ee_active: bool,
    mix_track_last_level: f32,
}

impl Default for MockVoiceTransport {
    fn default() -> Self {
        Self {
            connection_state: VoiceConnectionState::default(),
            active_channel_id: None,
            active_room_name: None,
            active_url: None,
            is_muted: false,
            is_deafened: false,
            is_transmitting: false,
            transmit_mode: TransmitMode::default(),
            ptt_active: false,
            processor_active: None,
            gate_open: None,
            target_bitrate_bps: Some(mumbo_voice::DEFAULT_VOICE_BITRATE_BPS),
            hi_res_audio: false,
            auto_gain_control: true,
            audio_role: AudioRole::NonDuckingMedia,
            mock_audio_role_status: None,
            mock_hardware_aec_available: false,
            participants: Vec::new(),
            loopback: mumbo_voice::LoopbackController::default(),
            mic_preview: LocalMicPreviewController::default(),
            mock_audio_level: 0.0,
            mock_input_monitor_level: 0.0,
            switch_coordinator: mumbo_voice::channel_switch::ChannelSwitchCoordinator::new(),
            video_stage: mumbo_voice::VideoStageController::new(),
            allow_screen_share: false,
            stream_room_status: StreamRoomStatusSnapshot::default(),
            active_stream_url: None,
            pending_node_routing: None,
            mock_stream_room_role: None,
            mock_stream_room_fail_next: None,
            stream_room_connect_count: 0,
            stream_room_disconnect_count: 0,
            stream_room_mic_capture_count: 0,
            warm_switch_count: 0,
            disconnect_count: 0,
            last_prep_ms: None,
            last_media_connect_ms: None,
            prep_call_count: 0,
            audio_quality_call_count: 0,
            audio_role_call_count: 0,
            audio_mix: AudioMixCoordinator::default(),
            audio_mix_actions: Vec::new(),
            audio_mix_origin: std::time::Instant::now(),
            subscribed_direct_tracks: BTreeSet::new(),
            mix_track_subscribed: false,
            mix_track_sid: None,
            local_speaker_gains: BTreeMap::new(),
            e2ee_active: false,
            mix_track_last_level: 0.0,
        }
    }
}

impl MockVoiceTransport {
    /// Creates a disconnected mock voice transport.
    pub fn new() -> Self {
        Self::default()
    }

    /// Returns the number of `prepare_audio_for_join` calls observed by this mock.
    pub fn prep_call_count(&self) -> u64 {
        self.prep_call_count
    }

    /// Returns the number of `set_audio_quality` calls observed by this mock.
    pub fn audio_quality_call_count(&self) -> u64 {
        self.audio_quality_call_count
    }

    /// Returns the number of `set_audio_role` calls observed by this mock.
    pub fn audio_role_call_count(&self) -> u64 {
        self.audio_role_call_count
    }

    /// Overrides the [`AudioRoleStatus`] returned by this mock for offline UI/state tests.
    pub fn set_mock_audio_role_status(&mut self, status: Option<AudioRoleStatus>) {
        self.mock_audio_role_status = status;
    }

    /// Configures whether the mock backend reports hardware AEC support while connected.
    pub fn set_mock_hardware_aec_available(&mut self, available: bool) {
        self.mock_hardware_aec_available = available;
    }

    /// Seeds a remote video track into the offline mock video stage controller.
    #[allow(clippy::too_many_arguments)]
    pub fn seed_remote_video_track(
        &mut self,
        track_sid: impl Into<String>,
        participant_identity: impl Into<String>,
        participant_name: impl Into<String>,
        source: LiveVideoTrackSource,
        width: u32,
        height: u32,
    ) {
        self.video_stage.upsert_video_track(
            track_sid.into(),
            participant_identity.into(),
            participant_name.into(),
            source,
            false,
            false,
            width,
            height,
            false,
        );
    }

    /// Seeds a screen-share/WHIP audio track into the offline mock controller.
    pub fn seed_screen_audio_track(
        &mut self,
        track_sid: impl Into<String>,
        participant_identity: impl Into<String>,
    ) {
        self.video_stage.register_audio_track(
            track_sid.into(),
            participant_identity.into(),
            false,
            true,
            false,
            false,
        );
    }

    /// Pushes an RGBA8888 frame into a subscribed mock video track.
    pub fn push_mock_video_frame_rgba(
        &mut self,
        track_sid: &str,
        width: u32,
        height: u32,
        stride: u32,
        timestamp_us: i64,
        pixels: &[u8],
    ) -> Result<(), VoiceError> {
        self.video_stage
            .store_video_frame_rgba(track_sid, width, height, stride, timestamp_us, pixels)
            .map_err(map_video_stage_error)
    }

    /// Returns the last configured target Opus bitrate (bps).
    pub fn target_bitrate_bps(&self) -> Option<u64> {
        self.target_bitrate_bps
    }

    /// Returns whether Hi-Res audio mode is enabled.
    pub fn hi_res_audio(&self) -> bool {
        self.hi_res_audio
    }

    /// Returns whether post-VAD auto gain control is enabled.
    pub fn auto_gain_control(&self) -> bool {
        self.auto_gain_control
    }

    /// Returns the number of committed same-server warm switches.
    pub fn warm_switch_count(&self) -> u64 {
        self.warm_switch_count
    }

    /// Returns the number of explicit full disconnects executed.
    pub fn disconnect_count(&self) -> u64 {
        self.disconnect_count
    }

    /// Returns the active primary voice server URL (for origin-check tests).
    pub fn active_voice_url(&self) -> Option<&str> {
        self.active_url.as_deref()
    }

    /// Returns the active secondary stream room URL (for split-node tests).
    pub fn active_stream_url(&self) -> Option<&str> {
        self.active_stream_url.as_deref()
    }

    /// Returns the active secondary stream room name, if connected.
    pub fn active_stream_room_name(&self) -> Option<&str> {
        self.stream_room_status.room_name.as_deref()
    }

    /// Returns the last role (`"viewer"` / `"broadcaster"`) connected on the stream room.
    pub fn mock_stream_room_role(&self) -> Option<&str> {
        self.mock_stream_room_role.as_deref()
    }

    /// Returns how many times the secondary stream room connected.
    pub fn stream_room_connect_count(&self) -> u64 {
        self.stream_room_connect_count
    }

    /// Returns how many times the secondary stream room was torn down.
    pub fn stream_room_disconnect_count(&self) -> u64 {
        self.stream_room_disconnect_count
    }

    /// Returns how many times microphone capture started on the secondary stream room
    /// (invariant: always `0`).
    pub fn stream_room_mic_capture_count(&self) -> u64 {
        self.stream_room_mic_capture_count
    }

    /// Forces the next [`VoiceTransport::connect_stream_room`] call to fail with
    /// `reason` without tearing down the primary voice room.
    pub fn set_fail_next_stream_room_connect(&mut self, reason: Option<String>) {
        self.mock_stream_room_fail_next = reason;
    }

    /// Injects a normalized local mic preview level for unit tests.
    /// Strictly ignored when no preview lease is active.
    pub fn inject_preview_level(&self, raw_level: f32, now_ms: u64) {
        self.mic_preview.observe_level(raw_level, now_ms);
    }

    /// Injects an uplink-gated mock audio level (`[0.0, 1.0]`) for unit tests.
    pub fn set_mock_local_audio_level(&mut self, level: f32) {
        self.mock_audio_level = mumbo_voice::sanitize_audio_level(level);
    }

    /// Injects a pre-mute local input monitor level (`[0.0, 1.0]`) for unit tests.
    /// Remains visible while muted/deafened when connected; `0.0` when disconnected.
    pub fn set_mock_input_monitor_level(&mut self, level: f32) {
        self.mock_input_monitor_level = mumbo_voice::sanitize_audio_level(level);
    }

    fn audio_mix_now_ms(&self) -> u64 {
        self.audio_mix_origin.elapsed().as_millis() as u64
    }

    fn is_hidden_mixer_identity(&self, identity: &str) -> bool {
        is_hidden_mixer_participant(identity, self.audio_mix.mixer_identity())
    }

    fn apply_mock_audio_mix_actions(&mut self, actions: Vec<AudioMixAction>) {
        for action in &actions {
            match action {
                AudioMixAction::SubscribeDirect { identity } => {
                    self.subscribed_direct_tracks.insert(identity.clone());
                }
                AudioMixAction::UnsubscribeDirect { identity } => {
                    self.subscribed_direct_tracks.remove(identity);
                    self.local_speaker_gains.remove(identity);
                }
                AudioMixAction::UnsubscribeMix => {
                    self.mix_track_subscribed = false;
                }
                AudioMixAction::ApplyLocalGain { identity, gain } => {
                    self.local_speaker_gains
                        .insert(identity.clone(), clamp_speaker_volume(*gain));
                }
                AudioMixAction::SubscribeMix
                | AudioMixAction::PushPreferences { .. }
                | AudioMixAction::FallbackToDirect { .. }
                | AudioMixAction::ReturnToMixed => {}
            }
        }
        self.audio_mix_actions.extend(actions);
    }

    /// Returns the set of remote human identities whose raw microphone tracks
    /// are currently subscribed in this mock transport.
    pub fn subscribed_direct_tracks(&self) -> &BTreeSet<String> {
        &self.subscribed_direct_tracks
    }

    /// Returns the map of locally applied per-speaker linear gains.
    pub fn local_speaker_gains(&self) -> &BTreeMap<String, f32> {
        &self.local_speaker_gains
    }

    /// Injects or updates a simulated remote participant for UI/test scenarios.
    /// Hidden `mumbo-mixer` service participants are strictly filtered out of
    /// `participants()` and routed to `MixerPresence { present: true }`.
    pub fn upsert_remote_participant(&mut self, participant: ParticipantState) {
        let now_ms = self.audio_mix_now_ms();
        self.simulate_participant_connected(participant, now_ms);
    }

    /// Simulates a LiveKit `ParticipantConnected` event at `now_ms`.
    pub fn simulate_participant_connected(&mut self, participant: ParticipantState, now_ms: u64) {
        if self.is_hidden_mixer_identity(&participant.identity) {
            let actions = self
                .audio_mix
                .handle_event(AudioMixEvent::MixerPresence { present: true }, now_ms);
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
        let actions = self.audio_mix.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: identity.clone(),
            },
            now_ms,
        );
        self.apply_mock_audio_mix_actions(actions);
        if self.audio_mix.effective_mode() == DownlinkAudioMode::Direct {
            self.subscribed_direct_tracks.insert(identity);
        }
    }

    /// Simulates a LiveKit `ParticipantDisconnected` event at `now_ms`.
    pub fn simulate_participant_disconnected(&mut self, identity: &str, now_ms: u64) {
        if self.is_hidden_mixer_identity(identity) {
            self.mix_track_sid = None;
            let actions = self
                .audio_mix
                .handle_event(AudioMixEvent::MixerPresence { present: false }, now_ms);
            self.apply_mock_audio_mix_actions(actions);
            return;
        }
        self.participants.retain(|p| p.identity != identity);
        self.subscribed_direct_tracks.remove(identity);
        self.local_speaker_gains.remove(identity);
        let actions = self.audio_mix.handle_event(
            AudioMixEvent::RemoteParticipantLeft {
                identity: identity.to_string(),
            },
            now_ms,
        );
        self.apply_mock_audio_mix_actions(actions);
    }

    /// Simulates a LiveKit `TrackPublished` event, applying identity-first
    /// routing (mixer identity checked BEFORE `TrackSource`).
    pub fn simulate_remote_track_published(
        &mut self,
        publication: &RemoteAudioPublication,
        sid: &str,
        now_ms: u64,
    ) -> RouteDecision {
        let from_mixer = self.is_hidden_mixer_identity(&publication.participant_identity);
        if from_mixer {
            let expected = self.audio_mix.mix_track_name();
            if !expected.is_empty() && publication.track_name == expected {
                self.mix_track_sid = Some(sid.to_string());
                let actions = self.audio_mix.handle_event(
                    AudioMixEvent::MixTrackPublished {
                        sid: sid.to_string(),
                    },
                    now_ms,
                );
                self.apply_mock_audio_mix_actions(actions);
            }
        }
        let router = self.audio_mix.router();
        route_remote_audio_publication(&router, publication)
    }

    /// Simulates a LiveKit `TrackSubscribed` event, gating strictly on the
    /// identity-first [`AudioMixSubscriptionRouter`] to prevent race double audio.
    pub fn simulate_remote_track_subscribed(
        &mut self,
        publication: &RemoteAudioPublication,
        sid: &str,
        now_ms: u64,
    ) -> RouteDecision {
        let router = self.audio_mix.router();
        let decision = route_remote_audio_publication(&router, publication);
        let from_mixer = self.is_hidden_mixer_identity(&publication.participant_identity);
        if decision.decision == SubscriptionDecision::Unsubscribe {
            if from_mixer {
                let expected = self.audio_mix.mix_track_name();
                if !expected.is_empty()
                    && publication.track_name == expected
                    && self.audio_mix.effective_mode() == DownlinkAudioMode::Direct
                {
                    // Allow pending Direct -> Mixed hot-switch to observe mix track subscription.
                    let actions = self
                        .audio_mix
                        .handle_event(AudioMixEvent::MixTrackSubscribed, now_ms);
                    let became_mixed = self.audio_mix.effective_mode() == DownlinkAudioMode::Mixed
                        || !actions
                            .iter()
                            .any(|a| matches!(a, AudioMixAction::UnsubscribeMix));
                    if became_mixed {
                        self.mix_track_subscribed = true;
                        self.mix_track_sid = Some(sid.to_string());
                    }
                    self.apply_mock_audio_mix_actions(actions);
                }
            }
            return decision;
        }

        if from_mixer {
            self.mix_track_subscribed = true;
            self.mix_track_sid = Some(sid.to_string());
            let actions = self
                .audio_mix
                .handle_event(AudioMixEvent::MixTrackSubscribed, now_ms);
            self.apply_mock_audio_mix_actions(actions);
        } else if publication.source == RemoteAudioTrackSource::Microphone {
            self.subscribed_direct_tracks
                .insert(publication.participant_identity.clone());
            let actions = self.audio_mix.handle_event(
                AudioMixEvent::DirectTrackSubscribed {
                    identity: publication.participant_identity.clone(),
                },
                now_ms,
            );
            self.apply_mock_audio_mix_actions(actions);
        }
        decision
    }

    /// Simulates a local `TrackUnsubscribed` event for the mix track (preserves
    /// published `sid` unless overridden, ignores stale SIDs).
    pub fn simulate_mix_track_unsubscribed(&mut self, sid: Option<String>, now_ms: u64) {
        let is_stale = sid
            .as_deref()
            .filter(|s| !s.is_empty())
            .zip(self.mix_track_sid.as_deref().filter(|s| !s.is_empty()))
            .is_some_and(|(incoming, current)| incoming != current);
        if !is_stale {
            self.mix_track_subscribed = false;
        }
        let actions = self
            .audio_mix
            .handle_event(AudioMixEvent::MixTrackUnsubscribed { sid }, now_ms);
        self.apply_mock_audio_mix_actions(actions);
    }

    /// Simulates a remote `TrackUnpublished` event for the mix track (clears
    /// published `sid` when matching, ignores stale SIDs).
    pub fn simulate_mix_track_unpublished(&mut self, sid: Option<String>, now_ms: u64) {
        let is_stale = sid
            .as_deref()
            .filter(|s| !s.is_empty())
            .zip(self.mix_track_sid.as_deref().filter(|s| !s.is_empty()))
            .is_some_and(|(incoming, current)| incoming != current);
        if !is_stale {
            self.mix_track_subscribed = false;
            self.mix_track_sid = None;
        }
        let actions = self
            .audio_mix
            .handle_event(AudioMixEvent::MixTrackUnpublished { sid }, now_ms);
        self.apply_mock_audio_mix_actions(actions);
    }

    /// Simulates SFU `ActiveSpeakersChanged` updates so remote speaking
    /// indicators remain active in `Mixed` mode with zero raw mic tracks
    /// subscribed while strictly ignoring local identity and `mumbo-mixer`.
    pub fn simulate_active_speakers_changed(&mut self, speakers: &[(&str, f32)]) {
        let mut active = BTreeSet::new();
        for &(id, level) in speakers {
            if self.is_hidden_mixer_identity(id) {
                continue;
            }
            if mumbo_voice::sanitize_audio_level(level) > 0.0 {
                active.insert(id);
            }
        }
        let connected = matches!(
            self.connection_state,
            VoiceConnectionState::Connected { .. }
        );
        for p in &mut self.participants {
            if p.is_local {
                continue;
            }
            p.is_speaking = connected
                && !self.is_deafened
                && !p.is_muted
                && active.contains(p.identity.as_str());
        }
    }

    /// Simulates decoded PCM energy on `mumbo-mix:<self>`. Never attributes
    /// speaking state to any participant.
    pub fn simulate_mix_track_audio_level(&mut self, raw_level: f32) {
        self.mix_track_last_level = mumbo_voice::sanitize_audio_level(raw_level);
    }

    /// Returns the last observed mix-track PCM level (test helper).
    pub fn mix_track_last_level(&self) -> f32 {
        self.mix_track_last_level
    }

    fn effective_local_speaking(&self) -> bool {
        let connected = matches!(
            self.connection_state,
            VoiceConnectionState::Connected { .. }
        );
        resolve_local_speaking(LocalSpeakingInputs {
            connected,
            is_muted: self.is_muted,
            is_deafened: self.is_deafened,
            transmitting: self.is_transmitting,
            loopback_active: self.loopback.is_uplink_paused(),
            transmit_mode: self.transmit_mode.to_voice_mode(),
            ptt_active: if self.transmit_mode.is_push_to_talk() {
                self.ptt_active
            } else {
                false
            },
            processor_active: self.processor_active.unwrap_or(true),
            gate_open: self.gate_open.unwrap_or(self.is_transmitting),
        })
    }

    fn update_local_participant(&mut self) {
        let speaking = self.effective_local_speaking();
        for participant in &mut self.participants {
            if participant.is_local {
                participant.is_muted = self.is_muted;
                participant.is_deafened = self.is_deafened;
                participant.is_speaking = speaking;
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
        let start = std::time::Instant::now();
        validate_join_token(token)?;

        self.mic_preview.force_stop();
        self.loopback.stop();
        let room_changed = self.active_room_name.as_deref() != Some(token.room_name.as_str());
        let origin_changed = self
            .active_url
            .as_deref()
            .is_some_and(|cur| !is_same_server_origin(cur, &token.url));
        if room_changed || origin_changed {
            self.video_stage.reset_session();
            let _ = self.disconnect_stream_room();
        }
        self.allow_screen_share = token.allow_screen_share;
        self.audio_mix = AudioMixCoordinator::new(token.identity.clone());
        self.audio_mix_actions.clear();
        self.subscribed_direct_tracks.clear();
        self.mix_track_subscribed = false;
        self.mix_track_sid = None;
        self.local_speaker_gains.clear();
        self.mix_track_last_level = 0.0;
        self.e2ee_active = token.e2ee_enabled
            || (!token.e2ee_mode.trim().is_empty() && token.e2ee_mode.trim() != "none");
        if self.e2ee_active {
            let now_ms = self.audio_mix_now_ms();
            let actions = self.audio_mix.enforce_e2ee_lock(now_ms);
            self.apply_mock_audio_mix_actions(actions);
        }
        self.connection_state = VoiceConnectionState::Connected {
            room_name: token.room_name.clone(),
        };
        self.active_channel_id = Some(token.channel_id.clone());
        self.active_room_name = Some(token.room_name.clone());
        self.active_url = Some(token.url.clone());

        let display_name = if token.display_name.trim().is_empty() {
            token.identity.clone()
        } else {
            token.display_name.clone()
        };

        let speaking = self.effective_local_speaking();
        self.participants.clear();
        self.participants.push(ParticipantState {
            identity: token.identity.clone(),
            display_name,
            is_speaking: speaking,
            is_muted: self.is_muted,
            is_deafened: self.is_deafened,
            is_local: true,
        });
        self.last_media_connect_ms = Some(start.elapsed().as_millis() as u64);
        Ok(())
    }

    fn disconnect(&mut self) -> Result<(), VoiceError> {
        self.disconnect_count = self.disconnect_count.saturating_add(1);
        let _ = self.disconnect_stream_room();
        self.pending_node_routing = None;
        self.loopback.stop();
        self.video_stage.reset_session();
        self.allow_screen_share = false;
        self.switch_coordinator.invalidate_for_disconnect();
        self.connection_state = VoiceConnectionState::Disconnected;
        self.active_channel_id = None;
        self.active_room_name = None;
        self.active_url = None;
        self.is_transmitting = false;
        self.mock_audio_level = 0.0;
        self.mock_input_monitor_level = 0.0;
        self.participants.clear();
        self.audio_mix = AudioMixCoordinator::default();
        self.audio_mix_actions.clear();
        self.subscribed_direct_tracks.clear();
        self.mix_track_subscribed = false;
        self.mix_track_sid = None;
        self.local_speaker_gains.clear();
        self.e2ee_active = false;
        self.mix_track_last_level = 0.0;
        Ok(())
    }

    fn begin_channel_switch(
        &mut self,
        target_channel_id: &str,
        target_room_name: &str,
        target_server_url: &str,
    ) -> u64 {
        let same_server = matches!(
            self.connection_state,
            VoiceConnectionState::Connected { .. }
        ) && self
            .active_url
            .as_deref()
            .is_some_and(|cur| is_same_server_origin(cur, target_server_url));
        self.switch_coordinator
            .begin(target_channel_id, target_room_name, same_server)
    }

    fn switch_channel_warm(
        &mut self,
        generation: u64,
        token: &JoinTokenResponse,
    ) -> Result<bool, VoiceError> {
        if !self.switch_coordinator.is_current(generation) {
            return Ok(false);
        }
        if let Err(err) = validate_join_token(token) {
            self.switch_coordinator
                .fail(generation, &sanitize_switch_error(&err.to_string()));
            return Err(err);
        }

        let same_server = matches!(
            self.connection_state,
            VoiceConnectionState::Connected { .. }
        ) && self
            .active_url
            .as_deref()
            .is_some_and(|cur| is_same_server_origin(cur, &token.url));

        if !self.switch_coordinator.advance(
            generation,
            ChannelSwitchPhase::ConnectingMedia,
            crate::state::SWITCH_PROGRESS_CONNECTING,
            same_server,
        ) {
            return Ok(false);
        }

        if !same_server
            && matches!(
                self.connection_state,
                VoiceConnectionState::Connected { .. }
            )
        {
            let _ = self.disconnect_stream_room();
            self.disconnect_count = self.disconnect_count.saturating_add(1);
        }

        self.connect(token)?;

        self.switch_coordinator.advance(
            generation,
            ChannelSwitchPhase::Finalizing,
            crate::state::SWITCH_PROGRESS_FINALIZING,
            same_server,
        );
        self.switch_coordinator.complete(generation, same_server);
        if same_server {
            self.warm_switch_count = self.warm_switch_count.saturating_add(1);
        }
        Ok(true)
    }

    fn cancel_channel_switch(&mut self, generation: u64) -> bool {
        self.switch_coordinator.cancel(generation)
    }

    fn fail_channel_switch(&mut self, generation: u64, reason: &str) -> bool {
        self.switch_coordinator
            .fail(generation, &sanitize_switch_error(reason))
    }

    fn channel_switch_status(&self) -> ChannelSwitchStatus {
        self.switch_coordinator.snapshot()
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
        self.is_transmitting = transmitting
            && !self.is_muted
            && !self.is_deafened
            && !self.loopback.is_uplink_paused();
        self.update_local_participant();
        Ok(())
    }

    fn loopback_state(&self) -> LoopbackState {
        self.loopback.snapshot(self.is_deafened)
    }

    fn set_loopback_local(&mut self, enabled: bool) -> Result<(), VoiceError> {
        self.loopback.set_local(enabled);
        if enabled {
            self.is_transmitting = false;
            self.update_local_participant();
        }
        Ok(())
    }

    fn start_server_loopback(&mut self, params: ServerLoopbackParams) -> Result<(), VoiceError> {
        self.loopback
            .start_server(params)
            .map_err(|err| VoiceError::Transport(err.to_string()))?;
        self.is_transmitting = false;
        self.update_local_participant();
        Ok(())
    }

    fn stop_loopback(&mut self) -> Result<(), VoiceError> {
        self.loopback.stop();
        Ok(())
    }

    fn set_loopback_gain(&mut self, gain: f32) -> f32 {
        self.loopback.set_gain(gain)
    }

    fn set_input_device(&mut self, device_id: Option<&str>) -> Result<(), VoiceError> {
        self.mic_preview.set_input_device(device_id);
        Ok(())
    }

    fn start_local_mic_preview(&mut self) -> Result<bool, VoiceError> {
        Ok(self.mic_preview.acquire())
    }

    fn stop_local_mic_preview(&mut self) -> Result<bool, VoiceError> {
        Ok(self.mic_preview.release())
    }

    fn force_stop_local_mic_preview(&mut self) -> bool {
        self.mic_preview.force_stop()
    }

    fn is_local_mic_preview_active(&self) -> bool {
        self.mic_preview.is_active()
    }

    fn local_mic_preview_level(&self) -> f32 {
        self.mic_preview.level()
    }

    fn local_audio_level(&self) -> f32 {
        let connected = matches!(
            self.connection_state,
            VoiceConnectionState::Connected { .. }
        );
        if !connected
            || self.is_muted
            || self.is_deafened
            || !self.is_transmitting
            || self.loopback.is_uplink_paused()
        {
            return 0.0;
        }
        mumbo_voice::sanitize_audio_level(self.mock_audio_level)
    }

    fn local_input_monitor_level(&self) -> f32 {
        let connected = matches!(
            self.connection_state,
            VoiceConnectionState::Connected { .. }
        );
        if !connected {
            return 0.0;
        }
        mumbo_voice::sanitize_audio_level(self.mock_input_monitor_level)
    }

    fn local_input_monitor_dbfs(&self) -> f32 {
        mumbo_voice::local_meter_dbfs(self.local_input_monitor_level())
    }

    fn set_audio_quality(
        &mut self,
        target_bitrate_bps: Option<u64>,
        hi_res_audio: bool,
        auto_gain_control: bool,
    ) -> Result<(), VoiceError> {
        self.audio_quality_call_count = self.audio_quality_call_count.saturating_add(1);
        self.target_bitrate_bps = target_bitrate_bps.map(mumbo_voice::clamp_bitrate_bps);
        self.hi_res_audio = hi_res_audio;
        self.auto_gain_control = auto_gain_control;
        Ok(())
    }

    fn audio_role(&self) -> AudioRole {
        self.audio_role
    }

    fn set_audio_role(&mut self, role: AudioRole) -> Result<(), VoiceError> {
        self.audio_role_call_count = self.audio_role_call_count.saturating_add(1);
        self.audio_role = role;
        if let Some(ref mut status) = self.mock_audio_role_status {
            status.audio_role = role;
        }
        Ok(())
    }

    fn audio_role_status(&self) -> AudioRoleStatus {
        if let Some(status) = &self.mock_audio_role_status {
            return status.clone();
        }
        let connected = matches!(
            self.connection_state,
            VoiceConnectionState::Connected { .. }
        );
        let effective_echo_cancellation = !self.hi_res_audio;
        let active_aec_mode = if connected {
            resolve_active_aec_mode(
                effective_echo_cancellation,
                self.mock_hardware_aec_available,
            )
        } else {
            ActiveAecMode::None
        };
        AudioRoleStatus {
            audio_role: self.audio_role,
            applied_mechanism: if self.audio_role == AudioRole::SystemCallMode {
                "system_call_mode".to_string()
            } else {
                "mock".to_string()
            },
            linux_pre_adm_env_applied: false,
            windows_endpoint_pinned: false,
            active_aec_mode,
            effective_echo_cancellation,
        }
    }

    fn prepare_audio_for_join(
        &mut self,
        target_bitrate_bps: Option<u64>,
        hi_res_audio: bool,
        auto_gain_control: bool,
    ) -> Result<u64, VoiceError> {
        let start = std::time::Instant::now();
        self.prep_call_count = self.prep_call_count.saturating_add(1);
        self.set_audio_quality(target_bitrate_bps, hi_res_audio, auto_gain_control)?;
        let elapsed_ms = start.elapsed().as_millis() as u64;
        self.last_prep_ms = Some(elapsed_ms);
        Ok(elapsed_ms)
    }

    fn last_prep_ms(&self) -> Option<u64> {
        self.last_prep_ms
    }

    fn last_media_connect_ms(&self) -> Option<u64> {
        self.last_media_connect_ms
    }

    fn live_tracks_snapshot(&self) -> LiveTracksSnapshot {
        from_mumbo_voice_live_tracks_snapshot(self.video_stage.snapshot(self.is_deafened))
    }

    fn set_video_track_subscribed(
        &mut self,
        track_sid: &str,
        subscribed: bool,
    ) -> Result<(), VoiceError> {
        let _ = self
            .video_stage
            .request_video_track_subscription(track_sid, subscribed)
            .map_err(map_video_stage_error)?;
        Ok(())
    }

    fn poll_video_frame_rgba(
        &mut self,
        track_sid: &str,
        dst: &mut Vec<u8>,
    ) -> Result<Option<VideoFrameMeta>, VoiceError> {
        poll_rgba_with_resize(dst, |buf| {
            self.video_stage.poll_video_frame_rgba(track_sid, buf)
        })
    }

    fn set_screen_audio_volume(
        &mut self,
        track_sid: Option<&str>,
        volume: f32,
    ) -> Result<(), VoiceError> {
        let _ = self
            .video_stage
            .set_screen_audio_volume(track_sid, volume)
            .map_err(map_video_stage_error)?;
        Ok(())
    }

    fn set_screen_share_enabled(
        &mut self,
        enabled: bool,
        preset_json: Option<&str>,
    ) -> Result<(), VoiceError> {
        let cfg = mumbo_voice::ScreenSharePublishConfig::parse_json(preset_json)
            .map_err(map_video_stage_error)?;
        if enabled {
            if !matches!(
                self.connection_state,
                VoiceConnectionState::Connected { .. }
            ) {
                return Err(VoiceError::NotConnected);
            }
            if !self.allow_screen_share {
                return Err(VoiceError::Transport(
                    "screen share is not permitted in this channel".to_string(),
                ));
            }
            self.video_stage.set_local_screen_share_state(
                true,
                cfg.preset,
                Some("TR_mock_ss".to_string()),
                None,
            );
        } else {
            self.video_stage
                .set_local_screen_share_state(false, cfg.preset, None, None);
        }
        Ok(())
    }

    fn set_local_speaking_context(
        &mut self,
        transmit_mode: TransmitMode,
        ptt_active: bool,
        processor_active: bool,
        gate_open: bool,
    ) {
        self.transmit_mode = transmit_mode;
        self.ptt_active = ptt_active;
        self.processor_active = Some(processor_active);
        self.gate_open = Some(gate_open);
        self.update_local_participant();
    }

    fn set_join_node_routing(&mut self, routing: &crate::api::JoinTokenNodeRouting) {
        self.pending_node_routing = Some(routing.clone().normalized());
    }

    fn connect_stream_room(&mut self, mut params: StreamRoomJoinParams) -> Result<(), VoiceError> {
        let mut token = std::mem::take(&mut params.token);
        let token_empty = token.trim().is_empty();
        // Scrub the token before returning on every exit path.
        mumbo_voice::zeroize_string(&mut token);
        mumbo_voice::zeroize_string(&mut params.token);

        if params.url.trim().is_empty() || token_empty || params.room_name.trim().is_empty() {
            let reason = "stream room url, token, and room_name must be non-empty".to_string();
            self.stream_room_status = StreamRoomStatusSnapshot {
                state: mumbo_voice::VoiceConnectionState::Failed {
                    reason: reason.clone(),
                },
                stream_split: true,
                stream_node_id: params.stream_node_id,
                stream_node_region: params.stream_node_region,
                room_name: (!params.room_name.trim().is_empty()).then_some(params.room_name),
                last_error: Some(reason.clone()),
            };
            return Err(VoiceError::InvalidToken(reason));
        }

        if let Some(raw_err) = self.mock_stream_room_fail_next.take() {
            let sanitized = sanitize_switch_error(&raw_err);
            self.stream_room_status = StreamRoomStatusSnapshot {
                state: mumbo_voice::VoiceConnectionState::Failed {
                    reason: sanitized.clone(),
                },
                stream_split: true,
                stream_node_id: params.stream_node_id,
                stream_node_region: params.stream_node_region,
                room_name: Some(params.room_name),
                last_error: Some(sanitized.clone()),
            };
            return Err(VoiceError::Transport(sanitized));
        }

        if self.active_stream_url.is_some()
            || !matches!(
                self.stream_room_status.state,
                mumbo_voice::VoiceConnectionState::Disconnected
            )
        {
            self.stream_room_disconnect_count = self.stream_room_disconnect_count.saturating_add(1);
        }

        // Secondary stream room never starts microphone capture.
        self.active_stream_url = Some(params.url);
        self.mock_stream_room_role = params.role;
        self.stream_room_connect_count = self.stream_room_connect_count.saturating_add(1);
        self.stream_room_status = StreamRoomStatusSnapshot {
            state: mumbo_voice::VoiceConnectionState::Connected,
            stream_split: true,
            stream_node_id: params.stream_node_id,
            stream_node_region: params.stream_node_region,
            room_name: Some(params.room_name),
            last_error: None,
        };
        Ok(())
    }

    fn disconnect_stream_room(&mut self) -> Result<(), VoiceError> {
        let was_active = self.active_stream_url.is_some()
            || !matches!(
                self.stream_room_status.state,
                mumbo_voice::VoiceConnectionState::Disconnected
            );
        if was_active {
            self.stream_room_disconnect_count = self.stream_room_disconnect_count.saturating_add(1);
        }
        self.active_stream_url = None;
        self.mock_stream_room_role = None;
        self.stream_room_status = StreamRoomStatusSnapshot::default();
        Ok(())
    }

    fn stream_room_status(&self) -> StreamRoomStatusSnapshot {
        self.stream_room_status.clone()
    }

    fn configure_audio_mix(&mut self, mut config: AudioMixSessionConfig) -> Result<(), VoiceError> {
        config
            .validate()
            .map_err(|err| VoiceError::InvalidToken(err.to_string()))?;
        if config
            .own_identity
            .as_deref()
            .is_none_or(|id| id.is_empty())
        {
            if let Some(local) = self.participants.iter().find(|p| p.is_local) {
                config.own_identity = Some(local.identity.clone());
            }
        }
        let is_active = matches!(
            self.connection_state,
            VoiceConnectionState::Connecting { .. } | VoiceConnectionState::Connected { .. }
        );
        if is_active && self.e2ee_active {
            config.e2ee_active = true;
        }
        let now_ms = self.audio_mix_now_ms();
        let actions = self
            .audio_mix
            .handle_event(AudioMixEvent::Configure { config }, now_ms);
        self.apply_mock_audio_mix_actions(actions);
        Ok(())
    }

    fn reset_audio_mix(&mut self) {
        self.audio_mix = AudioMixCoordinator::default();
        self.audio_mix_actions.clear();
        self.subscribed_direct_tracks.clear();
        self.mix_track_subscribed = false;
        self.mix_track_sid = None;
        self.local_speaker_gains.clear();
        self.e2ee_active = false;
        self.mix_track_last_level = 0.0;
    }

    fn push_audio_mix_event(&mut self, event: AudioMixEvent) -> Result<(), VoiceError> {
        let now_ms = self.audio_mix_now_ms();
        self.push_audio_mix_event_at(event, now_ms)
    }

    fn push_audio_mix_event_at(
        &mut self,
        event: AudioMixEvent,
        now_ms: u64,
    ) -> Result<(), VoiceError> {
        if let AudioMixEvent::Configure { ref config } = event {
            config
                .validate()
                .map_err(|err| VoiceError::InvalidToken(err.to_string()))?;
        }
        match &event {
            AudioMixEvent::MixTrackPublished { sid } => {
                self.mix_track_sid = Some(sid.clone());
            }
            AudioMixEvent::MixTrackSubscribed => {
                self.mix_track_subscribed = true;
            }
            AudioMixEvent::MixTrackUnsubscribed { sid } => {
                let stale = sid
                    .as_deref()
                    .filter(|s| !s.is_empty())
                    .zip(self.mix_track_sid.as_deref().filter(|s| !s.is_empty()))
                    .is_some_and(|(incoming, current)| incoming != current);
                if !stale {
                    self.mix_track_subscribed = false;
                }
            }
            AudioMixEvent::MixTrackUnpublished { sid } => {
                let stale = sid
                    .as_deref()
                    .filter(|s| !s.is_empty())
                    .zip(self.mix_track_sid.as_deref().filter(|s| !s.is_empty()))
                    .is_some_and(|(incoming, current)| incoming != current);
                if !stale {
                    self.mix_track_subscribed = false;
                    self.mix_track_sid = None;
                }
            }
            AudioMixEvent::DirectTrackSubscribed { identity } => {
                self.subscribed_direct_tracks.insert(identity.clone());
            }
            AudioMixEvent::DirectTrackUnsubscribed { identity } => {
                self.subscribed_direct_tracks.remove(identity);
            }
            AudioMixEvent::RemoteParticipantJoined { identity } => {
                if !self.is_hidden_mixer_identity(identity)
                    && !self.participants.iter().any(|p| p.identity == *identity)
                {
                    self.participants.push(ParticipantState {
                        identity: identity.clone(),
                        display_name: identity.clone(),
                        is_speaking: false,
                        is_muted: false,
                        is_deafened: false,
                        is_local: false,
                    });
                }
            }
            AudioMixEvent::RemoteParticipantLeft { identity } => {
                self.participants
                    .retain(|p| p.is_local || p.identity != *identity);
                self.subscribed_direct_tracks.remove(identity);
                self.local_speaker_gains.remove(identity);
            }
            _ => {}
        }
        let actions = self.audio_mix.handle_event(event, now_ms);
        self.apply_mock_audio_mix_actions(actions);
        Ok(())
    }

    fn drain_audio_mix_actions(&mut self) -> Vec<AudioMixAction> {
        std::mem::take(&mut self.audio_mix_actions)
    }

    fn audio_mix_status(&self) -> AudioMixStatus {
        self.audio_mix.status()
    }

    fn audio_mix_router(&self) -> AudioMixSubscriptionRouter {
        self.audio_mix.router()
    }

    fn is_mix_track_subscribed(&self) -> bool {
        self.mix_track_subscribed
    }

    fn subscribed_direct_track_count(&self) -> usize {
        if self.audio_mix.is_configured() {
            self.subscribed_direct_tracks.len()
        } else {
            self.participants
                .iter()
                .filter(|p| !p.is_local && !self.is_hidden_mixer_identity(&p.identity))
                .count()
        }
    }

    fn set_remote_speaker_local_gain(
        &mut self,
        identity: &str,
        gain: f32,
    ) -> Result<(), VoiceError> {
        if self.is_hidden_mixer_identity(identity) {
            return Ok(());
        }
        self.local_speaker_gains
            .insert(identity.to_string(), clamp_speaker_volume(gain));
        Ok(())
    }

    fn remote_speaker_local_gain(&self, identity: &str) -> Option<f32> {
        self.local_speaker_gains.get(identity).copied()
    }

    fn audio_mix_ack_timeout_count(&self) -> u64 {
        self.audio_mix.ack_timeout_count()
    }
}

/// Name of the active compile-time voice backend.
///
/// Returns `"mumbo-voice-livekit"` when the optional `livekit-voice` feature
/// is enabled, and `"mock"` otherwise.
pub const fn voice_backend_name() -> &'static str {
    #[cfg(feature = "livekit-voice")]
    {
        "mumbo-voice-livekit"
    }
    #[cfg(not(feature = "livekit-voice"))]
    {
        "mock"
    }
}

/// Creates the default [`VoiceTransport`] for the active compile-time feature
/// configuration.
///
/// Uses [`MockVoiceTransport`] by default to keep offline builds and CI tests
/// fast, and returns [`DesktopVoiceAdapter`] (backed by `mumbo-voice`'s
/// `livekit_adapter` boundary) when `livekit-voice` is enabled.
pub fn default_voice_transport() -> Box<dyn VoiceTransport> {
    #[cfg(feature = "livekit-voice")]
    {
        Box::new(DesktopVoiceAdapter::new())
    }
    #[cfg(not(feature = "livekit-voice"))]
    {
        Box::new(MockVoiceTransport::new())
    }
}

/// Adapter bridging [`mumbo_voice::livekit_adapter::LiveKitVoiceAdapter`] into
/// the Linux [`VoiceTransport`] trait when the optional `livekit-voice` feature
/// is enabled.
///
/// Cold-start invariant: [`DesktopVoiceAdapter::new`] does not create a Tokio
/// runtime, connect to LiveKit, or open any microphone/speaker device.
/// Playout is acquired lazily on remote audio track subscription, microphone
/// capture starts only when transmitting is enabled inside a connected room,
/// and [`VoiceTransport::disconnect`] releases all remote `NativeAudioStream`
/// tasks and stops local audio resources.
#[cfg(feature = "livekit-voice")]
pub struct DesktopVoiceAdapter {
    inner: mumbo_voice::livekit_adapter::LiveKitVoiceAdapter,
    adapter_config: mumbo_voice::livekit_adapter::LiveKitAdapterConfig,
    connection_state: VoiceConnectionState,
    active_channel_id: Option<String>,
    active_room_name: Option<String>,
    is_muted: bool,
    is_deafened: bool,
    is_transmitting: bool,
    target_bitrate_bps: Option<u64>,
    hi_res_audio: bool,
    auto_gain_control: bool,
    audio_role: AudioRole,
    last_prep_ms: Option<u64>,
    last_media_connect_ms: Option<u64>,
    pending_node_routing: Option<crate::api::JoinTokenNodeRouting>,
    participants: Vec<ParticipantState>,
    local_speaker_gains: BTreeMap<String, f32>,
    configured_mixer_identity: String,
}

#[cfg(feature = "livekit-voice")]
impl fmt::Debug for DesktopVoiceAdapter {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("DesktopVoiceAdapter")
            .field("backend", &voice_backend_name())
            .field("adapter_config", &self.adapter_config)
            .field("connection_state", &self.connection_state)
            .field("active_channel_id", &self.active_channel_id)
            .field("active_room_name", &self.active_room_name)
            .field("is_muted", &self.is_muted)
            .field("is_deafened", &self.is_deafened)
            .field("is_transmitting", &self.is_transmitting)
            .field("audio_role", &self.audio_role)
            .field("participant_count", &self.participants.len())
            .finish()
    }
}

#[cfg(feature = "livekit-voice")]
impl Default for DesktopVoiceAdapter {
    fn default() -> Self {
        Self::new()
    }
}

#[cfg(feature = "livekit-voice")]
impl DesktopVoiceAdapter {
    /// Creates a disconnected adapter using default `LiveKitAdapterConfig`.
    ///
    /// Does not initialize audio capture/playback devices or network state.
    pub fn new() -> Self {
        let adapter_config = mumbo_voice::livekit_adapter::LiveKitAdapterConfig::default();
        Self {
            inner: mumbo_voice::livekit_adapter::LiveKitVoiceAdapter::new(adapter_config.clone()),
            adapter_config,
            connection_state: VoiceConnectionState::Disconnected,
            active_channel_id: None,
            active_room_name: None,
            is_muted: false,
            is_deafened: false,
            is_transmitting: false,
            target_bitrate_bps: Some(mumbo_voice::DEFAULT_VOICE_BITRATE_BPS),
            hi_res_audio: false,
            auto_gain_control: true,
            audio_role: AudioRole::NonDuckingMedia,
            last_prep_ms: None,
            last_media_connect_ms: None,
            pending_node_routing: None,
            participants: Vec::new(),
            local_speaker_gains: BTreeMap::new(),
            configured_mixer_identity: DEFAULT_MIXER_IDENTITY.to_string(),
        }
    }

    /// Creates a disconnected adapter configured with a shared
    /// [`mumbo_voice::ReconnectPolicy`].
    pub fn with_reconnect_policy(policy: mumbo_voice::ReconnectPolicy) -> Self {
        let adapter_config = mumbo_voice::livekit_adapter::LiveKitAdapterConfig::default();
        Self {
            inner: mumbo_voice::livekit_adapter::LiveKitVoiceAdapter::with_reconnect_policy(
                adapter_config.clone(),
                policy,
            ),
            adapter_config,
            connection_state: VoiceConnectionState::Disconnected,
            active_channel_id: None,
            active_room_name: None,
            is_muted: false,
            is_deafened: false,
            is_transmitting: false,
            target_bitrate_bps: Some(mumbo_voice::DEFAULT_VOICE_BITRATE_BPS),
            hi_res_audio: false,
            auto_gain_control: true,
            audio_role: AudioRole::NonDuckingMedia,
            last_prep_ms: None,
            last_media_connect_ms: None,
            pending_node_routing: None,
            participants: Vec::new(),
            local_speaker_gains: BTreeMap::new(),
            configured_mixer_identity: DEFAULT_MIXER_IDENTITY.to_string(),
        }
    }

    /// Returns the active LiveKit adapter configuration.
    pub fn adapter_config(&self) -> &mumbo_voice::livekit_adapter::LiveKitAdapterConfig {
        &self.adapter_config
    }

    fn sync_from_inner(&mut self) {
        use mumbo_voice::VoiceTransport as _;

        let join = self.inner.active_join();
        let local_identity = join.as_ref().map(|j| j.identity.as_str());
        self.active_channel_id = join.as_ref().map(|j| j.channel_id.clone());
        self.active_room_name = join.as_ref().map(|j| j.room_name.clone());

        let room_name = self.active_room_name.clone().unwrap_or_default();
        self.connection_state = match self.inner.state() {
            mumbo_voice::VoiceConnectionState::Disconnected => VoiceConnectionState::Disconnected,
            mumbo_voice::VoiceConnectionState::Connecting
            | mumbo_voice::VoiceConnectionState::Reconnecting { .. } => {
                VoiceConnectionState::Connecting { room_name }
            }
            mumbo_voice::VoiceConnectionState::Connected => {
                VoiceConnectionState::Connected { room_name }
            }
            mumbo_voice::VoiceConnectionState::Failed { reason } => VoiceConnectionState::Failed {
                message: sanitize_switch_error(&reason),
            },
        };

        self.is_transmitting = self.inner.is_transmitting();
        let loopback_active = self.inner.loopback_state().uplink_paused;

        let mixer_id = self.configured_mixer_identity.as_str();
        self.participants = self
            .inner
            .participants()
            .into_iter()
            .filter(|p| !is_hidden_mixer_participant(&p.identity, mixer_id))
            .map(|p| {
                let is_local = local_identity == Some(p.identity.as_str());
                ParticipantState {
                    identity: p.identity,
                    display_name: p.display_name,
                    is_speaking: if is_local {
                        p.is_speaking
                            && self.is_transmitting
                            && !self.is_muted
                            && !self.is_deafened
                            && !loopback_active
                    } else {
                        p.is_speaking
                    },
                    is_muted: p.is_muted,
                    is_deafened: p.is_deafened,
                    is_local,
                }
            })
            .collect();
    }
}

#[cfg(feature = "livekit-voice")]
fn map_livekit_voice_error(err: mumbo_voice::VoiceError) -> VoiceError {
    match err {
        mumbo_voice::VoiceError::InvalidEndpoint(msg) => {
            VoiceError::InvalidToken(sanitize_switch_error(&msg))
        }
        mumbo_voice::VoiceError::NotConnected => VoiceError::NotConnected,
        other => VoiceError::Transport(sanitize_switch_error(&other.to_string())),
    }
}

/// Resolve each token independently so a warm switch can't carry an old room's policy.
#[cfg(any(feature = "livekit-voice", test))]
fn join_audio_policy(
    token: &JoinTokenResponse,
) -> (
    mumbo_voice::AudioProfile,
    Option<mumbo_voice::AudioProfilePreset>,
) {
    use mumbo_voice::{AudioProfile, AudioProfilePreset};

    let room = token
        .audio_profile
        .as_deref()
        .and_then(|p| AudioProfile::parse(p).ok());
    let Some(p) = token.audio_preset.as_ref() else {
        return (room.unwrap_or_default(), None);
    };
    let Ok(profile) = AudioProfile::parse(&p.profile) else {
        return (room.unwrap_or_default(), None);
    };
    if room == Some(AudioProfile::LowBandwidth) && profile != AudioProfile::LowBandwidth {
        return (AudioProfile::LowBandwidth, None);
    }
    let preset = Some(AudioProfilePreset {
        max_bitrate_bps: p.max_bitrate_bps,
        stereo: p.stereo,
        dtx: p.dtx,
        red: p.red,
        in_band_fec: p.in_band_fec,
        sample_rate_hz: p.sample_rate_hz,
        ..profile.preset()
    });
    (profile, preset)
}

#[cfg(feature = "livekit-voice")]
impl DesktopVoiceAdapter {
    fn build_join_params_and_options(
        &self,
        token: &JoinTokenResponse,
    ) -> (mumbo_voice::VoiceJoinParams, mumbo_voice::VoiceMediaOptions) {
        let display_name = if token.display_name.trim().is_empty() {
            token.identity.clone()
        } else {
            token.display_name.clone()
        };
        let routing = self.pending_node_routing.as_ref();
        let params = mumbo_voice::VoiceJoinParams {
            url: token.url.clone(),
            token: token.token.clone(),
            channel_id: token.channel_id.clone(),
            room_name: token.room_name.clone(),
            identity: token.identity.clone(),
            display_name,
            voice_node_id: routing.and_then(|r| r.voice_node_id.clone()),
            voice_node_region: routing.and_then(|r| r.voice_node_region.clone()),
            stream_node_id: routing.and_then(|r| r.stream_node_id.clone()),
            stream_node_region: routing.and_then(|r| r.stream_node_region.clone()),
            stream_split: routing.is_some_and(|r| r.stream_split),
            live_room_name: routing.and_then(|r| r.live_room_name.clone()),
        };
        let (audio_profile, audio_preset) = join_audio_policy(token);
        let options = mumbo_voice::VoiceMediaOptions {
            audio_profile,
            audio_preset,
            muted: self.is_muted,
            deafened: self.is_deafened,
            auto_gain_control: self.auto_gain_control,
            e2ee_enabled: token.e2ee_enabled,
            e2ee_mode: token.e2ee_mode.clone(),
            allow_screen_share: token.allow_screen_share,
            allow_video: token.allow_video,
            target_bitrate_bps: self.target_bitrate_bps,
            hi_res_audio: self.hi_res_audio,
            audio_role: self.audio_role,
            ..mumbo_voice::VoiceMediaOptions::default()
        };
        (params, options)
    }
}

#[cfg(feature = "livekit-voice")]
impl VoiceTransport for DesktopVoiceAdapter {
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
        use mumbo_voice::VoiceTransport as _;

        validate_join_token(token)?;

        let is_same_server = matches!(
            self.inner.state(),
            mumbo_voice::VoiceConnectionState::Connected
        ) && self
            .inner
            .active_join()
            .is_some_and(|j| is_same_server_origin(&j.url, &token.url));
        if is_same_server {
            let gen = self
                .inner
                .begin_warm_switch(&token.channel_id, &token.room_name, &token.url);
            let _ = self.switch_channel_warm(gen, token)?;
            return Ok(());
        }

        // Cross-server or non-connected transition: full cold teardown of both
        // voice and secondary stream rooms with E2EE key zeroization before connecting.
        if !matches!(
            self.inner.state(),
            mumbo_voice::VoiceConnectionState::Disconnected
        ) {
            let _ = self.inner.disconnect_stream_room();
            match self.inner.disconnect() {
                Ok(()) | Err(mumbo_voice::VoiceError::NotConnected) => {}
                Err(err) => return Err(map_livekit_voice_error(err)),
            }
        }

        let (params, options) = self.build_join_params_and_options(token);
        let connect_start = std::time::Instant::now();
        if let Err(err) = self.inner.connect(params, options) {
            self.inner.reset_audio_mix();
            self.local_speaker_gains.clear();
            self.configured_mixer_identity = DEFAULT_MIXER_IDENTITY.to_string();
            return Err(map_livekit_voice_error(err));
        }
        self.local_speaker_gains.clear();
        self.configured_mixer_identity = DEFAULT_MIXER_IDENTITY.to_string();
        self.last_media_connect_ms = Some(connect_start.elapsed().as_millis() as u64);
        self.sync_from_inner();
        Ok(())
    }

    fn disconnect(&mut self) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;

        // Always invalidate switch transition state (leaf lock only; safe even
        // when disconnected so we never allocate a Tokio runtime needlessly).
        if let Ok(mut coord) = self.inner.switch_coordinator().lock() {
            coord.invalidate_for_disconnect();
        }

        // Short-circuit while idle so we never allocate a Tokio runtime just
        // to receive `NotConnected`.
        let stream_active = !matches!(
            self.inner.stream_room_status().state,
            mumbo_voice::VoiceConnectionState::Disconnected
        );
        if !matches!(
            self.inner.state(),
            mumbo_voice::VoiceConnectionState::Disconnected
        ) || stream_active
        {
            match self.inner.disconnect() {
                Ok(()) | Err(mumbo_voice::VoiceError::NotConnected) => {}
                Err(err) => return Err(map_livekit_voice_error(err)),
            }
            if stream_active {
                let _ = self.inner.disconnect_stream_room();
            }
        }
        self.inner.reset_audio_mix();
        self.local_speaker_gains.clear();
        self.configured_mixer_identity = DEFAULT_MIXER_IDENTITY.to_string();
        self.pending_node_routing = None;
        self.is_transmitting = false;
        self.sync_from_inner();
        Ok(())
    }

    fn begin_channel_switch(
        &mut self,
        target_channel_id: &str,
        target_room_name: &str,
        target_server_url: &str,
    ) -> u64 {
        self.inner
            .begin_warm_switch(target_channel_id, target_room_name, target_server_url)
    }

    fn switch_channel_warm(
        &mut self,
        generation: u64,
        token: &JoinTokenResponse,
    ) -> Result<bool, VoiceError> {
        if let Err(err) = validate_join_token(token) {
            self.inner
                .fail_warm_switch(generation, &sanitize_switch_error(&err.to_string()));
            return Err(err);
        }
        if !self.inner.is_switch_generation_current(generation) {
            return Ok(false);
        }
        let (params, options) = self.build_join_params_and_options(token);
        let switch_start = std::time::Instant::now();
        let result = self
            .inner
            .switch_channel_warm(generation, params, options)
            .map_err(map_livekit_voice_error);
        if !matches!(result, Ok(false)) {
            self.local_speaker_gains.clear();
            self.configured_mixer_identity = DEFAULT_MIXER_IDENTITY.to_string();
        }
        self.last_media_connect_ms = Some(switch_start.elapsed().as_millis() as u64);
        self.sync_from_inner();
        result
    }

    fn cancel_channel_switch(&mut self, generation: u64) -> bool {
        self.inner.cancel_warm_switch(generation)
    }

    fn fail_channel_switch(&mut self, generation: u64, reason: &str) -> bool {
        self.inner
            .fail_warm_switch(generation, &sanitize_switch_error(reason))
    }

    fn channel_switch_status(&self) -> ChannelSwitchStatus {
        self.inner.switch_status()
    }

    fn set_muted(&mut self, muted: bool) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;

        self.is_muted = muted;
        if muted {
            self.is_transmitting = false;
        }
        match self.inner.set_muted(muted) {
            Ok(()) | Err(mumbo_voice::VoiceError::NotConnected) => {}
            Err(err) => return Err(VoiceError::Transport(err.to_string())),
        }
        self.sync_from_inner();
        Ok(())
    }

    fn set_deafened(&mut self, deafened: bool) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;

        self.is_deafened = deafened;
        if deafened {
            self.is_muted = true;
            self.is_transmitting = false;
        }
        match self.inner.set_deafened(deafened) {
            Ok(()) | Err(mumbo_voice::VoiceError::NotConnected) => {}
            Err(err) => return Err(VoiceError::Transport(err.to_string())),
        }
        self.sync_from_inner();
        Ok(())
    }

    fn set_transmitting(&mut self, transmitting: bool) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;

        let effective = transmitting && !self.is_muted && !self.is_deafened;
        if matches!(
            self.inner.state(),
            mumbo_voice::VoiceConnectionState::Disconnected
        ) {
            if !effective {
                self.is_transmitting = false;
                return Ok(());
            }
            return Err(VoiceError::NotConnected);
        }
        match self.inner.set_transmitting(effective) {
            Ok(()) => {
                self.sync_from_inner();
                Ok(())
            }
            Err(mumbo_voice::VoiceError::NotConnected) if !effective => {
                self.is_transmitting = false;
                Ok(())
            }
            Err(mumbo_voice::VoiceError::NotConnected) => Err(VoiceError::NotConnected),
            Err(err) => Err(VoiceError::Transport(err.to_string())),
        }
    }

    fn sync_from_backend(&mut self) {
        self.sync_from_inner();
    }

    fn loopback_state(&self) -> LoopbackState {
        self.inner.loopback_state()
    }

    fn set_loopback_local(&mut self, enabled: bool) -> Result<(), VoiceError> {
        self.inner
            .set_loopback_local(enabled)
            .map_err(|err| VoiceError::Transport(err.to_string()))?;
        if enabled {
            self.is_transmitting = false;
        }
        self.sync_from_inner();
        Ok(())
    }

    fn start_server_loopback(&mut self, params: ServerLoopbackParams) -> Result<(), VoiceError> {
        self.inner
            .start_server_loopback(params)
            .map_err(|err| VoiceError::Transport(err.to_string()))?;
        self.is_transmitting = false;
        self.sync_from_inner();
        Ok(())
    }

    fn stop_loopback(&mut self) -> Result<(), VoiceError> {
        self.inner
            .stop_loopback()
            .map_err(|err| VoiceError::Transport(err.to_string()))?;
        self.sync_from_inner();
        Ok(())
    }

    fn set_loopback_gain(&mut self, gain: f32) -> f32 {
        self.inner.set_loopback_gain(gain)
    }

    fn list_audio_devices(&self) -> mumbo_voice::AudioDeviceList {
        use mumbo_voice::VoiceTransport as _;
        self.inner.list_audio_devices()
    }

    fn set_input_device(&mut self, device_id: Option<&str>) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;
        self.inner
            .set_input_device(device_id)
            .map_err(|err| VoiceError::Transport(err.to_string()))
    }

    fn set_output_device(&mut self, device_id: Option<&str>) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;
        self.inner
            .set_output_device(device_id)
            .map_err(|err| VoiceError::Transport(err.to_string()))
    }

    fn start_local_mic_preview(&mut self) -> Result<bool, VoiceError> {
        use mumbo_voice::VoiceTransport as _;
        self.inner
            .start_local_mic_preview()
            .map_err(|err| VoiceError::Transport(err.to_string()))
    }

    fn stop_local_mic_preview(&mut self) -> Result<bool, VoiceError> {
        use mumbo_voice::VoiceTransport as _;
        self.inner
            .stop_local_mic_preview()
            .map_err(|err| VoiceError::Transport(err.to_string()))
    }

    fn force_stop_local_mic_preview(&mut self) -> bool {
        use mumbo_voice::VoiceTransport as _;
        let mut stopped = false;
        while self.inner.is_local_mic_preview_active() {
            match self.inner.stop_local_mic_preview() {
                Ok(was_final) => {
                    stopped = true;
                    if was_final {
                        break;
                    }
                }
                Err(_) => break,
            }
        }
        stopped
    }

    fn is_local_mic_preview_active(&self) -> bool {
        use mumbo_voice::VoiceTransport as _;
        self.inner.is_local_mic_preview_active()
    }

    fn local_mic_preview_level(&self) -> f32 {
        use mumbo_voice::VoiceTransport as _;
        self.inner.local_mic_preview_level()
    }

    fn local_audio_level(&self) -> f32 {
        use mumbo_voice::VoiceTransport as _;
        let connected = matches!(
            self.connection_state,
            VoiceConnectionState::Connected { .. }
        );
        let local_id = self.inner.active_join().map(|j| j.identity);
        let participants = self.inner.participants();
        mumbo_voice::compute_local_audio_level(
            &participants,
            local_id.as_deref(),
            self.is_transmitting && !self.inner.loopback_state().uplink_paused,
            self.is_muted,
            self.is_deafened,
            connected,
        )
    }

    fn local_input_monitor_level(&self) -> f32 {
        use mumbo_voice::VoiceTransport as _;
        mumbo_voice::sanitize_audio_level(self.inner.local_input_monitor_level())
    }

    fn local_input_monitor_dbfs(&self) -> f32 {
        use mumbo_voice::VoiceTransport as _;
        let dbfs = self.inner.local_input_monitor_dbfs();
        if dbfs.is_finite() {
            dbfs.clamp(
                mumbo_voice::METER_FLOOR_DBFS,
                mumbo_voice::METER_CEILING_DBFS,
            )
        } else {
            mumbo_voice::METER_FLOOR_DBFS
        }
    }

    fn set_audio_quality(
        &mut self,
        target_bitrate_bps: Option<u64>,
        hi_res_audio: bool,
        auto_gain_control: bool,
    ) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;
        let clamped = target_bitrate_bps.map(mumbo_voice::clamp_bitrate_bps);
        self.target_bitrate_bps = clamped;
        self.hi_res_audio = hi_res_audio;
        self.auto_gain_control = auto_gain_control;
        self.inner
            .set_audio_quality(clamped, hi_res_audio, auto_gain_control)
            .map_err(|err| VoiceError::Transport(err.to_string()))
    }

    fn audio_role(&self) -> AudioRole {
        self.audio_role
    }

    fn set_audio_role(&mut self, role: AudioRole) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;
        self.inner
            .set_audio_role(role)
            .map_err(|err| VoiceError::Transport(err.to_string()))?;
        self.audio_role = role;
        Ok(())
    }

    fn audio_role_status(&self) -> AudioRoleStatus {
        use mumbo_voice::VoiceTransport as _;
        self.inner.audio_role_status()
    }

    fn prepare_audio_for_join(
        &mut self,
        target_bitrate_bps: Option<u64>,
        hi_res_audio: bool,
        auto_gain_control: bool,
    ) -> Result<u64, VoiceError> {
        let start = std::time::Instant::now();
        self.set_audio_quality(target_bitrate_bps, hi_res_audio, auto_gain_control)?;
        let elapsed_ms = start.elapsed().as_millis() as u64;
        self.last_prep_ms = Some(elapsed_ms);
        Ok(elapsed_ms)
    }

    fn last_prep_ms(&self) -> Option<u64> {
        self.last_prep_ms
    }

    fn last_media_connect_ms(&self) -> Option<u64> {
        self.last_media_connect_ms
    }

    fn live_tracks_snapshot(&self) -> LiveTracksSnapshot {
        from_mumbo_voice_live_tracks_snapshot(self.inner.live_tracks_snapshot())
    }

    fn set_video_track_subscribed(
        &mut self,
        track_sid: &str,
        subscribed: bool,
    ) -> Result<(), VoiceError> {
        self.inner
            .set_video_track_subscribed(track_sid, subscribed)
            .map_err(map_video_stage_error)
    }

    fn poll_video_frame_rgba(
        &mut self,
        track_sid: &str,
        dst: &mut Vec<u8>,
    ) -> Result<Option<VideoFrameMeta>, VoiceError> {
        poll_rgba_with_resize(dst, |buf| self.inner.poll_video_frame_rgba(track_sid, buf))
    }

    fn set_screen_audio_volume(
        &mut self,
        track_sid: Option<&str>,
        volume: f32,
    ) -> Result<(), VoiceError> {
        let _ = self
            .inner
            .set_screen_audio_volume(track_sid, volume)
            .map_err(map_video_stage_error)?;
        Ok(())
    }

    fn set_screen_share_enabled(
        &mut self,
        enabled: bool,
        preset_json: Option<&str>,
    ) -> Result<(), VoiceError> {
        let cfg = mumbo_voice::ScreenSharePublishConfig::parse_json(preset_json)
            .map_err(map_video_stage_error)?;
        self.inner
            .set_screen_share_enabled(enabled, cfg)
            .map_err(map_video_stage_error)
    }

    fn set_join_node_routing(&mut self, routing: &crate::api::JoinTokenNodeRouting) {
        self.pending_node_routing = Some(routing.clone().normalized());
    }

    fn connect_stream_room(&mut self, params: StreamRoomJoinParams) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;
        self.inner
            .connect_stream_room(params)
            .map_err(map_livekit_voice_error)
    }

    fn disconnect_stream_room(&mut self) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;
        self.inner
            .disconnect_stream_room()
            .map_err(map_livekit_voice_error)
    }

    fn stream_room_status(&self) -> StreamRoomStatusSnapshot {
        use mumbo_voice::VoiceTransport as _;
        self.inner.stream_room_status()
    }

    fn configure_audio_mix(&mut self, config: AudioMixSessionConfig) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;
        let mixer_id = config.token_config.mixer_identity.trim().to_string();
        self.inner
            .configure_audio_mix(config)
            .map_err(map_livekit_voice_error)?;
        self.configured_mixer_identity = if mixer_id.is_empty() {
            DEFAULT_MIXER_IDENTITY.to_string()
        } else {
            mixer_id
        };
        Ok(())
    }

    fn reset_audio_mix(&mut self) {
        use mumbo_voice::VoiceTransport as _;
        self.inner.reset_audio_mix();
        self.local_speaker_gains.clear();
        self.configured_mixer_identity = DEFAULT_MIXER_IDENTITY.to_string();
    }

    fn push_audio_mix_event(&mut self, event: AudioMixEvent) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;
        self.inner
            .push_audio_mix_event(event)
            .map_err(map_livekit_voice_error)
    }

    fn push_audio_mix_event_at(
        &mut self,
        event: AudioMixEvent,
        now_ms: u64,
    ) -> Result<(), VoiceError> {
        use mumbo_voice::VoiceTransport as _;
        self.inner
            .push_audio_mix_event_at(event, now_ms)
            .map_err(map_livekit_voice_error)
    }

    fn drain_audio_mix_actions(&mut self) -> Vec<AudioMixAction> {
        use mumbo_voice::VoiceTransport as _;
        self.inner.drain_audio_mix_actions()
    }

    fn audio_mix_status(&self) -> AudioMixStatus {
        use mumbo_voice::VoiceTransport as _;
        self.inner.audio_mix_status()
    }

    fn is_mix_track_subscribed(&self) -> bool {
        use mumbo_voice::VoiceTransport as _;
        self.inner.audio_mix_status().effective_mode == DownlinkAudioMode::Mixed
    }

    fn subscribed_direct_track_count(&self) -> usize {
        use mumbo_voice::VoiceTransport as _;
        let status = self.inner.audio_mix_status();
        match status.effective_mode {
            DownlinkAudioMode::Mixed => status.split_identities.len(),
            DownlinkAudioMode::Direct => self
                .participants
                .iter()
                .filter(|p| {
                    !p.is_local
                        && !is_hidden_mixer_participant(
                            &p.identity,
                            &self.configured_mixer_identity,
                        )
                })
                .count(),
        }
    }

    fn set_remote_speaker_local_gain(
        &mut self,
        identity: &str,
        gain: f32,
    ) -> Result<(), VoiceError> {
        if is_hidden_mixer_participant(identity, &self.configured_mixer_identity) {
            return Ok(());
        }
        self.local_speaker_gains
            .insert(identity.to_string(), clamp_speaker_volume(gain));
        Ok(())
    }

    fn remote_speaker_local_gain(&self, identity: &str) -> Option<f32> {
        self.local_speaker_gains.get(identity).copied()
    }
}

fn poll_rgba_with_resize<F>(
    dst: &mut Vec<u8>,
    mut poll_fn: F,
) -> Result<Option<VideoFrameMeta>, VoiceError>
where
    F: FnMut(
        &mut [u8],
    )
        -> Result<mumbo_voice::video_stage::FrameCopyResult, mumbo_voice::VideoStageError>,
{
    for _attempt in 0..2 {
        match poll_fn(dst.as_mut_slice()) {
            Ok(meta) => {
                return Ok(Some(VideoFrameMeta {
                    width: meta.width,
                    height: meta.height,
                    stride: meta.stride,
                    timestamp_us: meta.timestamp_us,
                }));
            }
            Err(mumbo_voice::VideoStageError::NoFrame) => return Ok(None),
            Err(mumbo_voice::VideoStageError::BufferTooSmall { height, stride, .. }) => {
                let needed = (height as usize)
                    .checked_mul(stride as usize)
                    .ok_or_else(|| {
                        VoiceError::Transport("video frame size overflow".to_string())
                    })?;
                if needed > mumbo_voice::video_stage::MAX_RGBA_FRAME_BYTES {
                    return Err(VoiceError::LimitExceeded(
                        "video frame exceeds max RGBA buffer bound".to_string(),
                    ));
                }
                dst.resize(needed, 0);
            }
            Err(other) => return Err(map_video_stage_error(other)),
        }
    }
    Ok(None)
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
            audio_profile: None,
            audio_preset: None,
            allow_screen_share: false,
            allow_video: false,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-25T00:00:00Z".to_string(),
            audio_mix: None,
        }
    }

    #[test]
    fn join_policy_applies_only_to_the_current_room() {
        use mumbo_voice::{AudioPublishParams, VoiceMediaOptions};
        let publish = |token: &JoinTokenResponse| {
            let (audio_profile, audio_preset) = join_audio_policy(token);
            AudioPublishParams::from_media_options(&VoiceMediaOptions {
                audio_profile,
                audio_preset,
                target_bitrate_bps: Some(320_000),
                ..Default::default()
            })
        };
        let mut token: JoinTokenResponse = serde_json::from_str(include_str!(
            "../../../protocol/fixtures/join_token_response.json"
        ))
        .unwrap();
        assert_eq!(publish(&token).max_bitrate_bps, 320_000);
        token.audio_preset.as_mut().unwrap().max_bitrate_bps = 48_000;
        assert_eq!(publish(&token).max_bitrate_bps, 48_000);
        token.audio_profile = Some("low_bandwidth".into());
        assert_eq!(publish(&token).max_bitrate_bps, 12_000);
        token.audio_preset.as_mut().unwrap().profile = "low_bandwidth".into();
        assert_eq!(publish(&token).max_bitrate_bps, 12_000);
        token.audio_preset = None;
        assert_eq!(publish(&token).max_bitrate_bps, 12_000);
        token.audio_profile = Some("music_hifi".into());
        assert_eq!(publish(&token).channels, 2);
        assert_eq!(publish(&sample_token()).max_bitrate_bps, 320_000);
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
    fn transmit_mode_helper_identifies_push_to_talk() {
        assert!(!TransmitMode::VoiceActivity.is_push_to_talk());
        assert!(TransmitMode::PushToTalk.is_push_to_talk());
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

    #[test]
    fn reconnect_policy_converts_to_shared_mumbo_voice_policy() {
        let local = ReconnectPolicy {
            base_delay: Duration::from_millis(250),
            max_delay: Duration::from_secs(4),
            multiplier: 2.0,
            jitter_ratio: 0.15,
            max_attempts: 5,
        };
        let shared = mumbo_voice::ReconnectPolicy::from(&local);
        assert_eq!(shared.initial_delay_ms, 250);
        assert_eq!(shared.max_delay_ms, 4_000);
        assert_eq!(shared.multiplier, 2.0);
        assert_eq!(shared.jitter_ratio, 0.15);
        assert_eq!(shared.max_attempts, Some(5));
        assert_eq!(shared.next_delay(0), local.delay_for_attempt(0, 0.0));
        assert_eq!(shared.next_delay(5), local.delay_for_attempt(5, 0.0));
    }

    #[test]
    fn voice_backend_name_matches_active_feature() {
        #[cfg(feature = "livekit-voice")]
        assert_eq!(voice_backend_name(), "mumbo-voice-livekit");
        #[cfg(not(feature = "livekit-voice"))]
        assert_eq!(voice_backend_name(), "mock");
    }

    #[cfg(not(feature = "livekit-voice"))]
    #[test]
    fn default_voice_transport_implements_lifecycle_and_invariants() {
        let mut transport = default_voice_transport();
        assert_eq!(
            transport.connection_state(),
            &VoiceConnectionState::Disconnected
        );
        assert!(transport.participants().is_empty());

        let mut invalid = sample_token();
        invalid.token = "   ".to_string();
        assert!(matches!(
            transport.connect(&invalid),
            Err(VoiceError::InvalidToken(_))
        ));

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

        transport.set_transmitting(true).expect("start ptt");
        assert!(transport.is_transmitting());
        assert!(transport.participants()[0].is_speaking);

        transport.set_muted(true).expect("mute");
        assert!(transport.is_muted());
        assert!(!transport.is_transmitting());
        assert!(!transport.participants()[0].is_speaking);

        transport.set_deafened(true).expect("deafen");
        assert!(transport.is_deafened());
        assert!(transport.is_muted());
        assert!(!transport.is_transmitting());

        transport.disconnect().expect("disconnect");
        assert_eq!(
            transport.connection_state(),
            &VoiceConnectionState::Disconnected
        );
        assert_eq!(transport.active_channel_id(), None);
        assert!(transport.participants().is_empty());
    }

    #[cfg(not(feature = "livekit-voice"))]
    #[test]
    fn default_voice_transport_integrates_with_reconnect_state_machine() {
        let mut transport = default_voice_transport();
        let mut sm = ReconnectStateMachine::new(ReconnectPolicy {
            base_delay: Duration::from_millis(200),
            max_delay: Duration::from_millis(800),
            multiplier: 2.0,
            jitter_ratio: 0.0,
            max_attempts: 2,
        });

        let token = sample_token();
        transport.connect(&token).expect("connect");
        sm.on_connected(transport.active_room_name().unwrap());
        assert_eq!(
            sm.to_voice_connection_state(),
            *transport.connection_state()
        );

        let drop_state = sm.on_connection_lost_with_rng(&token.room_name, "lost", || 0.0);
        assert!(matches!(
            drop_state,
            ReconnectState::Reconnecting {
                attempt: 1,
                delay,
                ..
            } if *delay == Duration::from_millis(200)
        ));

        transport.disconnect().expect("disconnect");
        transport.connect(&token).expect("reconnect");
        sm.on_connected(transport.active_room_name().unwrap());
        assert_eq!(
            sm.to_voice_connection_state(),
            *transport.connection_state()
        );
    }

    #[cfg(feature = "livekit-voice")]
    #[test]
    fn desktop_voice_adapter_cold_start_and_livekit_config_invariants() {
        let shared_policy = mumbo_voice::ReconnectPolicy {
            initial_delay_ms: 150,
            max_delay_ms: 600,
            multiplier: 2.0,
            jitter_ratio: 0.0,
            max_attempts: Some(3),
        };
        let mut adapter = DesktopVoiceAdapter::with_reconnect_policy(shared_policy);
        assert_eq!(
            adapter.adapter_config().fast_switch_rpc_method,
            "mumbo.channel.switch"
        );
        // #487 changed LiveKitAdapterConfig::default().auto_subscribe to false (on-demand video).
        assert!(!adapter.adapter_config().auto_subscribe);

        // Cold-start invariant: disconnected, no room, no participants, not transmitting.
        assert_eq!(
            adapter.connection_state(),
            &VoiceConnectionState::Disconnected
        );
        assert_eq!(adapter.active_channel_id(), None);
        assert_eq!(adapter.active_room_name(), None);
        assert!(adapter.participants().is_empty());
        assert!(!adapter.is_transmitting());

        // Debug output never exposes tokens or secrets.
        let dbg = format!("{adapter:?}");
        assert!(dbg.contains("mumbo-voice-livekit"));
        assert!(!dbg.contains("redacted-test-token"));

        // Invalid token is rejected before touching any network/audio device.
        let mut invalid = sample_token();
        invalid.token = "   ".to_string();
        assert!(matches!(
            adapter.connect(&invalid),
            Err(VoiceError::InvalidToken(_))
        ));

        // Disconnected mute/deafen carry locally; PTT transmit fails safely.
        adapter.set_muted(true).expect("pre-join mute");
        assert!(adapter.is_muted());
        adapter.set_deafened(true).expect("pre-join deafen");
        assert!(adapter.is_deafened());
        assert!(adapter.is_muted());
        adapter
            .set_transmitting(false)
            .expect("stop ptt while idle");
        assert!(!adapter.is_transmitting());

        adapter.set_deafened(false).expect("undeafen");
        adapter.set_muted(false).expect("unmute");
        assert!(matches!(
            adapter.set_transmitting(true),
            Err(VoiceError::NotConnected)
        ));

        // Disconnecting an already disconnected adapter is a safe no-op.
        adapter.disconnect().expect("idempotent disconnect");
        adapter.sync_from_backend();
        assert_eq!(
            adapter.connection_state(),
            &VoiceConnectionState::Disconnected
        );
    }

    #[test]
    fn mock_transport_post_vad_local_speaking_strictly_gated() {
        let mut transport = MockVoiceTransport::new();
        transport.connect(&sample_token()).expect("connect");

        // Pre-VAD/closed gate must suppress local speaking even when transmitting.
        transport.set_transmitting(true).expect("transmit");
        transport.set_local_speaking_context(TransmitMode::VoiceActivity, false, true, false);
        assert!(transport.is_transmitting());
        assert!(!transport.participants()[0].is_speaking);

        // Inactive processor suppresses local speaking even when gate is open.
        transport.set_local_speaking_context(TransmitMode::VoiceActivity, false, false, true);
        assert!(!transport.participants()[0].is_speaking);

        // Active processor + open post-VAD gate lights up local speaking.
        transport.set_local_speaking_context(TransmitMode::VoiceActivity, false, true, true);
        assert!(transport.participants()[0].is_speaking);

        // Loopback active strictly suppresses local speaking and stops uplink.
        transport.set_loopback_local(true).expect("local loopback");
        assert!(!transport.is_transmitting());
        assert!(!transport.participants()[0].is_speaking);
        transport.stop_loopback().expect("stop loopback");

        // PTT mode requires ptt_active && processor_active && gate_open.
        transport.set_transmitting(true).expect("transmit ptt");
        transport.set_local_speaking_context(TransmitMode::PushToTalk, false, true, true);
        assert!(!transport.participants()[0].is_speaking);
        transport.set_local_speaking_context(TransmitMode::PushToTalk, true, true, false);
        assert!(!transport.participants()[0].is_speaking);
        transport.set_local_speaking_context(TransmitMode::PushToTalk, true, true, true);
        assert!(transport.participants()[0].is_speaking);
    }

    #[test]
    fn mock_transport_local_mic_preview_lease_lifecycle_and_connect_teardown() {
        let mut transport = MockVoiceTransport::new();
        // Cold start: zero mic preview capture.
        assert!(!transport.is_local_mic_preview_active());
        assert_eq!(transport.local_mic_preview_level(), 0.0);

        // Frames observed while inactive stay strictly silent.
        transport.inject_preview_level(0.92, 100);
        assert_eq!(transport.local_mic_preview_level(), 0.0);

        // Ref-counted 0 -> 1 -> 2 -> 1 -> 0 transitions.
        assert!(transport.start_local_mic_preview().expect("acquire 1"));
        assert!(transport.is_local_mic_preview_active());
        assert!(!transport.start_local_mic_preview().expect("acquire 2"));

        transport.inject_preview_level(0.65, 200);
        assert!(transport.local_mic_preview_level() > 0.0);

        assert!(!transport.stop_local_mic_preview().expect("release 1"));
        assert!(transport.is_local_mic_preview_active());
        assert!(transport.stop_local_mic_preview().expect("release 2"));
        assert!(!transport.is_local_mic_preview_active());
        assert_eq!(transport.local_mic_preview_level(), 0.0);

        // Connecting to voice force-stops active nested preview leases.
        assert!(transport.start_local_mic_preview().expect("reacquire 1"));
        assert!(!transport.start_local_mic_preview().expect("reacquire 2"));
        assert!(transport.is_local_mic_preview_active());
        transport.connect(&sample_token()).expect("connect");
        assert!(!transport.is_local_mic_preview_active());
        assert_eq!(transport.local_mic_preview_level(), 0.0);
    }

    #[test]
    fn mock_transport_forwards_and_clamps_audio_quality() {
        let mut transport = MockVoiceTransport::new();
        assert_eq!(transport.target_bitrate_bps(), Some(128_000));
        assert!(!transport.hi_res_audio());
        assert!(transport.auto_gain_control());

        transport
            .set_audio_quality(Some(999_999), true, false)
            .expect("clamp high");
        assert_eq!(transport.target_bitrate_bps(), Some(510_000));
        assert!(transport.hi_res_audio());
        assert!(!transport.auto_gain_control());

        transport
            .set_audio_quality(Some(1_000), false, true)
            .expect("clamp low");
        assert_eq!(transport.target_bitrate_bps(), Some(12_000));
        assert!(!transport.hi_res_audio());
        assert!(transport.auto_gain_control());
    }

    #[test]
    fn mock_transport_warm_switch_latest_wins_and_redaction() {
        let mut transport = MockVoiceTransport::new();
        let tok_a = sample_token();
        let gen_a = transport.begin_channel_switch("ch-a", "mumbo-a", &tok_a.url);
        let gen_b = transport.begin_channel_switch("ch-b", "mumbo-b", &tok_a.url);
        assert!(gen_b > gen_a);
        assert_eq!(
            transport.channel_switch_status().phase,
            ChannelSwitchPhase::RequestingToken
        );

        // Superseded switch is ignored.
        assert!(!transport.switch_channel_warm(gen_a, &tok_a).expect("stale"));
        assert!(transport.active_channel_id().is_none());

        // Commit B (initial cold connect).
        let tok_b = JoinTokenResponse {
            channel_id: "ch-b".to_string(),
            room_name: "mumbo-b".to_string(),
            ..tok_a.clone()
        };
        assert!(transport
            .switch_channel_warm(gen_b, &tok_b)
            .expect("join b"));
        assert_eq!(transport.active_channel_id(), Some("ch-b"));
        assert_eq!(
            transport.channel_switch_status().phase,
            ChannelSwitchPhase::Ready
        );
        assert!(!transport.channel_switch_status().same_server);
        assert_eq!(transport.warm_switch_count(), 0);
        assert_eq!(transport.disconnect_count(), 0);

        // Same-server switch B -> C retains warm audio without full disconnect.
        let tok_c = JoinTokenResponse {
            channel_id: "ch-c".to_string(),
            room_name: "mumbo-c".to_string(),
            ..tok_a.clone()
        };
        let gen_c = transport.begin_channel_switch("ch-c", "mumbo-c", &tok_c.url);
        assert!(transport.channel_switch_status().same_server);
        assert!(transport
            .switch_channel_warm(gen_c, &tok_c)
            .expect("warm c"));
        assert_eq!(transport.active_channel_id(), Some("ch-c"));
        assert_eq!(transport.warm_switch_count(), 1);
        assert_eq!(transport.disconnect_count(), 0);
        assert!(transport.channel_switch_status().warm_audio_retained);

        // Cross-server switch triggers full disconnect count increment.
        let tok_d = JoinTokenResponse {
            url: "wss://other.example.com".to_string(),
            channel_id: "ch-d".to_string(),
            room_name: "mumbo-d".to_string(),
            ..tok_a.clone()
        };
        let gen_d = transport.begin_channel_switch("ch-d", "mumbo-d", &tok_d.url);
        assert!(!transport.channel_switch_status().same_server);
        assert!(transport
            .switch_channel_warm(gen_d, &tok_d)
            .expect("cold d"));
        assert_eq!(transport.disconnect_count(), 1);
        assert!(!transport.channel_switch_status().warm_audio_retained);

        // Failure strictly redacts JWTs and URL query secrets.
        let fake_jwt =
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJhbGljZSJ9.c2lnbmF0dXJlMTIzNDU2";
        let gen_e = transport.begin_channel_switch("ch-e", "mumbo-e", &tok_d.url);
        assert!(transport.fail_channel_switch(
            gen_e,
            &format!(
                "connect wss://user:pw@other.example.com/rtc?access_token={fake_jwt} {fake_jwt}"
            )
        ));
        let status = transport.channel_switch_status();
        assert_eq!(status.phase, ChannelSwitchPhase::Failed);
        let dbg = format!("{status:?}");
        assert!(!dbg.contains(fake_jwt));
        assert!(!dbg.contains("user:pw"));
        assert!(!dbg.contains("access_token="));

        // Invalid token preserves current room.
        let gen_f = transport.begin_channel_switch("ch-f", "mumbo-f", &tok_d.url);
        let mut bad = tok_d.clone();
        bad.token = "   ".to_string();
        assert!(matches!(
            transport.switch_channel_warm(gen_f, &bad),
            Err(VoiceError::InvalidToken(_))
        ));
        assert_eq!(transport.active_channel_id(), Some("ch-d"));

        // Disconnect resets switch status to Idle while keeping generation monotonic.
        transport.disconnect().expect("disconnect");
        assert_eq!(
            transport.channel_switch_status().phase,
            ChannelSwitchPhase::Idle
        );
        let gen_g = transport.begin_channel_switch("ch-g", "mumbo-g", &tok_a.url);
        assert!(gen_g > gen_f);
    }

    #[test]
    fn mock_transport_video_stage_enforces_limit_resize_and_volume() {
        let mut transport = MockVoiceTransport::new();
        let mut tok = sample_token();
        tok.allow_screen_share = true;
        transport.connect(&tok).expect("connect");

        transport.seed_remote_video_track(
            "TR_v1",
            "bob",
            "Bob",
            LiveVideoTrackSource::ScreenShare,
            2,
            2,
        );
        transport.seed_remote_video_track(
            "TR_v2",
            "whip-obs",
            "OBS",
            LiveVideoTrackSource::ScreenShare,
            2,
            2,
        );
        transport.seed_remote_video_track(
            "TR_v3",
            "carol",
            "Carol",
            LiveVideoTrackSource::ScreenShare,
            2,
            2,
        );
        transport.seed_screen_audio_track("TR_a1", "bob");

        // On-demand default: nothing subscribed.
        assert_eq!(transport.live_tracks_snapshot().subscribed_video_count, 0);

        transport
            .set_video_track_subscribed("TR_v1", true)
            .expect("sub 1");
        transport
            .set_video_track_subscribed("TR_v2", true)
            .expect("sub 2");
        assert!(matches!(
            transport.set_video_track_subscribed("TR_v3", true),
            Err(VoiceError::LimitExceeded(_))
        ));

        // Poll with empty buffer returns Ok(None) when no frame queued.
        let mut buf = Vec::new();
        assert_eq!(
            transport
                .poll_video_frame_rgba("TR_v1", &mut buf)
                .expect("no frame"),
            None
        );

        // Push 2x2 RGBA frame and poll starting from an empty Vec (tests -9 resize retry).
        let pixels = vec![255u8; 2 * 2 * 4];
        transport
            .push_mock_video_frame_rgba("TR_v1", 2, 2, 8, 1234, &pixels)
            .expect("push frame");
        let meta = transport
            .poll_video_frame_rgba("TR_v1", &mut buf)
            .expect("poll frame")
            .expect("frame present");
        assert_eq!(meta.width, 2);
        assert_eq!(meta.height, 2);
        assert_eq!(meta.stride, 8);
        assert_eq!(buf.len(), 16);

        // Independent screen audio volume & hard-mute backend honesty.
        transport
            .set_screen_audio_volume(Some("TR_a1"), 0.0)
            .expect("mute screen audio");
        let snap = transport.live_tracks_snapshot();
        assert_eq!(snap.screen_audio_tracks.len(), 1);
        assert!(!snap.screen_audio_tracks[0].effective_enabled);
        assert_eq!(
            snap.screen_audio_tracks[0].volume_backend,
            SCREEN_AUDIO_VOLUME_BACKEND
        );

        // Screen share enable/disable.
        transport
            .set_screen_share_enabled(true, Some(r#"{"preset":"1080p60","include_cursor":true}"#))
            .expect("enable screen share");
        let snap = transport.live_tracks_snapshot();
        assert!(snap.local_screen_share.enabled);
        assert_eq!(
            snap.local_screen_share.preset,
            ScreenSharePreset::P1080Fps60
        );

        // Disconnect clears stage state cleanly.
        transport.disconnect().expect("disconnect");
        assert_eq!(transport.live_tracks_snapshot().video_tracks.len(), 0);
        assert!(!transport.live_tracks_snapshot().local_screen_share.enabled);
    }

    #[test]
    fn muted_local_input_monitor_stays_live_while_audio_uplink_is_zero() {
        let mut transport = MockVoiceTransport::new();
        assert_eq!(transport.local_input_monitor_level(), 0.0);
        assert_eq!(
            transport.local_input_monitor_dbfs(),
            mumbo_voice::METER_FLOOR_DBFS
        );

        // Disconnected always reports 0.0 / floor dBFS.
        transport.set_mock_input_monitor_level(0.75);
        assert_eq!(transport.local_input_monitor_level(), 0.0);
        assert_eq!(transport.local_audio_level(), 0.0);

        transport.connect(&sample_token()).expect("connect");
        transport.set_mock_local_audio_level(0.6);
        transport.set_mock_input_monitor_level(0.7);
        transport.set_transmitting(true).expect("tx");
        assert!(transport.local_audio_level() > 0.0);
        assert!(transport.local_input_monitor_level() > 0.0);

        // Muting forces uplink local_audio_level to 0.0 while keeping pre-mute monitor live!
        transport.set_muted(true).expect("mute");
        assert_eq!(transport.local_audio_level(), 0.0);
        assert!((transport.local_input_monitor_level() - 0.7).abs() < 1e-6);
        assert!(transport.local_input_monitor_dbfs() > mumbo_voice::METER_FLOOR_DBFS);

        // Disconnect resets both levels strictly to 0.0 / floor dBFS.
        transport.disconnect().expect("disconnect");
        assert_eq!(transport.local_audio_level(), 0.0);
        assert_eq!(transport.local_input_monitor_level(), 0.0);
        assert_eq!(
            transport.local_input_monitor_dbfs(),
            mumbo_voice::METER_FLOOR_DBFS
        );
    }

    #[test]
    fn audio_role_env_planner_never_overrides_explicit_user_env() {
        let missing_all = missing_linux_audio_role_env_vars(AudioRole::NonDuckingMedia, |_| false);
        assert_eq!(
            missing_all,
            vec![
                ("PULSE_PROP_media.role", "game"),
                ("PIPEWIRE_PROPS", "{ media.role = Game }"),
            ]
        );

        let keep_pulse = missing_linux_audio_role_env_vars(AudioRole::NonDuckingMedia, |k| {
            k == "PULSE_PROP_media.role"
        });
        assert_eq!(
            keep_pulse,
            vec![("PIPEWIRE_PROPS", "{ media.role = Game }")]
        );

        let keep_both = missing_linux_audio_role_env_vars(AudioRole::NonDuckingMedia, |_| true);
        assert!(keep_both.is_empty());

        let system_call = missing_linux_audio_role_env_vars(AudioRole::SystemCallMode, |_| false);
        assert!(system_call.is_empty());
    }

    #[test]
    fn mock_voice_transport_audio_role_status_and_hires_aec_bypass() {
        let mut transport = MockVoiceTransport::new();
        assert_eq!(transport.audio_role(), AudioRole::NonDuckingMedia);
        assert_eq!(transport.audio_role_call_count(), 0);

        let disconnected = transport.audio_role_status();
        assert_eq!(disconnected.audio_role, AudioRole::NonDuckingMedia);
        assert_eq!(disconnected.active_aec_mode, ActiveAecMode::None);
        assert!(disconnected.effective_echo_cancellation);

        transport.connect(&sample_token()).expect("connect");
        let connected = transport.audio_role_status();
        assert_eq!(connected.active_aec_mode, ActiveAecMode::SoftwareAec3);
        assert!(connected.effective_echo_cancellation);

        // Hi-Res Audio forces effective AEC off and ActiveAecMode::None.
        transport
            .set_audio_quality(Some(256_000), true, true)
            .expect("hi-res on");
        let hi_res = transport.audio_role_status();
        assert_eq!(hi_res.active_aec_mode, ActiveAecMode::None);
        assert!(!hi_res.effective_echo_cancellation);

        transport
            .set_audio_quality(Some(128_000), false, true)
            .expect("hi-res off");
        transport.set_mock_hardware_aec_available(true);
        assert_eq!(
            transport.audio_role_status().active_aec_mode,
            ActiveAecMode::Hardware
        );
        transport.set_mock_hardware_aec_available(false);

        transport
            .set_audio_role(AudioRole::SystemCallMode)
            .expect("switch to system call mode");
        assert_eq!(transport.audio_role(), AudioRole::SystemCallMode);
        assert_eq!(transport.audio_role_call_count(), 1);
        assert_eq!(
            transport.audio_role_status().applied_mechanism,
            "system_call_mode"
        );

        // Configurable status override propagates verbatim for UI/restart tests.
        let override_status = AudioRoleStatus {
            audio_role: AudioRole::NonDuckingMedia,
            applied_mechanism: "linux_pre_adm_env_user_override".to_string(),
            linux_pre_adm_env_applied: false,
            windows_endpoint_pinned: false,
            active_aec_mode: ActiveAecMode::SoftwareAec3,
            effective_echo_cancellation: true,
        };
        transport.set_mock_audio_role_status(Some(override_status.clone()));
        assert_eq!(transport.audio_role_status(), override_status);
        transport
            .set_audio_role(AudioRole::NonDuckingMedia)
            .expect("set role with override");
        assert_eq!(transport.audio_role_call_count(), 2);
        assert_eq!(
            transport.audio_role_status().applied_mechanism,
            "linux_pre_adm_env_user_override"
        );
    }

    #[test]
    fn mock_split_stream_room_enforces_zero_mic_and_cold_teardown() {
        let mut transport = MockVoiceTransport::new();
        let node_a_tok = JoinTokenResponse {
            url: "wss://node-a.example.invalid".to_string(),
            token: "jwt-a".to_string(),
            channel_id: "c1".to_string(),
            room_name: "mumbo-c1".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            audio_profile: None,
            audio_preset: None,
            allow_screen_share: true,
            allow_video: false,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-28T01:00:00Z".to_string(),
            audio_mix: None,
        };
        transport.connect(&node_a_tok).expect("connect node a");
        assert!(!transport.is_stream_room_split());

        // Connect secondary Node B stream room with viewer role.
        transport
            .connect_stream_room(StreamRoomJoinParams {
                url: "wss://node-b.example.invalid".to_string(),
                token: "jwt-b-secret".to_string(),
                channel_id: "c1".to_string(),
                room_name: "mumbo-live-c1".to_string(),
                stream_node_id: Some("node-b".to_string()),
                stream_node_region: Some("eu-central".to_string()),
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                role: Some("viewer".to_string()),
            })
            .expect("connect stream room");
        assert!(transport.is_stream_room_split());
        assert_eq!(
            transport.active_stream_node_region().as_deref(),
            Some("eu-central")
        );
        assert_eq!(
            transport.active_stream_url(),
            Some("wss://node-b.example.invalid")
        );
        assert_eq!(transport.active_stream_room_name(), Some("mumbo-live-c1"));
        assert_eq!(transport.stream_room_mic_capture_count(), 0);
        assert_eq!(transport.stream_room_connect_count(), 1);
        assert_eq!(transport.mock_stream_room_role(), Some("viewer"));

        // Node B failure preserves primary Voice on Node A and sanitizes error.
        transport.set_fail_next_stream_room_connect(Some(
            "dial wss://u:p@node-b.example.invalid/rtc?access_token=eyJhbGciOiJIUzI1NiJ9.eyJhIjoxfQ.sig".to_string(),
        ));
        let err = transport
            .connect_stream_room(StreamRoomJoinParams {
                url: "wss://node-b.example.invalid".to_string(),
                token: "jwt-b-upgrade".to_string(),
                channel_id: "c1".to_string(),
                room_name: "mumbo-live-c1".to_string(),
                stream_node_id: Some("node-b".to_string()),
                stream_node_region: Some("eu-central".to_string()),
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                role: Some("broadcaster".to_string()),
            })
            .expect_err("expected Node B failure");
        assert!(!err.to_string().contains("eyJhbGciOiJIUzI1NiJ9"));
        assert_eq!(transport.active_channel_id(), Some("c1"));
        assert!(matches!(
            transport.connection_state(),
            VoiceConnectionState::Connected { .. }
        ));
        assert_eq!(transport.stream_room_mic_capture_count(), 0);

        // Reconnect Node B, then switch cross-node to Node C -> cold teardown of both rooms.
        transport
            .connect_stream_room(StreamRoomJoinParams {
                url: "wss://node-b.example.invalid".to_string(),
                token: "jwt-b-2".to_string(),
                channel_id: "c1".to_string(),
                room_name: "mumbo-live-c1".to_string(),
                stream_node_id: Some("node-b".to_string()),
                stream_node_region: Some("eu-central".to_string()),
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                role: Some("broadcaster".to_string()),
            })
            .expect("reconnect node b");
        let dc_before = transport.disconnect_count();
        let stream_dc_before = transport.stream_room_disconnect_count();
        let gen = transport.begin_channel_switch("c2", "mumbo-c2", "wss://node-c.example.invalid");
        let node_c_tok = JoinTokenResponse {
            url: "wss://node-c.example.invalid".to_string(),
            token: "jwt-c".to_string(),
            channel_id: "c2".to_string(),
            room_name: "mumbo-c2".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            audio_profile: None,
            audio_preset: None,
            allow_screen_share: false,
            allow_video: false,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-28T01:00:00Z".to_string(),
            audio_mix: None,
        };
        assert!(transport
            .switch_channel_warm(gen, &node_c_tok)
            .expect("cross-node switch"));
        assert_eq!(transport.disconnect_count(), dc_before + 1);
        assert!(transport.stream_room_disconnect_count() > stream_dc_before);
        assert!(!transport.is_stream_room_split());
        assert_eq!(transport.stream_room_mic_capture_count(), 0);
        assert!(!transport.channel_switch_status().same_server);
    }

    #[test]
    fn audio_mix_identity_first_routing_and_track_subscribed_gating() {
        let mut transport = MockVoiceTransport::new();
        transport.connect(&sample_token()).expect("connect");
        transport
            .configure_audio_mix(AudioMixSessionConfig {
                token_config: TokenAudioMixConfig {
                    mode: DownlinkAudioMode::Mixed,
                    reason: AudioMixReason::Default,
                    mixer_identity: DEFAULT_MIXER_IDENTITY.to_string(),
                    mix_track_name: mix_track_name_for("alice"),
                    sample_rate_hz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
                    channels: DEFAULT_AUDIO_MIX_CHANNELS,
                },
                e2ee_active: false,
                has_e2ee_key: false,
                own_identity: Some("alice".to_string()),
                server_audio_mix_supported: Some(true),
                speakers: BTreeMap::new(),
            })
            .expect("configure mixed");
        let _ = transport.drain_audio_mix_actions();

        // Ruling #1861: mumbo-mixer publishes mumbo-mix:<listener> with TrackSource::Microphone.
        // Identity MUST be evaluated BEFORE TrackSource.
        let own_mix = RemoteAudioPublication {
            participant_identity: "mumbo-mixer".to_string(),
            track_name: "mumbo-mix:alice".to_string(),
            source: RemoteAudioTrackSource::Microphone,
            is_muted: false,
        };
        let other_mix = RemoteAudioPublication {
            participant_identity: "mumbo-mixer".to_string(),
            track_name: "mumbo-mix:bob".to_string(),
            source: RemoteAudioTrackSource::Microphone,
            is_muted: false,
        };
        let unsplit_bob = RemoteAudioPublication {
            participant_identity: "bob".to_string(),
            track_name: "mic".to_string(),
            source: RemoteAudioTrackSource::Microphone,
            is_muted: false,
        };
        let screen_audio = RemoteAudioPublication {
            participant_identity: "bob".to_string(),
            track_name: "screen-audio".to_string(),
            source: RemoteAudioTrackSource::ScreenShareAudio,
            is_muted: false,
        };
        let whip_audio = RemoteAudioPublication {
            participant_identity: "ingress-1".to_string(),
            track_name: "whip".to_string(),
            source: RemoteAudioTrackSource::UnknownWhip,
            is_muted: false,
        };

        let pub_own = transport.simulate_remote_track_published(&own_mix, "TR_mix_1", 10);
        assert_eq!(pub_own.decision, SubscriptionDecision::Subscribe);
        assert_eq!(pub_own.reason, SubscriptionReason::MixedOwnMixTrack);

        let pub_other = transport.simulate_remote_track_published(&other_mix, "TR_mix_other", 11);
        assert_eq!(pub_other.decision, SubscriptionDecision::Unsubscribe);
        assert_eq!(
            pub_other.reason,
            SubscriptionReason::MixedRejectOtherMixTrack
        );

        let pub_bob = transport.simulate_remote_track_published(&unsplit_bob, "TR_bob", 12);
        assert_eq!(pub_bob.decision, SubscriptionDecision::Unsubscribe);
        assert_eq!(
            pub_bob.reason,
            SubscriptionReason::MixedUnsubscribeUnsplitSpeaker
        );

        assert_eq!(
            transport
                .simulate_remote_track_published(&screen_audio, "TR_ss", 13)
                .decision,
            SubscriptionDecision::Subscribe
        );
        assert_eq!(
            transport
                .simulate_remote_track_published(&whip_audio, "TR_whip", 14)
                .decision,
            SubscriptionDecision::Subscribe
        );

        // TrackSubscribed gating prevents race double audio from unsplit human or other mix tracks.
        let sub_bob = transport.simulate_remote_track_subscribed(&unsplit_bob, "TR_bob", 15);
        assert_eq!(sub_bob.decision, SubscriptionDecision::Unsubscribe);
        assert!(transport.subscribed_direct_tracks().is_empty());

        let sub_other = transport.simulate_remote_track_subscribed(&other_mix, "TR_mix_other", 16);
        assert_eq!(sub_other.decision, SubscriptionDecision::Unsubscribe);
        assert!(!transport.is_mix_track_subscribed());

        let sub_own = transport.simulate_remote_track_subscribed(&own_mix, "TR_mix_1", 17);
        assert_eq!(sub_own.decision, SubscriptionDecision::Subscribe);
        assert!(transport.is_mix_track_subscribed());
    }

    #[test]
    fn audio_mix_hides_mixer_and_preserves_sfu_active_speakers_without_raw_tracks() {
        let mut transport = MockVoiceTransport::new();
        transport.connect(&sample_token()).expect("connect");
        transport
            .configure_audio_mix(AudioMixSessionConfig {
                token_config: TokenAudioMixConfig {
                    mode: DownlinkAudioMode::Mixed,
                    reason: AudioMixReason::Default,
                    mixer_identity: DEFAULT_MIXER_IDENTITY.to_string(),
                    mix_track_name: mix_track_name_for("alice"),
                    sample_rate_hz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
                    channels: DEFAULT_AUDIO_MIX_CHANNELS,
                },
                e2ee_active: false,
                has_e2ee_key: false,
                own_identity: Some("alice".to_string()),
                server_audio_mix_supported: Some(true),
                speakers: BTreeMap::new(),
            })
            .expect("configure mixed");

        // Hidden mixer (exact or whitespace/case variant) never enters participants().
        transport.simulate_participant_connected(
            ParticipantState {
                identity: "mumbo-mixer".to_string(),
                display_name: "Mixer".to_string(),
                is_speaking: true,
                is_muted: false,
                is_deafened: false,
                is_local: false,
            },
            10,
        );
        transport.simulate_participant_connected(
            ParticipantState {
                identity: " MUMBO-MIXER ".to_string(),
                display_name: "Mixer".to_string(),
                is_speaking: false,
                is_muted: false,
                is_deafened: false,
                is_local: false,
            },
            12,
        );
        assert_eq!(transport.participants().len(), 1);
        assert_eq!(transport.participants()[0].identity, "alice");

        transport.simulate_participant_connected(
            ParticipantState {
                identity: "bob".to_string(),
                display_name: "Bob".to_string(),
                is_speaking: false,
                is_muted: false,
                is_deafened: false,
                is_local: false,
            },
            20,
        );
        assert_eq!(transport.participants().len(), 2);
        assert!(transport.subscribed_direct_tracks().is_empty());

        // Decoded mix track PCM never attributes speaking to any participant.
        transport.simulate_mix_track_audio_level(0.95);
        assert!(transport.mix_track_last_level() > 0.9);
        assert!(transport.participants().iter().all(|p| !p.is_speaking));

        // SFU ActiveSpeakersChanged lights up bob even with zero raw mic tracks subscribed.
        transport.simulate_active_speakers_changed(&[
            ("bob", 0.72),
            ("mumbo-mixer", 0.99),
            ("alice", 0.85),
        ]);
        let bob = transport
            .participants()
            .iter()
            .find(|p| p.identity == "bob")
            .unwrap();
        let alice = transport
            .participants()
            .iter()
            .find(|p| p.identity == "alice")
            .unwrap();
        assert!(bob.is_speaking);
        assert!(!alice.is_speaking);

        // Clearing active speakers turns bob off cleanly.
        transport.simulate_active_speakers_changed(&[]);
        assert!(
            !transport
                .participants()
                .iter()
                .find(|p| p.identity == "bob")
                .unwrap()
                .is_speaking
        );
    }

    #[test]
    fn audio_mix_distinguishes_local_unsubscribe_from_remote_unpublish_with_sid() {
        let mut transport = MockVoiceTransport::new();
        transport.connect(&sample_token()).expect("connect");
        transport
            .configure_audio_mix(AudioMixSessionConfig {
                token_config: TokenAudioMixConfig {
                    mode: DownlinkAudioMode::Mixed,
                    reason: AudioMixReason::Default,
                    mixer_identity: DEFAULT_MIXER_IDENTITY.to_string(),
                    mix_track_name: mix_track_name_for("alice"),
                    sample_rate_hz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
                    channels: DEFAULT_AUDIO_MIX_CHANNELS,
                },
                e2ee_active: false,
                has_e2ee_key: false,
                own_identity: Some("alice".to_string()),
                server_audio_mix_supported: Some(true),
                speakers: BTreeMap::new(),
            })
            .expect("configure mixed");

        let own_mix = RemoteAudioPublication {
            participant_identity: "mumbo-mixer".to_string(),
            track_name: "mumbo-mix:alice".to_string(),
            source: RemoteAudioTrackSource::Microphone,
            is_muted: false,
        };
        transport.simulate_remote_track_published(&own_mix, "TR_mix_1", 10);
        transport.simulate_remote_track_subscribed(&own_mix, "TR_mix_1", 15);
        let _ = transport.drain_audio_mix_actions();

        // Rapid Mixed -> Direct -> Mixed: local MixTrackUnsubscribed retains published SID.
        transport
            .push_audio_mix_event_at(
                AudioMixEvent::SetMode {
                    mode: DownlinkAudioMode::Direct,
                },
                20,
            )
            .unwrap();
        let _ = transport.drain_audio_mix_actions();
        transport.simulate_mix_track_unsubscribed(Some("TR_mix_1".to_string()), 25);
        let _ = transport.drain_audio_mix_actions();

        transport
            .push_audio_mix_event_at(
                AudioMixEvent::SetMode {
                    mode: DownlinkAudioMode::Mixed,
                },
                30,
            )
            .unwrap();
        let back_actions = transport.drain_audio_mix_actions();
        assert!(back_actions
            .iter()
            .any(|a| matches!(a, AudioMixAction::SubscribeMix)));

        // Replacement track TR_mix_2 arrives; stale unpublish/unsubscribe for TR_mix_1 must be ignored.
        transport.simulate_remote_track_published(&own_mix, "TR_mix_2", 35);
        transport.simulate_remote_track_subscribed(&own_mix, "TR_mix_2", 40);
        transport
            .push_audio_mix_event_at(
                AudioMixEvent::PreferencesAcked {
                    applied_revision: 2,
                },
                45,
            )
            .unwrap();
        assert_eq!(
            transport.audio_mix_status().effective_mode,
            DownlinkAudioMode::Mixed
        );
        assert!(transport.is_mix_track_subscribed());

        transport.simulate_mix_track_unsubscribed(Some("TR_mix_1".to_string()), 50);
        transport.simulate_mix_track_unpublished(Some("TR_mix_1".to_string()), 55);
        assert!(
            transport.is_mix_track_subscribed(),
            "stale SID must never clear a healthy replacement mix track"
        );
        assert_eq!(
            transport.audio_mix_status().effective_mode,
            DownlinkAudioMode::Mixed
        );
    }
}
