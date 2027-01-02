//! Feature-gated LiveKit Rust SDK adapter for `mumbo-voice`.
//!
//! This module is only compiled when `--features livekit` is enabled, keeping
//! default CI builds free of WebRTC and native audio dependencies.
//!
//! ## Event Mapping (`livekit::RoomEvent` -> `mumbo-voice`)
//!
//! - `RoomEvent::ParticipantConnected` / `RoomEvent::ParticipantDisconnected`
//!   -> add/remove entries in [`ParticipantState`] roster.
//! - `RoomEvent::ActiveSpeakersChanged`
//!   -> update `ParticipantState::is_speaking` and `ParticipantState::audio_level`.
//! - `RoomEvent::TrackMuted` / `RoomEvent::TrackUnmuted` (audio tracks only)
//!   -> update `ParticipantState::is_muted`.
//! - `RoomEvent::TrackSubscribed` / `RoomEvent::TrackUnsubscribed` (remote audio tracks)
//!   -> lazily enable platform speaker playout (`PlatformAudio`), start/stop a
//!      bounded per-track `NativeAudioStream` task, and honor deafen gating.
//! - `RoomEvent::ParticipantDisconnected` / `RoomEvent::Disconnected`
//!   -> cancel and drop affected per-track remote audio playback tasks and clear state.
//! - `RoomEvent::Reconnecting`
//!   -> transition [`VoiceConnectionState`] to `Reconnecting { attempt, delay_ms }`
//!      using [`ReconnectPolicy::delay_for_attempt`].
//! - `RoomEvent::Reconnected`
//!   -> transition [`VoiceConnectionState`] back to `Connected`.
//! - Fast channel switch (`VoiceTransport::fast_switch_channel`)
//!   -> invoke `local_participant().perform_rpc(...)` with method
//!      [`LiveKitAdapterConfig::fast_switch_rpc_method`].
//!
//! ## Audio Device Lifecycle
//!
//! `PlatformAudio` is **never** initialized on cold start, handle creation, or
//! before a room connection succeeds. Playout is acquired lazily when a remote
//! audio track is subscribed (so WebRTC switches its `AdmProxy` from synthetic
//! mode to the OS playout device: WASAPI on Windows, PulseAudio/ALSA on Linux,
//! CoreAudio on macOS). Microphone capture (`start_recording`) is started lazily
//! only when transmitting is enabled inside a connected room.

use std::collections::{HashMap, HashSet};
use std::future::poll_fn;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use livekit::e2ee::key_provider::{KeyDerivationAlgorithm, KeyProvider, KeyProviderOptions};
use livekit::e2ee::{E2eeOptions, EncryptionType};
use livekit::id::ParticipantIdentity;
use livekit::options::AudioEncoding;
use livekit::prelude::{
    AudioProcessingOptions, LocalAudioTrack, LocalTrack, LocalTrackPublication, Participant,
    PerformRpcData, PlatformAudio, RemoteAudioTrack, RemoteTrack, Room, RoomEvent, RoomOptions,
    RpcError, RpcInvocationData, RtcAudioSource, TrackKind, TrackPublishOptions, TrackSource,
};
use livekit::rtc_engine::SessionStats;
use livekit::webrtc::audio_stream::native::{NativeAudioStream, NativeAudioStreamOptions};
use livekit::webrtc::stats::{IceCandidatePairState, RtcStats};
use serde::{Deserialize, Serialize};
use tokio::runtime::{Handle, Runtime};
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;
use tokio_stream::Stream;
use webrtc_sys::capture_post_processor::ffi::set_noise_suppression as set_webrtc_noise_suppression;

use crate::audio_mix::{
    is_mixer_identity, AudioMixAction, AudioMixCoordinator, AudioMixEvent, AudioMixSessionConfig,
    AudioMixStatus, AudioMixSubscriptionRouter, DownlinkAudioMode, RemoteAudioPublication,
    RemoteAudioTrackSource, SubscriptionDecision, DEFAULT_MIXER_IDENTITY,
};
use crate::channel_switch::{
    is_same_server_origin, sanitize_switch_error, ChannelSwitchCoordinator, ChannelSwitchPhase,
    ChannelSwitchTransitionSnapshot,
};
use crate::live_capture::{self, NoiseSuppressionControl, NoiseSuppressionStatus};
use crate::uplink::{Report, SpeechUplink};
use crate::video_stage::livekit_runtime::LiveKitVideoStageRuntime;
use crate::video_stage::{
    apply_pcm_i16_gain, FrameCopyResult, LiveTracksSnapshot, ScreenSharePublishConfig,
    VideoStageController, VideoStageError,
};
use crate::{
    aggregate_audio_qos_sample, channel_switch_rpc_error_code, clamp_loopback_gain,
    compute_audio_qos_stats, format_audio_device_error, format_audio_device_not_found_error,
    is_wasapi_endpoint_pinned, local_meter_dbfs, match_audio_device_index,
    normalize_audio_device_id, resolve_active_aec_mode, resolve_local_speaking,
    sanitize_audio_level, sanitize_stream_room_error, should_teardown_stream_room_on_switch,
    stream_room_state_label, validate_server_loopback_params, validate_stream_room_join_params,
    zeroize_bytes, zeroize_string, ActiveAecMode, AtomicAudioMeter, AudioDeviceInfo,
    AudioDeviceKind, AudioDeviceList, AudioProfile, AudioPublishParams, AudioQoSStats, AudioRole,
    AudioRoleStatus, AudioRtpStatRecord, AudioTransmitGate, ChannelSwitchAck, ChannelSwitchInbox,
    ChannelSwitchValidator, E2eeConfig, E2eeKeyDerivation, E2eeKeyInputMode, E2eeKeyStatus,
    E2eeSessionController, LocalMicPreviewController, LocalSpeakingInputs, LockFreeSpscRingBuffer,
    LoopbackMode, LoopbackState, LoopbackTelemetry, ParticipantState, ReconnectPolicy,
    RtcStatsSample, ServerLoopbackParams, StreamRoomJoinParams, StreamRoomStatusSnapshot,
    VadConfig, VoiceConnectionState, VoiceError, VoiceJoinParams, VoiceMediaOptions,
    VoiceTransport, ZeroizeStringGuard, CHANNEL_SWITCH_RPC_METHOD, E2EE_MAX_KEY_RING_SIZE,
    LOOPBACK_DEFAULT_GAIN, MAX_OPUS_BITRATE_BPS, MIN_OPUS_BITRATE_BPS,
};

fn meter_now_ms(origin: Instant) -> u64 {
    (Instant::now().saturating_duration_since(origin).as_millis() as u64).max(1)
}

const QOS_POLL_INTERVAL: Duration = Duration::from_secs(2);
/// Longest time WebRTC suppression takes to cover for RNNoise after a fallback.
const NOISE_SUPPRESSION_SYNC_INTERVAL: Duration = Duration::from_millis(100);
/// Periodic timer interval driving audio-mix grace / ACK / return-to-mixed timers.
const AUDIO_MIX_TICK_INTERVAL: Duration = Duration::from_millis(250);
/// Internal participant key used for the server-side mix track inside
/// `RemoteAudioRegistry` so deafen gating and playout work while decoded mix
/// PCM never matches any real `ParticipantState` identity for speaking metering.
const MIX_TRACK_INTERNAL_PARTICIPANT_KEY: &str = "\0mumbo-mix-bus";

struct AudioMixRuntime {
    coordinator: AudioMixCoordinator,
    pending_actions: Vec<AudioMixAction>,
    origin: Instant,
}

impl AudioMixRuntime {
    fn new() -> Self {
        Self {
            coordinator: AudioMixCoordinator::default(),
            pending_actions: Vec::new(),
            origin: Instant::now(),
        }
    }

    fn now_ms(&self) -> u64 {
        self.origin.elapsed().as_millis() as u64
    }

    fn reset(&mut self, own_identity: &str) {
        self.coordinator = AudioMixCoordinator::new(own_identity);
        self.pending_actions.clear();
    }

    fn is_hidden_mixer(&self, identity: &str) -> bool {
        is_mixer_identity(identity, self.coordinator.mixer_identity())
            || is_mixer_identity(identity, DEFAULT_MIXER_IDENTITY)
    }

    fn handle_event(&mut self, event: AudioMixEvent, now_ms: u64) -> Vec<AudioMixAction> {
        let actions = self.coordinator.handle_event(event, now_ms);
        self.pending_actions.extend(actions.iter().cloned());
        actions
    }

    fn drain_actions(&mut self) -> Vec<AudioMixAction> {
        std::mem::take(&mut self.pending_actions)
    }
}

fn map_livekit_audio_source(source: TrackSource) -> RemoteAudioTrackSource {
    match source {
        TrackSource::Microphone => RemoteAudioTrackSource::Microphone,
        TrackSource::ScreenshareAudio => RemoteAudioTrackSource::ScreenShareAudio,
        TrackSource::Unknown => RemoteAudioTrackSource::UnknownWhip,
        _ => RemoteAudioTrackSource::Other,
    }
}

fn should_accept_remote_audio_subscription(
    router: &AudioMixSubscriptionRouter,
    publication: &RemoteAudioPublication,
) -> bool {
    router.decide(publication).decision == SubscriptionDecision::Subscribe
}

fn apply_audio_mix_room_actions(
    room: &Room,
    router: &AudioMixSubscriptionRouter,
    actions: &[AudioMixAction],
) {
    if actions.is_empty() {
        return;
    }
    let expected_mix = router.expected_mix_track_name();
    for action in actions {
        match action {
            AudioMixAction::SubscribeMix => {
                if expected_mix.is_empty() {
                    continue;
                }
                for (_, remote) in room.remote_participants() {
                    let remote_id = remote.identity().0;
                    if !(is_mixer_identity(&remote_id, &router.mixer_identity)
                        || is_mixer_identity(&remote_id, DEFAULT_MIXER_IDENTITY))
                    {
                        continue;
                    }
                    for (_, pub_track) in remote.track_publications() {
                        if pub_track.kind() == TrackKind::Audio
                            && pub_track.name() == expected_mix
                            && !pub_track.is_desired()
                        {
                            pub_track.set_subscribed(true);
                        }
                    }
                }
            }
            AudioMixAction::UnsubscribeMix => {
                for (_, remote) in room.remote_participants() {
                    let remote_id = remote.identity().0;
                    if !(is_mixer_identity(&remote_id, &router.mixer_identity)
                        || is_mixer_identity(&remote_id, DEFAULT_MIXER_IDENTITY))
                    {
                        continue;
                    }
                    for (_, pub_track) in remote.track_publications() {
                        if pub_track.kind() == TrackKind::Audio
                            && (pub_track.is_subscribed() || pub_track.is_desired())
                        {
                            pub_track.set_subscribed(false);
                        }
                    }
                }
            }
            AudioMixAction::SubscribeDirect { identity } => {
                for (_, remote) in room.remote_participants() {
                    if remote.identity().0 != *identity {
                        continue;
                    }
                    for (_, pub_track) in remote.track_publications() {
                        if pub_track.kind() == TrackKind::Audio
                            && pub_track.source() == TrackSource::Microphone
                            && !pub_track.is_desired()
                        {
                            pub_track.set_subscribed(true);
                        }
                    }
                }
            }
            AudioMixAction::UnsubscribeDirect { identity } => {
                for (_, remote) in room.remote_participants() {
                    if remote.identity().0 != *identity {
                        continue;
                    }
                    for (_, pub_track) in remote.track_publications() {
                        if pub_track.kind() == TrackKind::Audio
                            && pub_track.source() == TrackSource::Microphone
                            && (pub_track.is_subscribed() || pub_track.is_desired())
                        {
                            pub_track.set_subscribed(false);
                        }
                    }
                }
            }
            AudioMixAction::PushPreferences { .. }
            | AudioMixAction::ApplyLocalGain { .. }
            | AudioMixAction::FallbackToDirect { .. }
            | AudioMixAction::ReturnToMixed => {}
        }
    }
}

// The per-track stats include RTCP feedback from the receiver of our audio.
// Room-level QoS also includes subscriptions and must not drive this decision.
fn microphone_report(stats: &[RtcStats]) -> Option<Report> {
    let out = stats.iter().find_map(|stat| match stat {
        RtcStats::OutboundRtp(o)
            if o.stream.kind == "audio"
                && !o.rtc.id.is_empty()
                && !o.outbound.remote_id.is_empty() =>
        {
            Some(o)
        }
        _ => None,
    })?;
    stats.iter().find_map(|stat| {
        let RtcStats::RemoteInboundRtp(remote) = stat else {
            return None;
        };
        let feedback = &remote.remote_inbound;
        let age = out.rtc.timestamp.checked_sub(remote.rtc.timestamp)?;
        (remote.stream.kind == "audio"
            && remote.rtc.id == out.outbound.remote_id
            && feedback.local_id == out.rtc.id
            && feedback.round_trip_time_measurements > 0
            && (0..=15_000_000).contains(&age))
        .then_some(Report {
            ssrc: out.stream.ssrc,
            timestamp_us: remote.rtc.timestamp,
            sent: out.sent.packets_sent,
            loss: feedback.fraction_lost,
            rtt: feedback.round_trip_time,
        })
    })
}

/// Configuration for [`LiveKitVoiceAdapter`] and `livekit::Room` connections.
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
            auto_subscribe: false,
            dynacast: false,
            fast_switch_rpc_method: CHANNEL_SWITCH_RPC_METHOD.to_string(),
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

/// Applies Mumbo [`VoiceMediaOptions`] (`force_relay` and `auto_reconnect`) onto
/// a LiveKit [`RoomOptions`] instance.
pub fn apply_media_options_to_room_options(
    room_options: &mut RoomOptions,
    options: &VoiceMediaOptions,
) {
    room_options.join_retries = if options.auto_reconnect { 3 } else { 0 };
    if options.force_relay {
        // Use LiveKit's re-exported `IceTransportsType` via `rtc_config`.
        room_options.rtc_config.ice_transport_type =
            livekit::webrtc::peer_connection_factory::IceTransportsType::Relay;
    } else {
        room_options.rtc_config.ice_transport_type =
            livekit::webrtc::peer_connection_factory::IceTransportsType::All;
    }
}

/// Maps Mumbo [`AudioPublishParams`] into LiveKit [`TrackPublishOptions`].
///
/// Note: `livekit` Rust SDK v0.15 `TrackPublishOptions` has no explicit `stereo`
/// field (matching LiveKit Swift SDK v2); stereo transmission relies on dual-
/// channel capture and Opus SDP (`stereo=1` / `sprop-stereo=1`) negotiation.
pub fn audio_publish_options_from_profile(params: &AudioPublishParams) -> TrackPublishOptions {
    TrackPublishOptions {
        audio_encoding: Some(AudioEncoding {
            max_bitrate: params
                .max_bitrate_bps
                .clamp(MIN_OPUS_BITRATE_BPS, MAX_OPUS_BITRATE_BPS),
        }),
        dtx: params.dtx,
        red: params.red,
        source: TrackSource::Microphone,
        ..TrackPublishOptions::default()
    }
}

/// Maps Mumbo [`E2eeKeyDerivation`] onto LiveKit's [`KeyDerivationAlgorithm`].
pub fn map_key_derivation_algorithm(kdf: E2eeKeyDerivation) -> KeyDerivationAlgorithm {
    match kdf {
        E2eeKeyDerivation::Pbkdf2 => KeyDerivationAlgorithm::PBKDF2,
        E2eeKeyDerivation::Hkdf => KeyDerivationAlgorithm::HKDF,
    }
}

/// Builds LiveKit [`KeyProviderOptions`] from a validated [`E2eeConfig`],
/// guaranteeing cross-platform alignment of `ratchetSalt`, `ratchetWindowSize`,
/// `keyRingSize`, `failureTolerance`, and `keyDerivationAlgorithm` with Apple.
pub fn build_livekit_key_provider_options(
    config: &E2eeConfig,
) -> Result<KeyProviderOptions, VoiceError> {
    config.validate()?;
    Ok(KeyProviderOptions {
        ratchet_window_size: config.ratchet_window_size,
        ratchet_salt: config.ratchet_salt.as_bytes().to_vec(),
        failure_tolerance: config.failure_tolerance,
        key_ring_size: config.key_ring_size,
        key_derivation_algorithm: map_key_derivation_algorithm(config.key_derivation),
    })
}

/// Builds a LiveKit [`KeyProvider`] from a validated [`E2eeConfig`] and loaded
/// key material. Fails closed if `config` is invalid or required key material is missing.
pub fn build_livekit_key_provider(
    config: &E2eeConfig,
    e2ee: &E2eeSessionController,
) -> Result<KeyProvider, VoiceError> {
    let options = build_livekit_key_provider_options(config)?;

    if config.shared_key_mode {
        let material = e2ee.shared_key().ok_or_else(|| {
            VoiceError::Unsupported(
                "E2EE is enabled in shared-key mode but no key material is loaded".to_string(),
            )
        })?;
        if material.input_mode().key_derivation() != config.key_derivation {
            return Err(VoiceError::Unsupported(format!(
                "E2EE shared key KDF mismatch: {:?} vs required {:?}",
                material.input_mode().key_derivation(),
                config.key_derivation
            )));
        }
        if material.input_mode() == E2eeKeyInputMode::RawBytes
            && material.byte_len() < config.key_size_bytes
        {
            return Err(VoiceError::Unsupported(format!(
                "E2EE shared raw key length {} is shorter than required {} bytes",
                material.byte_len(),
                config.key_size_bytes
            )));
        }
        let mut initial_bytes = material.copy_bytes().ok_or_else(|| {
            VoiceError::Unsupported("E2EE shared key material has been zeroized".to_string())
        })?;
        let provider = KeyProvider::with_shared_key(options, initial_bytes.clone());
        let idx = material.key_index();
        if idx != 0 {
            let ok = provider.set_shared_key(initial_bytes.clone(), idx);
            zeroize_bytes(&mut initial_bytes);
            if !ok {
                return Err(VoiceError::Unsupported(format!(
                    "failed to install shared E2EE key at index {idx}"
                )));
            }
        } else {
            zeroize_bytes(&mut initial_bytes);
        }
        Ok(provider)
    } else {
        let participant_ids = e2ee.participant_ids();
        if participant_ids.is_empty() {
            return Err(VoiceError::Unsupported(
                "E2EE is enabled in per-participant mode but no participant keys are loaded"
                    .to_string(),
            ));
        }
        let provider = KeyProvider::new(options);
        let mut installed = 0usize;
        for pid in participant_ids {
            if let Some(material) = e2ee.participant_key(&pid) {
                if material.input_mode().key_derivation() != config.key_derivation {
                    return Err(VoiceError::Unsupported(format!(
                        "E2EE participant key KDF mismatch for {pid}: {:?} vs required {:?}",
                        material.input_mode().key_derivation(),
                        config.key_derivation
                    )));
                }
                if material.input_mode() == E2eeKeyInputMode::RawBytes
                    && material.byte_len() < config.key_size_bytes
                {
                    return Err(VoiceError::Unsupported(format!(
                        "E2EE participant raw key for {pid} length {} is shorter than required {} bytes",
                        material.byte_len(),
                        config.key_size_bytes
                    )));
                }
                if let Some(mut key_bytes) = material.copy_bytes() {
                    let identity = ParticipantIdentity::from(pid);
                    let ok = provider.set_key(&identity, material.key_index(), key_bytes.clone());
                    zeroize_bytes(&mut key_bytes);
                    if !ok {
                        return Err(VoiceError::Unsupported(format!(
                            "failed to install E2EE key at index {}",
                            material.key_index()
                        )));
                    }
                    installed += 1;
                }
            }
        }
        if installed == 0 {
            return Err(VoiceError::Unsupported(
                "E2EE participant key material is empty or zeroized".to_string(),
            ));
        }
        Ok(provider)
    }
}

/// Overwrites all configured key slots inside a LiveKit [`KeyProvider`] with zeroes.
fn zeroize_livekit_key_provider(
    provider: &KeyProvider,
    config: &E2eeConfig,
    participant_ids: &[String],
) {
    let ring_size = config.key_ring_size.clamp(1, E2EE_MAX_KEY_RING_SIZE);
    let key_len = config.key_size_bytes.max(1);
    let mut zeros = vec![0u8; key_len];
    if config.shared_key_mode {
        for index in 0..ring_size {
            let _ = provider.set_shared_key(zeros.clone(), index);
        }
    } else {
        for pid in participant_ids {
            let identity = ParticipantIdentity::from(pid.clone());
            for index in 0..ring_size {
                let _ = provider.set_key(&identity, index, zeros.clone());
            }
        }
    }
    zeroize_bytes(&mut zeros);
}

/// Extracts sanitized audio RTP/RTT counters from LiveKit `SessionStats` and
/// optional track-level `RTCStats`. Deduplicates non-empty `rtc.id` entries via
/// [`aggregate_audio_qos_sample`] and never reads IP or candidate addresses.
pub fn extract_audio_qos_sample(
    session_stats: &SessionStats,
    track_stats: &[RtcStats],
) -> RtcStatsSample {
    let records = session_stats
        .subscriber_stats
        .iter()
        .chain(session_stats.publisher_stats.iter())
        .chain(track_stats.iter())
        .filter_map(|stat| match stat {
            RtcStats::InboundRtp(inbound) if inbound.stream.kind == "audio" => {
                Some(AudioRtpStatRecord::InboundAudio {
                    id: inbound.rtc.id.as_str(),
                    bytes_received: inbound.inbound.bytes_received,
                    packets_received: inbound.received.packets_received,
                    packets_lost: inbound.received.packets_lost,
                    jitter_secs: inbound.received.jitter,
                    frames_dropped: inbound.inbound.frames_dropped,
                })
            }
            RtcStats::OutboundRtp(outbound) if outbound.stream.kind == "audio" => {
                Some(AudioRtpStatRecord::OutboundAudio {
                    id: outbound.rtc.id.as_str(),
                    bytes_sent: outbound.sent.bytes_sent,
                })
            }
            RtcStats::RemoteInboundRtp(remote_in) if remote_in.stream.kind == "audio" => {
                Some(AudioRtpStatRecord::RemoteInboundAudio {
                    id: remote_in.rtc.id.as_str(),
                    round_trip_time_secs: remote_in.remote_inbound.round_trip_time,
                })
            }
            RtcStats::CandidatePair(pair)
                if pair.candidate_pair.nominated
                    || pair.candidate_pair.state == Some(IceCandidatePairState::Succeeded) =>
            {
                Some(AudioRtpStatRecord::CandidatePairRtt {
                    id: pair.rtc.id.as_str(),
                    current_round_trip_time_secs: pair.candidate_pair.current_round_trip_time,
                })
            }
            // Deliberately ignore LocalCandidate / RemoteCandidate / IP addresses.
            _ => None,
        });
    aggregate_audio_qos_sample(records)
}

fn current_unix_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// Validates and handles an inbound `mumbo.channel.switch` LiveKit RPC call.
/// Returns a custom [`RpcError`] (codes `4001..=4010`, outside reserved `1001..=1999`)
/// on rejection so errors are never collapsed to `1500`.
fn handle_inbound_channel_switch_rpc(
    shared: &Arc<Mutex<SharedRoomState>>,
    caller_identity: &str,
    rpc_request_id: &str,
    payload: &str,
    now_unix_ms: i64,
) -> Result<String, RpcError> {
    let mut state = shared
        .lock()
        .map_err(|_| RpcError::new(4099, "Internal voice state error".to_string(), None))?;

    let (active_room, active_url, local_identity) = match &state.active_join {
        Some(join) => (
            join.room_name.clone(),
            Some(join.url.clone()),
            if join.identity.is_empty() {
                None
            } else {
                Some(join.identity.clone())
            },
        ),
        None => {
            let ack = ChannelSwitchAck {
                accepted: false,
                request_id: rpc_request_id.to_string(),
                target_channel_id: None,
                target_room_name: None,
                error_code: Some("not_connected".to_string()),
                message: Some("Channel switch RPC received while disconnected".to_string()),
            };
            return Err(RpcError::new(
                4011,
                "Channel switch RPC received while disconnected".to_string(),
                serde_json::to_string(&ack).ok(),
            ));
        }
    };

    let remote_identities: HashSet<String> = state
        .participants
        .iter()
        .map(|p| p.identity.clone())
        .filter(|id| local_identity.as_deref() != Some(id.as_str()))
        .collect();

    match state.channel_switch_validator.validate_rpc(
        payload,
        caller_identity,
        rpc_request_id,
        &active_room,
        active_url.as_deref(),
        local_identity.as_deref(),
        &remote_identities,
        now_unix_ms,
    ) {
        Ok(cmd) => {
            let ack = ChannelSwitchAck::accepted(&cmd);
            state.channel_switch_inbox.push(cmd);
            serde_json::to_string(&ack).map_err(|_| {
                RpcError::new(
                    4098,
                    "Failed to serialize channel switch acknowledgement".to_string(),
                    None,
                )
            })
        }
        Err(err) => {
            let code = channel_switch_rpc_error_code(&err);
            let message = err.to_string();
            let ack = ChannelSwitchAck::rejected(rpc_request_id, &err);
            Err(RpcError::new(
                code,
                message,
                serde_json::to_string(&ack).ok(),
            ))
        }
    }
}

struct SharedRoomState {
    reconnect_policy: ReconnectPolicy,
    reconnect_attempt: u32,
    state: VoiceConnectionState,
    active_join: Option<VoiceJoinParams>,
    options: VoiceMediaOptions,
    participants: Vec<ParticipantState>,
    server_speakers: HashMap<String, (bool, f32)>,
    meter_origin: Instant,
    qos: Option<AudioQoSStats>,
    uplink: SpeechUplink,
    feedback_epoch: u64,
    refresh_on_resume: bool,
    transmitting: bool,
    recording_active: bool,
    selected_input_device_id: Option<String>,
    selected_output_device_id: Option<String>,
    audio_role_applied_pre_adm: bool,
    linux_pre_adm_env: Option<LinuxPreAdmEnvObservation>,
    windows_endpoint_pinned: bool,
    platform_audio_initialized: bool,
    hardware_aec_available: bool,
    active_aec_mode: ActiveAecMode,
    last_audio_error: Option<String>,
    input_gate: AudioTransmitGate,
    input_gate_processed: bool,
    loopback_active: bool,
    stream_split: bool,
    e2ee: E2eeSessionController,
    channel_switch_validator: ChannelSwitchValidator,
    channel_switch_inbox: ChannelSwitchInbox,
}

impl SharedRoomState {
    fn new(reconnect_policy: ReconnectPolicy) -> Self {
        Self {
            reconnect_policy,
            reconnect_attempt: 0,
            state: VoiceConnectionState::Disconnected,
            active_join: None,
            options: VoiceMediaOptions::default(),
            participants: Vec::new(),
            server_speakers: HashMap::new(),
            meter_origin: Instant::now(),
            qos: None,
            uplink: SpeechUplink::default(),
            feedback_epoch: 0,
            refresh_on_resume: false,
            transmitting: false,
            recording_active: false,
            selected_input_device_id: None,
            selected_output_device_id: None,
            audio_role_applied_pre_adm: false,
            linux_pre_adm_env: None,
            windows_endpoint_pinned: false,
            platform_audio_initialized: false,
            hardware_aec_available: false,
            active_aec_mode: ActiveAecMode::None,
            last_audio_error: None,
            input_gate: AudioTransmitGate::new(VadConfig::default()),
            input_gate_processed: false,
            loopback_active: false,
            stream_split: false,
            e2ee: E2eeSessionController::new(),
            channel_switch_validator: ChannelSwitchValidator::default(),
            channel_switch_inbox: ChannelSwitchInbox::default(),
        }
    }

    fn upsert_participant(&mut self, participant: ParticipantState) {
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

    fn remove_participant(&mut self, identity: &str) {
        self.participants.retain(|p| p.identity != identity);
        self.server_speakers.remove(identity);
    }

    fn sync_local_participant(&mut self) {
        let Some(join) = &self.active_join else {
            return;
        };
        let connected = matches!(self.state, VoiceConnectionState::Connected);
        let local_speaking = resolve_local_speaking(LocalSpeakingInputs {
            connected,
            is_muted: self.options.muted,
            is_deafened: self.options.deafened,
            transmitting: self.transmitting,
            loopback_active: self.loopback_active,
            transmit_mode: self.input_gate.mode(),
            ptt_active: self.input_gate.is_ptt_active(),
            processor_active: self.input_gate_processed,
            gate_open: self.input_gate_processed && self.input_gate.is_gate_open(),
        });
        if let Some(local) = self
            .participants
            .iter_mut()
            .find(|p| p.identity == join.identity)
        {
            local.is_muted = self.options.muted;
            local.is_deafened = self.options.deafened;
            local.is_speaking = local_speaking;
            if !local_speaking
                || self.options.muted
                || self.options.deafened
                || !self.transmitting
                || self.loopback_active
            {
                local.audio_level = 0.0;
            }
        }
    }

    fn reset_feedback(&mut self) {
        self.feedback_epoch = self.feedback_epoch.wrapping_add(1);
        self.uplink.reset_feedback();
    }

    fn reset_uplink(&mut self) {
        self.feedback_epoch = self.feedback_epoch.wrapping_add(1);
        self.uplink = SpeechUplink::default();
        self.refresh_on_resume = false;
    }

    fn prepare_same_server_uplink(&mut self, identity: &str, options: &VoiceMediaOptions) {
        if self
            .active_join
            .as_ref()
            .is_some_and(|j| j.identity == identity)
            && SpeechUplink::eligible(options)
        {
            self.reset_feedback();
            self.refresh_on_resume = false;
        } else {
            self.reset_uplink();
        }
    }

    // Consume once on the first authorized transmit after a deliberate mute.
    // Ordinary PTT/VAD transitions keep the existing publication warm.
    fn take_resume_bitrate(&mut self, now: Instant) -> Option<u64> {
        std::mem::take(&mut self.refresh_on_resume).then(|| {
            self.uplink
                .publish_params(&self.options, now)
                .max_bitrate_bps
        })
    }

    fn observe_microphone(&mut self, epoch: u64, report: Option<Report>, now: Instant) {
        if self.feedback_epoch != epoch {
            return;
        }
        if matches!(self.state, VoiceConnectionState::Connected)
            && self.transmitting
            && !self.loopback_active
            && !self.options.muted
            && !self.options.deafened
        {
            self.uplink.observe(&self.options, report, now);
        } else {
            self.uplink.reset_feedback();
        }
    }

    fn apply_reconnecting(&mut self, attempt: u32, jitter_sample: f64) -> Option<Duration> {
        self.reset_uplink();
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

    fn refresh_active_aec_mode(&mut self) {
        if !self.platform_audio_initialized {
            self.active_aec_mode = ActiveAecMode::None;
            return;
        }
        let effective_aec = self.options.effective_voice_processing().0;
        self.active_aec_mode = resolve_active_aec_mode(effective_aec, self.hardware_aec_available);
    }

    fn clear_platform_audio_state(&mut self) {
        self.platform_audio_initialized = false;
        self.hardware_aec_available = false;
        self.active_aec_mode = ActiveAecMode::None;
    }

    fn clear_session(&mut self) {
        self.reset_uplink();
        self.reconnect_attempt = 0;
        self.state = VoiceConnectionState::Disconnected;
        if let Some(mut join) = self.active_join.take() {
            zeroize_string(&mut join.token);
        }
        self.participants.clear();
        self.server_speakers.clear();
        self.qos = None;
        self.transmitting = false;
        self.recording_active = false;
        self.clear_platform_audio_state();
        self.input_gate.reset_session();
        self.input_gate_processed = false;
        self.loopback_active = false;
        self.stream_split = false;
        self.options.e2ee_enabled = false;
        self.options.e2ee_mode = "none".to_string();
        self.options.e2ee_config = None;
        self.e2ee.clear_and_zeroize();
        self.channel_switch_validator.reset();
        self.channel_switch_inbox.clear();
    }
}

const REMOTE_AUDIO_SAMPLE_RATE_HZ: i32 = 48_000;
const REMOTE_AUDIO_CHANNELS: i32 = 1;
const REMOTE_AUDIO_QUEUE_FRAMES: usize = 16;

/// Control handle for a subscribed remote audio track, abstracted for offline testing.
trait RemoteAudioTrackControl: Send + Sync {
    fn set_enabled(&self, enabled: bool);
}

impl RemoteAudioTrackControl for RemoteAudioTrack {
    fn set_enabled(&self, enabled: bool) {
        if enabled {
            self.enable();
        } else {
            self.disable();
        }
    }
}

struct RemoteAudioEntry {
    participant_identity: String,
    track: Arc<dyn RemoteAudioTrackControl>,
    meter: Arc<AtomicAudioMeter>,
    cancel_tx: watch::Sender<bool>,
    task: JoinHandle<()>,
}

impl RemoteAudioEntry {
    fn stop(self, disable_track: bool) {
        self.meter.reset();
        if disable_track {
            self.track.set_enabled(false);
        }
        let _ = self.cancel_tx.send(true);
        self.task.abort();
    }
}

struct RemoteAudioRegistryInner {
    active: bool,
    entries: HashMap<String, RemoteAudioEntry>,
}

/// Manages per-track remote audio playback tasks and linearizable deafen gating.
///
/// Lock ordering (strictly acyclic, never held across `.await`):
/// - `track_enable_mu` -> `inner`
/// - `inner` never acquires `track_enable_mu`
/// - Neither lock ever acquires `SharedRoomState` or `platform_audio`
struct RemoteAudioRegistry {
    deafened: Arc<AtomicBool>,
    track_enable_mu: Mutex<()>,
    frames_processed: Arc<AtomicU64>,
    video_stage_controller: Mutex<Option<Arc<Mutex<VideoStageController>>>>,
    inner: Mutex<RemoteAudioRegistryInner>,
}

impl RemoteAudioRegistry {
    fn new() -> Self {
        Self {
            deafened: Arc::new(AtomicBool::new(false)),
            track_enable_mu: Mutex::new(()),
            frames_processed: Arc::new(AtomicU64::new(0)),
            video_stage_controller: Mutex::new(None),
            inner: Mutex::new(RemoteAudioRegistryInner {
                active: false,
                entries: HashMap::new(),
            }),
        }
    }

    fn attach_video_stage_controller(&self, controller: Arc<Mutex<VideoStageController>>) {
        if let Ok(mut slot) = self.video_stage_controller.lock() {
            *slot = Some(controller);
        }
    }

    fn is_screen_audio_hard_muted(&self, track_sid: &str) -> bool {
        self.video_stage_controller
            .lock()
            .ok()
            .and_then(|slot| slot.clone())
            .and_then(|ctrl| {
                ctrl.lock()
                    .ok()
                    .map(|c| c.is_audio_track_hard_muted(track_sid))
            })
            .unwrap_or(false)
    }

    fn screen_audio_gain(&self, track_sid: &str) -> f32 {
        self.video_stage_controller
            .lock()
            .ok()
            .and_then(|slot| slot.clone())
            .and_then(|ctrl| {
                ctrl.lock()
                    .ok()
                    .map(|c| c.screen_audio_gain_for_track(track_sid))
            })
            .unwrap_or(1.0)
    }

    fn apply_screen_audio_hard_mute(&self, track_sid: &str, hard_muted: bool) {
        let Ok(_gate) = self.track_enable_mu.lock() else {
            return;
        };
        let track = self
            .inner
            .lock()
            .ok()
            .and_then(|inner| inner.entries.get(track_sid).map(|e| Arc::clone(&e.track)));
        if let Some(track) = track {
            // Global deafened ALWAYS wins over individual screen audio volume.
            let enabled = !self.deafened.load(Ordering::Acquire) && !hard_muted;
            track.set_enabled(enabled);
        }
    }

    fn reset_for_session(&self, deafened: bool) {
        self.reset_for_session_except(deafened, None);
    }

    fn reset_for_session_except(&self, deafened: bool, excluded_sids: Option<&HashSet<String>>) {
        let (stale, kept_tracks, kept_meters) = {
            let _gate = self.track_enable_mu.lock().ok();
            self.deafened.store(deafened, Ordering::Release);
            let Ok(mut inner) = self.inner.lock() else {
                return;
            };
            inner.active = true;
            let drop_sids: Vec<String> = inner
                .entries
                .keys()
                .filter(|sid| !excluded_sids.is_some_and(|ex| ex.contains(*sid)))
                .cloned()
                .collect();
            let mut stale = Vec::with_capacity(drop_sids.len());
            for sid in drop_sids {
                if let Some(entry) = inner.entries.remove(&sid) {
                    stale.push(entry);
                }
            }
            let kept_tracks: Vec<(String, Arc<dyn RemoteAudioTrackControl>)> = inner
                .entries
                .iter()
                .map(|(sid, entry)| (sid.clone(), Arc::clone(&entry.track)))
                .collect();
            let kept_meters: Vec<Arc<AtomicAudioMeter>> = inner
                .entries
                .values()
                .map(|entry| Arc::clone(&entry.meter))
                .collect();
            (stale, kept_tracks, kept_meters)
        };
        for entry in stale {
            entry.stop(true);
        }
        if !kept_tracks.is_empty() {
            if let Ok(_gate) = self.track_enable_mu.lock() {
                if deafened {
                    for meter in &kept_meters {
                        meter.reset();
                    }
                }
                for (sid, track) in kept_tracks {
                    let enabled = !deafened && !self.is_screen_audio_hard_muted(&sid);
                    track.set_enabled(enabled);
                }
            }
        }
    }

    fn subscribe_track<F>(
        &self,
        track_sid: String,
        participant_identity: String,
        track: Arc<dyn RemoteAudioTrackControl>,
        spawn_task: F,
    ) -> bool
    where
        F: FnOnce(
            watch::Receiver<bool>,
            Arc<AtomicBool>,
            Arc<AtomicU64>,
            Arc<AtomicAudioMeter>,
        ) -> JoinHandle<()>,
    {
        let is_active = self.inner.lock().map(|inner| inner.active).unwrap_or(false);
        if !is_active {
            return false;
        }

        // Apply initial deafen + screen-audio hard-mute state before attaching/spawning the playback task.
        if let Ok(_gate) = self.track_enable_mu.lock() {
            let enabled = !self.deafened.load(Ordering::Acquire)
                && !self.is_screen_audio_hard_muted(&track_sid);
            track.set_enabled(enabled);
        }

        let meter = Arc::new(AtomicAudioMeter::new());
        let (cancel_tx, cancel_rx) = watch::channel(false);
        let task = spawn_task(
            cancel_rx,
            Arc::clone(&self.deafened),
            Arc::clone(&self.frames_processed),
            Arc::clone(&meter),
        );

        let entry = RemoteAudioEntry {
            participant_identity,
            track: Arc::clone(&track),
            meter,
            cancel_tx,
            task,
        };

        let (accepted, replaced) = match self.inner.lock() {
            Ok(mut inner) => {
                if !inner.active {
                    (false, Some(entry))
                } else {
                    (true, inner.entries.insert(track_sid.clone(), entry))
                }
            }
            Err(_) => (false, Some(entry)),
        };

        if let Some(old_or_rejected) = replaced {
            // Do not disable the underlying track when replacing a duplicate TrackSid,
            // since `old` and `new` may refer to the same WebRTC RemoteAudioTrack.
            old_or_rejected.stop(!accepted);
        }

        if !accepted {
            return false;
        }

        // Re-sync track enablement under `track_enable_mu` to linearize with any
        // concurrent `set_deafened` call that occurred during registration.
        if let Ok(_gate) = self.track_enable_mu.lock() {
            let still_present = self
                .inner
                .lock()
                .map(|inner| {
                    inner.active
                        && inner
                            .entries
                            .get(&track_sid)
                            .map(|entry| Arc::ptr_eq(&entry.track, &track))
                            .unwrap_or(false)
                })
                .unwrap_or(false);
            if still_present {
                let enabled = !self.deafened.load(Ordering::Acquire)
                    && !self.is_screen_audio_hard_muted(&track_sid);
                track.set_enabled(enabled);
            }
        }
        true
    }

    fn unsubscribe_track(&self, track_sid: &str) -> bool {
        let removed = self
            .inner
            .lock()
            .ok()
            .and_then(|mut inner| inner.entries.remove(track_sid));
        if let Some(entry) = removed {
            entry.stop(true);
            true
        } else {
            false
        }
    }

    fn remove_participant_tracks(&self, participant_identity: &str) -> usize {
        self.remove_participant_tracks_except(participant_identity, None)
    }

    fn remove_participant_tracks_except(
        &self,
        participant_identity: &str,
        excluded_sids: Option<&HashSet<String>>,
    ) -> usize {
        let removed = {
            let Ok(mut inner) = self.inner.lock() else {
                return 0;
            };
            let sids: Vec<String> = inner
                .entries
                .iter()
                .filter(|(sid, entry)| {
                    entry.participant_identity == participant_identity
                        && !excluded_sids.is_some_and(|ex| ex.contains(*sid))
                })
                .map(|(sid, _)| sid.clone())
                .collect();
            let mut entries = Vec::with_capacity(sids.len());
            for sid in sids {
                if let Some(entry) = inner.entries.remove(&sid) {
                    entries.push(entry);
                }
            }
            entries
        };
        let count = removed.len();
        for entry in removed {
            entry.stop(true);
        }
        count
    }

    fn clear_all(&self, deactivate: bool) -> usize {
        self.clear_all_except(deactivate, None)
    }

    fn clear_all_except(&self, deactivate: bool, excluded_sids: Option<&HashSet<String>>) -> usize {
        let removed = {
            let Ok(mut inner) = self.inner.lock() else {
                return 0;
            };
            if deactivate {
                inner.active = false;
            }
            let drop_sids: Vec<String> = inner
                .entries
                .keys()
                .filter(|sid| !excluded_sids.is_some_and(|ex| ex.contains(*sid)))
                .cloned()
                .collect();
            let mut entries = Vec::with_capacity(drop_sids.len());
            for sid in drop_sids {
                if let Some(entry) = inner.entries.remove(&sid) {
                    entries.push(entry);
                }
            }
            entries
        };
        let count = removed.len();
        for entry in removed {
            entry.stop(true);
        }
        count
    }

    fn set_deafened(&self, deafened: bool) {
        type TrackControlList = Vec<(String, Arc<dyn RemoteAudioTrackControl>)>;
        let Ok(_gate) = self.track_enable_mu.lock() else {
            return;
        };
        self.deafened.store(deafened, Ordering::Release);
        let (tracks, meters): (TrackControlList, Vec<Arc<AtomicAudioMeter>>) = self
            .inner
            .lock()
            .map(|inner| {
                (
                    inner
                        .entries
                        .iter()
                        .map(|(sid, e)| (sid.clone(), Arc::clone(&e.track)))
                        .collect(),
                    inner
                        .entries
                        .values()
                        .map(|e| Arc::clone(&e.meter))
                        .collect(),
                )
            })
            .unwrap_or_default();
        if deafened {
            for meter in &meters {
                meter.reset();
            }
        }
        for (sid, track) in tracks {
            let enabled = !deafened && !self.is_screen_audio_hard_muted(&sid);
            track.set_enabled(enabled);
        }
    }

    fn fused_participant_state(
        &self,
        participant_identity: &str,
        now_ms: u64,
        server_speaking: bool,
        server_level: f32,
        suppressed: bool,
    ) -> (f32, bool) {
        if suppressed {
            return (0.0, false);
        }
        let meters: Vec<Arc<AtomicAudioMeter>> = self
            .inner
            .lock()
            .map(|inner| {
                inner
                    .entries
                    .values()
                    .filter(|e| e.participant_identity == participant_identity)
                    .map(|e| Arc::clone(&e.meter))
                    .collect()
            })
            .unwrap_or_default();
        if meters.is_empty() {
            return (sanitize_audio_level(server_level), server_speaking);
        }
        let mut best_level = 0.0_f32;
        let mut any_speaking = false;
        for meter in meters {
            let (level, speaking) = meter.fused_state(now_ms, server_speaking, server_level, false);
            if level > best_level {
                best_level = level;
            }
            if speaking {
                any_speaking = true;
            }
        }
        (best_level, any_speaking)
    }

    #[cfg(test)]
    fn active_track_count(&self) -> usize {
        self.inner
            .lock()
            .map(|inner| inner.entries.len())
            .unwrap_or(0)
    }

    #[cfg(test)]
    fn frames_processed(&self) -> u64 {
        self.frames_processed.load(Ordering::Acquire)
    }
}

/// Real LiveKit Rust SDK voice transport adapter backed by `livekit::Room`.
pub struct LiveKitVoiceAdapter {
    config: LiveKitAdapterConfig,
    shared: Arc<Mutex<SharedRoomState>>,
    session_active: Arc<AtomicBool>,
    remote_audio: Arc<RemoteAudioRegistry>,
    runtime_handle: Option<Handle>,
    owned_runtime: Option<Runtime>,
    room: Option<Arc<Room>>,
    event_task: Option<JoinHandle<()>>,
    qos_cancel_tx: Option<watch::Sender<bool>>,
    qos_task: Option<JoinHandle<()>>,
    platform_audio: Arc<Mutex<Option<PlatformAudio>>>,
    local_audio_pub: Option<LocalTrackPublication>,
    local_audio_track: Arc<Mutex<Option<LocalAudioTrack>>>,
    local_meter: Arc<AtomicAudioMeter>,
    local_input_monitor_meter: Arc<AtomicAudioMeter>,
    local_meter_suppressed: Arc<AtomicBool>,
    e2ee_key_provider: Option<KeyProvider>,
    room_generation: Arc<AtomicU64>,
    switch_coordinator: Arc<Mutex<ChannelSwitchCoordinator>>,
    loopback: LoopbackRuntime,
    mic_preview: LocalMicPreviewController,
    video_stage: Arc<LiveKitVideoStageRuntime>,
    noise_suppression_enabled: Arc<AtomicBool>,
    noise_suppression_task: Option<JoinHandle<()>>,
    stream_split: Arc<AtomicBool>,
    stream_room: StreamRoomRuntime,
    audio_mix: Arc<Mutex<AudioMixRuntime>>,
}

struct StreamRoomStateInner {
    state: VoiceConnectionState,
    active_url: Option<String>,
    active_room_name: Option<String>,
    active_node_id: Option<String>,
    active_node_region: Option<String>,
    last_error: Option<String>,
}

impl Default for StreamRoomStateInner {
    fn default() -> Self {
        Self {
            state: VoiceConnectionState::Disconnected,
            active_url: None,
            active_room_name: None,
            active_node_id: None,
            active_node_region: None,
            last_error: None,
        }
    }
}

impl StreamRoomStateInner {
    fn clear(&mut self) {
        self.state = VoiceConnectionState::Disconnected;
        self.active_url = None;
        self.active_room_name = None;
        self.active_node_id = None;
        self.active_node_region = None;
        self.last_error = None;
    }

    fn set_failed(&mut self, sanitized_reason: String) {
        self.state = VoiceConnectionState::Failed {
            reason: sanitized_reason.clone(),
        };
        self.active_url = None;
        self.active_room_name = None;
        self.active_node_id = None;
        self.active_node_region = None;
        self.last_error = Some(sanitized_reason);
    }
}

/// Independent secondary Live-Stream `Room` runtime. Never calls
/// `PlatformAudio::start_recording()` and never retains raw tokens.
struct StreamRoomRuntime {
    room: Option<Arc<Room>>,
    event_task: Option<JoinHandle<()>>,
    stream_generation: Arc<AtomicU64>,
    audio_sids: Arc<Mutex<HashSet<String>>>,
    inner: Arc<Mutex<StreamRoomStateInner>>,
}

impl StreamRoomRuntime {
    fn new() -> Self {
        Self {
            room: None,
            event_task: None,
            stream_generation: Arc::new(AtomicU64::new(0)),
            audio_sids: Arc::new(Mutex::new(HashSet::new())),
            inner: Arc::new(Mutex::new(StreamRoomStateInner::default())),
        }
    }

    fn is_connected(&self) -> bool {
        self.room.is_some()
            && self
                .inner
                .lock()
                .ok()
                .is_some_and(|s| matches!(s.state, VoiceConnectionState::Connected))
    }

    fn active_target(&self) -> (Option<String>, Option<String>) {
        self.inner
            .lock()
            .ok()
            .map(|s| (s.active_node_id.clone(), s.active_room_name.clone()))
            .unwrap_or((None, None))
    }

    fn set_failed(&self, sanitized_reason: &str) {
        if let Ok(mut inner) = self.inner.lock() {
            inner.set_failed(sanitized_reason.to_string());
        }
    }

    fn clear_inner(&self) {
        if let Ok(mut inner) = self.inner.lock() {
            inner.clear();
        }
    }

    fn status_snapshot(&self, primary_split: bool) -> StreamRoomStatusSnapshot {
        let Ok(inner) = self.inner.lock() else {
            return StreamRoomStatusSnapshot::default();
        };
        let stream_split = primary_split || matches!(inner.state, VoiceConnectionState::Connected);
        StreamRoomStatusSnapshot {
            state: inner.state.clone(),
            stream_split,
            stream_node_id: inner.active_node_id.clone(),
            stream_node_region: inner.active_node_region.clone(),
            room_name: inner.active_room_name.clone(),
            last_error: inner.last_error.clone(),
        }
    }
}

/// Active local or dual-peer LiveKit SFU loopback state inside [`LiveKitVoiceAdapter`].
/// Never retains raw `publisher_token`, `subscriber_token`, or `room_name`.
struct LoopbackRuntime {
    mode: LoopbackMode,
    gain_bits: Arc<std::sync::atomic::AtomicU32>,
    deafened: Arc<AtomicBool>,
    active: Arc<AtomicBool>,
    uplink_paused: bool,
    active_session_id: Option<String>,
    ring: Arc<LockFreeSpscRingBuffer>,
    meter: Arc<AtomicAudioMeter>,
    telemetry: Arc<Mutex<Option<LoopbackTelemetry>>>,
    meter_origin: Instant,
    pub_room: Option<Arc<Room>>,
    sub_room: Option<Arc<Room>>,
    pub_audio_pub: Option<LocalTrackPublication>,
    cancel_tx: Option<watch::Sender<bool>>,
    tasks: Vec<JoinHandle<()>>,
}

impl LoopbackRuntime {
    fn new() -> Self {
        Self {
            mode: LoopbackMode::Off,
            gain_bits: Arc::new(std::sync::atomic::AtomicU32::new(
                LOOPBACK_DEFAULT_GAIN.to_bits(),
            )),
            deafened: Arc::new(AtomicBool::new(false)),
            active: Arc::new(AtomicBool::new(false)),
            uplink_paused: false,
            active_session_id: None,
            ring: Arc::new(LockFreeSpscRingBuffer::new(4096)),
            meter: Arc::new(AtomicAudioMeter::new()),
            telemetry: Arc::new(Mutex::new(None)),
            meter_origin: Instant::now(),
            pub_room: None,
            sub_room: None,
            pub_audio_pub: None,
            cancel_tx: None,
            tasks: Vec::new(),
        }
    }

    fn gain(&self) -> f32 {
        clamp_loopback_gain(f32::from_bits(self.gain_bits.load(Ordering::Acquire)))
    }

    fn set_gain(&self, raw: f32) -> f32 {
        let clamped = clamp_loopback_gain(raw);
        self.gain_bits.store(clamped.to_bits(), Ordering::Release);
        clamped
    }

    fn snapshot(&self) -> LoopbackState {
        let deafened = self.deafened.load(Ordering::Acquire);
        let level = if !self.mode.is_active() || deafened {
            0.0
        } else {
            self.meter.snapshot().level
        };
        let telemetry = self.telemetry.lock().ok().and_then(|g| g.clone());
        LoopbackState {
            mode: self.mode,
            gain: self.gain(),
            uplink_paused: self.uplink_paused,
            audio_level: level,
            active_session_id: self.active_session_id.clone(),
            telemetry,
        }
    }
}

impl Default for LiveKitVoiceAdapter {
    fn default() -> Self {
        Self::new(LiveKitAdapterConfig::default())
    }
}

impl LiveKitVoiceAdapter {
    /// Creates a disconnected adapter using the supplied configuration.
    ///
    /// Does not start a Tokio runtime, connect to LiveKit, or open any
    /// audio device.
    pub fn new(config: LiveKitAdapterConfig) -> Self {
        live_capture::install();
        let video_stage = Arc::new(LiveKitVideoStageRuntime::new());
        let remote_audio = Arc::new(RemoteAudioRegistry::new());
        remote_audio.attach_video_stage_controller(video_stage.controller());
        Self {
            config,
            shared: Arc::new(Mutex::new(SharedRoomState::new(ReconnectPolicy::default()))),
            session_active: Arc::new(AtomicBool::new(false)),
            remote_audio,
            runtime_handle: None,
            owned_runtime: None,
            room: None,
            event_task: None,
            qos_cancel_tx: None,
            qos_task: None,
            platform_audio: Arc::new(Mutex::new(None)),
            local_audio_pub: None,
            local_audio_track: Arc::new(Mutex::new(None)),
            local_meter: Arc::new(AtomicAudioMeter::new()),
            local_input_monitor_meter: Arc::new(AtomicAudioMeter::new()),
            local_meter_suppressed: Arc::new(AtomicBool::new(true)),
            e2ee_key_provider: None,
            room_generation: Arc::new(AtomicU64::new(0)),
            switch_coordinator: Arc::new(Mutex::new(ChannelSwitchCoordinator::new())),
            loopback: LoopbackRuntime::new(),
            mic_preview: LocalMicPreviewController::new(),
            video_stage,
            noise_suppression_enabled: Arc::new(AtomicBool::new(true)),
            noise_suppression_task: None,
            stream_split: Arc::new(AtomicBool::new(false)),
            stream_room: StreamRoomRuntime::new(),
            audio_mix: Arc::new(Mutex::new(AudioMixRuntime::new())),
        }
    }

    /// Returns the monotonic generation counter for the secondary `stream_room`.
    pub fn stream_room_generation(&self) -> u64 {
        self.stream_room.stream_generation.load(Ordering::Acquire)
    }

    /// Selects the noise suppressor for the microphone and keeps the choice
    /// current while the session captures audio. Requires a Tokio context.
    fn start_noise_suppression(&mut self) {
        sync_noise_suppression(&self.shared, &self.noise_suppression_enabled);
        if self
            .noise_suppression_task
            .as_ref()
            .is_some_and(|task| !task.is_finished())
        {
            return;
        }
        NoiseSuppressionControl::global().retry();
        let shared = Arc::downgrade(&self.shared);
        let enabled = Arc::clone(&self.noise_suppression_enabled);
        self.noise_suppression_task = Some(tokio::spawn(async move {
            let mut interval = tokio::time::interval(NOISE_SUPPRESSION_SYNC_INTERVAL);
            interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
            loop {
                interval.tick().await;
                let Some(shared) = shared.upgrade() else {
                    break;
                };
                sync_noise_suppression(&shared, &enabled);
            }
        }));
    }

    fn stop_noise_suppression(&mut self) {
        if let Some(task) = self.noise_suppression_task.take() {
            task.abort();
        }
    }

    /// Returns a strictly redacted [`LiveTracksSnapshot`] for the active room.
    pub fn live_tracks_snapshot(&self) -> LiveTracksSnapshot {
        let deafened = self
            .shared
            .lock()
            .map(|s| s.options.deafened)
            .unwrap_or(false);
        let mut snapshot = self
            .video_stage
            .controller()
            .lock()
            .map(|ctrl| ctrl.snapshot(deafened))
            .unwrap_or_else(|_| VideoStageController::new().snapshot(deafened));
        let status = self.stream_room_status();
        snapshot.stream_split = status.stream_split;
        snapshot.stream_node_id = status.stream_node_id;
        snapshot.stream_room_state = stream_room_state_label(&status.state).to_string();
        snapshot
    }

    /// Explicitly subscribes or unsubscribes a remote video track by `track_sid`.
    pub fn set_video_track_subscribed(
        &self,
        track_sid: &str,
        subscribed: bool,
    ) -> Result<(), VideoStageError> {
        self.video_stage
            .set_video_track_subscribed(track_sid, subscribed)
    }

    /// Polls the latest decoded RGBA8888 frame for `track_sid` into `dst`.
    pub fn poll_video_frame_rgba(
        &self,
        track_sid: &str,
        dst: &mut [u8],
    ) -> Result<FrameCopyResult, VideoStageError> {
        self.video_stage
            .controller()
            .lock()
            .map_err(|_| VideoStageError::Transport("video stage lock poisoned".to_string()))?
            .poll_video_frame_rgba(track_sid, dst)
    }

    /// Updates independent screen-share / WHIP audio volume and applies
    /// immediate hard-mute (`RemoteAudioTrack::disable()`) at `<= 0.001`
    /// without altering microphone tracks or global `deafened` precedence.
    pub fn set_screen_audio_volume(
        &self,
        track_sid: Option<&str>,
        volume: f32,
    ) -> Result<f32, VideoStageError> {
        let (clamped, affected) = self
            .video_stage
            .controller()
            .lock()
            .map_err(|_| VideoStageError::Transport("video stage lock poisoned".to_string()))?
            .set_screen_audio_volume(track_sid, volume)?;
        for (sid, hard_muted) in affected {
            self.remote_audio
                .apply_screen_audio_hard_mute(&sid, hard_muted);
        }
        Ok(clamped)
    }

    /// Enables or disables local screen-share video publishing (track 1).
    ///
    /// When `stream_split == true`, screen-share publishing routes strictly to
    /// the secondary `stream_room` (failing closed if it is not connected);
    /// otherwise it uses the primary voice room.
    pub fn set_screen_share_enabled(
        &mut self,
        enabled: bool,
        config: ScreenSharePublishConfig,
    ) -> Result<(), VideoStageError> {
        let (allow_screen_share, voice_connected, stream_split) = self
            .shared
            .lock()
            .map(|s| {
                (
                    s.options.allow_screen_share,
                    matches!(s.state, VoiceConnectionState::Connected),
                    s.stream_split,
                )
            })
            .unwrap_or((false, false, false));
        let stream_connected = self.stream_room.is_connected();
        let room = if stream_split {
            if enabled && !stream_connected {
                let msg = "cannot start screen share in split mode without connected stream room";
                if let Ok(mut ctrl) = self.video_stage.controller().lock() {
                    ctrl.set_local_screen_share_state(
                        false,
                        config.preset,
                        None,
                        Some(msg.to_string()),
                    );
                }
                return Err(VideoStageError::Transport(msg.to_string()));
            }
            if stream_connected {
                self.stream_room.room.clone()
            } else {
                None
            }
        } else if voice_connected {
            self.room.clone()
        } else {
            None
        };
        let rt_handle = self
            .ensure_runtime_handle()
            .map_err(|err| VideoStageError::Transport(err.to_string()))?;
        let res = rt_handle.block_on(self.video_stage.set_screen_share_enabled(
            room.as_ref(),
            allow_screen_share,
            enabled,
            config,
        ));
        if res.is_ok() {
            self.video_stage
                .set_local_screen_on_stream_room(enabled && stream_split);
        }
        res
    }

    /// Connects an independent secondary Live-Stream `Room` on a split media node
    /// without invoking `PlatformAudio::start_recording()` or allocating a second
    /// microphone recording session.
    ///
    /// On failure, the active primary voice session remains intact and a sanitized,
    /// token-free error is recorded and returned. `params.token` is scrubbed on
    /// every exit path.
    pub async fn connect_stream_room_async(
        &mut self,
        mut params: StreamRoomJoinParams,
    ) -> Result<(), VoiceError> {
        if let Err(err) = validate_stream_room_join_params(&params) {
            zeroize_string(&mut params.token);
            let sanitized = sanitize_stream_room_error(&err.to_string());
            let already_connected = self
                .stream_room
                .inner
                .lock()
                .ok()
                .is_some_and(|s| matches!(s.state, VoiceConnectionState::Connected));
            if !already_connected {
                self.stream_room.set_failed(&sanitized);
            }
            return Err(VoiceError::InvalidEndpoint(sanitized));
        }

        let mut token = std::mem::take(&mut params.token);
        let token_guard = ZeroizeStringGuard::new(&mut token);

        self.disconnect_stream_room_async().await;
        let expected_stream_gen = self
            .stream_room
            .stream_generation
            .fetch_add(1, Ordering::AcqRel)
            + 1;
        if let Ok(mut inner) = self.stream_room.inner.lock() {
            inner.clear();
            inner.state = VoiceConnectionState::Connecting;
        }

        let primary_options = self
            .shared
            .lock()
            .map(|s| s.options.clone())
            .unwrap_or_default();
        let mut room_options = RoomOptions::default();
        room_options.auto_subscribe = false;
        room_options.dynacast = true;
        room_options.connect_timeout = Duration::from_millis(self.config.connect_timeout_ms);
        apply_media_options_to_room_options(&mut room_options, &primary_options);

        let connect_res = Room::connect(&params.url, token_guard.as_str(), room_options).await;
        drop(token_guard);

        let (room, events) = match connect_res {
            Ok(pair) => pair,
            Err(err) => {
                let sanitized = sanitize_stream_room_error(&err.to_string());
                self.stream_room.set_failed(&sanitized);
                return Err(VoiceError::Transport(sanitized));
            }
        };

        let room = Arc::new(room);
        if let Ok(mut inner) = self.stream_room.inner.lock() {
            inner.state = VoiceConnectionState::Connected;
            inner.active_url = Some(params.url);
            inner.active_room_name = Some(params.room_name);
            inner.active_node_id = params.stream_node_id;
            inner.active_node_region = params.stream_node_region;
            inner.last_error = None;
        }

        let auto_subscribe_audio = self.session_active.load(Ordering::Acquire);
        let mut initial_stream_audio = Vec::new();
        for (_, remote) in room.remote_participants() {
            let remote_id = remote.identity().0;
            for (sid, publication) in remote.track_publications() {
                self.video_stage
                    .handle_stream_room_publication_discovered_fenced(
                        &publication,
                        &remote,
                        auto_subscribe_audio,
                        expected_stream_gen,
                        &self.stream_room.stream_generation,
                    );
                let source = publication.source();
                if matches!(source, TrackSource::ScreenshareAudio | TrackSource::Unknown) {
                    if let Some(RemoteTrack::Audio(audio_track)) = publication.track() {
                        initial_stream_audio.push((
                            sid.to_string(),
                            remote_id.clone(),
                            audio_track,
                        ));
                    }
                }
            }
        }

        if auto_subscribe_audio {
            for (track_sid, participant_id, audio_track) in initial_stream_audio {
                if let Ok(mut sids) = self.stream_room.audio_sids.lock() {
                    sids.insert(track_sid.clone());
                }
                subscribe_livekit_audio_track(
                    track_sid,
                    participant_id,
                    audio_track,
                    &self.shared,
                    &self.session_active,
                    &self.platform_audio,
                    &self.remote_audio,
                );
            }
        }

        let event_task = tokio::spawn(run_stream_room_event_loop(
            events,
            StreamRoomEventLoopContext {
                shared: Arc::clone(&self.shared),
                session_active: Arc::clone(&self.session_active),
                platform_audio: Arc::clone(&self.platform_audio),
                remote_audio: Arc::clone(&self.remote_audio),
                video_stage: Arc::clone(&self.video_stage),
                expected_stream_gen,
                stream_generation: Arc::clone(&self.stream_room.stream_generation),
                audio_sids: Arc::clone(&self.stream_room.audio_sids),
                inner: Arc::clone(&self.stream_room.inner),
            },
        ));

        self.stream_room.room = Some(room);
        self.stream_room.event_task = Some(event_task);
        Ok(())
    }

    /// Deterministically tears down the secondary Live-Stream room without
    /// disturbing the active primary voice session.
    pub async fn disconnect_stream_room_async(&mut self) {
        self.stream_room
            .stream_generation
            .fetch_add(1, Ordering::AcqRel);
        if let Some(task) = self.stream_room.event_task.take() {
            task.abort();
            let _ = task.await;
        }
        let sids_to_unsub: Vec<String> = self
            .stream_room
            .audio_sids
            .lock()
            .ok()
            .map(|mut set| set.drain().collect())
            .unwrap_or_default();
        for sid in sids_to_unsub {
            let _ = self.remote_audio.unsubscribe_track(&sid);
        }
        let old_room = self.stream_room.room.take();
        self.video_stage
            .reset_stream_room_tracks_async(old_room.as_ref())
            .await;
        if let Some(room) = old_room {
            let _ = room.close().await;
        }
        self.stream_room.clear_inner();
    }

    /// Returns the shared [`ChannelSwitchCoordinator`] handle.
    pub fn switch_coordinator(&self) -> Arc<Mutex<ChannelSwitchCoordinator>> {
        Arc::clone(&self.switch_coordinator)
    }

    /// Returns the current monotonic room generation counter.
    pub fn room_generation(&self) -> u64 {
        self.room_generation.load(Ordering::Acquire)
    }

    /// Starts or supersedes a warm channel switch transition (latest-wins).
    pub fn begin_warm_switch(
        &mut self,
        target_channel_id: &str,
        target_room_name: &str,
        target_server_url: &str,
    ) -> u64 {
        let active_url = self
            .shared
            .lock()
            .ok()
            .and_then(|s| s.active_join.as_ref().map(|j| j.url.clone()));
        let same_server = active_url
            .as_deref()
            .is_some_and(|cur| is_same_server_origin(cur, target_server_url));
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
    pub fn switch_status(&self) -> ChannelSwitchTransitionSnapshot {
        self.switch_coordinator
            .lock()
            .map(|coord| coord.snapshot())
            .unwrap_or_default()
    }

    fn advance_warm_switch(
        &self,
        generation: u64,
        phase: ChannelSwitchPhase,
        progress: f32,
        warm_audio_retained: bool,
    ) -> bool {
        self.switch_coordinator
            .lock()
            .map(|mut coord| coord.advance(generation, phase, progress, warm_audio_retained))
            .unwrap_or(false)
    }

    fn complete_warm_switch(&self, generation: u64, warm_audio_retained: bool) -> bool {
        self.switch_coordinator
            .lock()
            .map(|mut coord| coord.complete(generation, warm_audio_retained))
            .unwrap_or(false)
    }

    fn spawn_detached_room_close(&self, room: Arc<Room>) {
        if let Some(handle) = self
            .runtime_handle
            .as_ref()
            .or_else(|| self.owned_runtime.as_ref().map(Runtime::handle))
        {
            drop(handle.spawn(async move {
                let _ = room.close().await;
            }));
        } else {
            drop(tokio::spawn(async move {
                let _ = room.close().await;
            }));
        }
    }

    /// Creates a disconnected adapter with custom config and reconnect policy.
    pub fn with_reconnect_policy(
        config: LiveKitAdapterConfig,
        reconnect_policy: ReconnectPolicy,
    ) -> Self {
        let mut adapter = Self::new(config);
        adapter.shared = Arc::new(Mutex::new(SharedRoomState::new(reconnect_policy)));
        adapter
    }

    /// Creates a disconnected adapter bound to an existing Tokio runtime handle
    /// (e.g., owned by `MumboVoiceHandle`).
    pub fn with_runtime_handle(config: LiveKitAdapterConfig, runtime_handle: Handle) -> Self {
        let mut adapter = Self::new(config);
        adapter.runtime_handle = Some(runtime_handle);
        adapter
    }

    /// Returns the adapter configuration.
    pub fn config(&self) -> &LiveKitAdapterConfig {
        &self.config
    }

    /// Returns the active join parameters when connected or reconnecting.
    pub fn active_join(&self) -> Option<VoiceJoinParams> {
        self.shared.lock().ok().and_then(|s| s.active_join.clone())
    }

    /// Returns whether the local client is currently transmitting audio.
    pub fn is_transmitting(&self) -> bool {
        self.shared.lock().map(|s| s.transmitting).unwrap_or(false)
    }

    /// Returns the most recent audio backend or device diagnostic error, if any.
    pub fn last_audio_error(&self) -> Option<String> {
        self.shared
            .lock()
            .ok()
            .and_then(|s| s.last_audio_error.clone())
    }

    /// Returns the real-time normalized local microphone level in `[0.0, 1.0]`,
    /// strictly enforcing `0.0` when disconnected, muted, deafened, or not transmitting.
    pub fn local_audio_level(&self) -> f32 {
        let Ok(shared) = self.shared.lock() else {
            return 0.0;
        };
        let connected = matches!(shared.state, VoiceConnectionState::Connected);
        if !connected || shared.options.muted || shared.options.deafened || !shared.transmitting {
            return 0.0;
        }
        let now_ms = meter_now_ms(shared.meter_origin);
        let (server_speaking, server_level) = shared
            .active_join
            .as_ref()
            .and_then(|j| shared.server_speakers.get(&j.identity).copied())
            .unwrap_or((false, 0.0));
        self.local_meter
            .fused_state(now_ms, server_speaking, server_level, false)
            .0
    }

    fn sync_local_meter_suppression(&self) {
        let suppressed = self
            .shared
            .lock()
            .map(|s| {
                !matches!(s.state, VoiceConnectionState::Connected)
                    || s.options.muted
                    || s.options.deafened
                    || !s.transmitting
            })
            .unwrap_or(true);
        self.local_meter_suppressed
            .store(suppressed, Ordering::Release);
        if suppressed {
            self.local_meter.reset();
        }
    }

    fn stop_local_audio_meter(&self) {
        self.local_meter_suppressed.store(true, Ordering::Release);
        self.local_meter.reset();
        self.local_input_monitor_meter.reset();
    }

    /// Mutes or unmutes the published local audio track while ensuring a Tokio
    /// runtime is entered (`livekit::LocalTrackPublication::mute/unmute` spawn
    /// a signaling task unconditionally via `tokio::spawn`). Skips redundant
    /// calls when the publication is already in the desired state.
    fn set_local_pub_muted(&self, muted: bool) {
        let Some(pub_track) = &self.local_audio_pub else {
            return;
        };
        if pub_track.is_muted() == muted {
            return;
        }
        let handle = self
            .runtime_handle
            .as_ref()
            .or_else(|| self.owned_runtime.as_ref().map(Runtime::handle));
        let Some(handle) = handle else {
            eprintln!("[mumbo-voice] skipping local track mute({muted}): no Tokio runtime handle");
            return;
        };
        let _guard = handle.enter();
        if muted {
            pub_track.mute();
        } else {
            pub_track.unmute();
        }
    }

    /// Returns a strictly redacted snapshot of the active loopback state.
    pub fn loopback_state(&self) -> LoopbackState {
        self.loopback.snapshot()
    }

    /// Updates loopback monitoring playback gain (`0.0..=1.0`, `NaN` -> `0.8`).
    pub fn set_loopback_gain(&mut self, gain: f32) -> f32 {
        self.loopback.set_gain(gain)
    }

    /// Pushes a PCM16 microphone frame into the lock-free SPSC local loopback
    /// ring buffer and drains a scaled, deafen-gated monitoring frame so gain
    /// and mute invariants are enforced on every sample.
    pub fn push_local_loopback_pcm(&self, samples: &[i16]) -> usize {
        if !self.loopback.active.load(Ordering::Acquire)
            || self.loopback.mode != LoopbackMode::Local
        {
            return 0;
        }
        let written = self.loopback.ring.push(samples);
        if written > 0 {
            let now_ms = meter_now_ms(self.loopback.meter_origin);
            let deafened = self.loopback.deafened.load(Ordering::Acquire);
            if deafened {
                self.loopback.meter.reset();
            } else {
                let gain = self.loopback.gain();
                let mut scaled = vec![0i16; written];
                for (dst, &src) in scaled.iter_mut().zip(samples[..written].iter()) {
                    *dst = (src as f32 * gain).round().clamp(-32_768.0, 32_767.0) as i16;
                }
                self.loopback.meter.observe_pcm_i16(&scaled, now_ms);
            }
        }
        written
    }

    /// Processes a single local loopback PCM16 capture frame through the
    /// lock-free SPSC ring buffer into `output`, applying `gain` and `deafened`
    /// gating and updating the loopback meter with the post-gain level.
    pub fn pump_local_loopback_frame(&self, input: &[i16], output: &mut [i16]) -> usize {
        let written = self.push_local_loopback_pcm(input);
        let _ = self.pop_local_loopback_pcm(output);
        written
    }

    /// Pulls scaled PCM16 samples from the lock-free SPSC local loopback ring
    /// buffer, honoring `deafened` silencing immediately.
    pub fn pop_local_loopback_pcm(&self, output: &mut [i16]) -> usize {
        if !self.loopback.active.load(Ordering::Acquire)
            || self.loopback.mode != LoopbackMode::Local
        {
            output.fill(0);
            return 0;
        }
        let deafened = self.loopback.deafened.load(Ordering::Acquire);
        if deafened {
            self.loopback.meter.reset();
        }
        self.loopback
            .ring
            .pop_scaled(output, self.loopback.gain(), deafened)
    }

    /// Enables or disables local SPSC ring-buffer loopback monitoring (works both
    /// offline and online). Entering local loopback pauses normal channel uplink
    /// without tearing down the room connection.
    pub async fn set_loopback_local_async(&mut self, enabled: bool) -> Result<(), VoiceError> {
        if !enabled {
            if self.loopback.mode == LoopbackMode::Local {
                self.stop_loopback_async().await;
            }
            return Ok(());
        }

        // Stop any existing local/server loopback first to avoid dual-producer races.
        self.stop_loopback_async().await;

        // Pause normal channel uplink cleanly while keeping the room connected.
        self.pause_normal_uplink_for_loopback();

        // Sync current deafen flag before activating local playback.
        let deafened = self
            .shared
            .lock()
            .map(|s| s.options.deafened)
            .unwrap_or(false);
        self.loopback.deafened.store(deafened, Ordering::Release);
        self.loopback.ring.request_reset();
        self.loopback.meter.reset();
        if let Ok(mut slot) = self.loopback.telemetry.lock() {
            *slot = None;
        }
        self.loopback.active_session_id = None;
        self.loopback.mode = LoopbackMode::Local;
        self.loopback.uplink_paused = true;
        self.loopback.active.store(true, Ordering::Release);

        // Only attach a NativeAudioStream sink when the local track is backed by
        // `RtcAudioSource::Native`. `RtcAudioSource::Device` tracks use WebRTC's
        // LocalAudioSource, whose `AddSink` receives no Platform ADM capture PCM
        // and risks a null AudioTrack handle dereference in `webrtc-sys` if track
        // creation failed.
        if let Some(track) = self.local_audio_track.lock().ok().and_then(|g| g.clone()) {
            if matches!(track.rtc_source(), RtcAudioSource::Native(_)) {
                let (cancel_tx, cancel_rx) = watch::channel(false);
                let stream = NativeAudioStream::with_options(
                    track.rtc_track(),
                    REMOTE_AUDIO_SAMPLE_RATE_HZ,
                    REMOTE_AUDIO_CHANNELS,
                    NativeAudioStreamOptions {
                        queue_size_frames: Some(REMOTE_AUDIO_QUEUE_FRAMES),
                    },
                );
                let task = tokio::spawn(run_local_loopback_monitor_task(
                    stream,
                    cancel_rx,
                    Arc::clone(&self.loopback.active),
                    Arc::clone(&self.loopback.deafened),
                    Arc::clone(&self.loopback.gain_bits),
                    Arc::clone(&self.loopback.meter),
                    self.loopback.meter_origin,
                ));
                self.loopback.cancel_tx = Some(cancel_tx);
                self.loopback.tasks = vec![task];
            }
        }
        Ok(())
    }

    /// Synchronous wrapper around [`Self::set_loopback_local_async`].
    pub fn set_loopback_local(&mut self, enabled: bool) -> Result<(), VoiceError> {
        if !enabled {
            if self.loopback.mode == LoopbackMode::Local {
                return self.stop_loopback();
            }
            return Ok(());
        }
        if let Some(handle) = self
            .runtime_handle
            .clone()
            .or_else(|| self.owned_runtime.as_ref().map(|rt| rt.handle().clone()))
        {
            handle.block_on(self.set_loopback_local_async(true))
        } else {
            // Local loopback works offline without spawning a Tokio runtime.
            self.pause_normal_uplink_for_loopback();
            let deafened = self
                .shared
                .lock()
                .map(|s| s.options.deafened)
                .unwrap_or(false);
            self.loopback.deafened.store(deafened, Ordering::Release);
            self.loopback.ring.request_reset();
            self.loopback.meter.reset();
            if let Ok(mut slot) = self.loopback.telemetry.lock() {
                *slot = None;
            }
            self.loopback.active_session_id = None;
            self.loopback.mode = LoopbackMode::Local;
            self.loopback.uplink_paused = true;
            self.loopback.active.store(true, Ordering::Release);
            Ok(())
        }
    }

    /// Starts dual-identity LiveKit SFU server audio loopback using `publisher_token`
    /// (publish-only) and `subscriber_token` (subscribe-only reusing `NativeAudioStream`).
    /// Raw tokens and `room_name` are never logged or retained in error strings.
    pub async fn start_server_loopback_async(
        &mut self,
        mut params: ServerLoopbackParams,
    ) -> Result<(), VoiceError> {
        validate_server_loopback_params(&params)?;
        self.config.validate()?;

        // Stop any active loopback session first (prevents dual-producer race).
        self.stop_loopback_async().await;

        // Release normal channel mic uplink (do NOT apply global capture-zeroing,
        // which would silence the dedicated `pub_room` stream).
        self.pause_normal_uplink_for_loopback();

        let deafened = self
            .shared
            .lock()
            .map(|s| s.options.deafened)
            .unwrap_or(false);
        self.loopback.deafened.store(deafened, Ordering::Release);
        self.loopback.uplink_paused = true;

        let url = params.url.clone();
        let session_id = params.session_id.clone();
        let audio_profile = params.audio_profile;
        let pub_token = std::mem::take(&mut params.publisher_token);
        let sub_token = std::mem::take(&mut params.subscriber_token);
        zeroize_string(&mut params.room_name);

        let connect_timeout = Duration::from_millis(self.config.connect_timeout_ms);
        let mut pub_opts = RoomOptions::default();
        pub_opts.auto_subscribe = false;
        pub_opts.dynacast = false;
        pub_opts.connect_timeout = connect_timeout;

        let mut sub_opts = RoomOptions::default();
        sub_opts.auto_subscribe = true;
        sub_opts.dynacast = false;
        sub_opts.connect_timeout = connect_timeout;

        // Connect publisher room first; redact any SDK error message.
        let mut pub_tok_guard = pub_token;
        let pub_connect = Room::connect(&url, &pub_tok_guard, pub_opts).await;
        zeroize_string(&mut pub_tok_guard);
        let (pub_room, _pub_events) = match pub_connect {
            Ok(pair) => pair,
            Err(_) => {
                let mut sub_tok_guard = sub_token;
                zeroize_string(&mut sub_tok_guard);
                self.loopback.uplink_paused = false;
                return Err(VoiceError::Transport(
                    "failed to connect loopback publisher room".to_string(),
                ));
            }
        };
        let pub_room = Arc::new(pub_room);

        // Connect subscriber room second.
        let mut sub_tok_guard = sub_token;
        let sub_connect = Room::connect(&url, &sub_tok_guard, sub_opts).await;
        zeroize_string(&mut sub_tok_guard);
        let (sub_room, sub_events) = match sub_connect {
            Ok(pair) => pair,
            Err(_) => {
                let _ = pub_room.close().await;
                self.loopback.uplink_paused = false;
                return Err(VoiceError::Transport(
                    "failed to connect loopback subscriber room".to_string(),
                ));
            }
        };
        let sub_room = Arc::new(sub_room);

        // Lazily acquire PlatformAudio for capture & playout (no global capture-zeroing).
        let (media_opts, preferred_input, preferred_output) = self
            .shared
            .lock()
            .map(|s| {
                (
                    Some(s.options.clone()),
                    s.selected_input_device_id.clone(),
                    s.selected_output_device_id.clone(),
                )
            })
            .unwrap_or((None, None, None));

        // Temporarily mark session active only if a loopback audio handle is needed;
        // store PlatformAudio strictly in our existing slot.
        let loopback_active_flag = Arc::clone(&self.loopback.active);
        loopback_active_flag.store(true, Ordering::Release);
        let audio = match get_or_init_platform_audio(
            &self.platform_audio,
            &self.shared,
            &loopback_active_flag,
            media_opts.as_ref(),
            preferred_input.as_deref(),
            preferred_output.as_deref(),
        ) {
            Ok(audio) => audio,
            Err(err) => {
                loopback_active_flag.store(false, Ordering::Release);
                let _ = sub_room.close().await;
                let _ = pub_room.close().await;
                self.loopback.uplink_paused = false;
                return Err(err);
            }
        };

        self.start_noise_suppression();
        let loopback_track =
            LocalAudioTrack::create_audio_track("loopback-microphone", audio.rtc_source());
        let publish_params = AudioPublishParams::from_profile(audio_profile);
        let publish_options = audio_publish_options_from_profile(&publish_params);
        let pub_audio_pub = match pub_room
            .local_participant()
            .publish_track(LocalTrack::Audio(loopback_track), publish_options)
            .await
        {
            Ok(p) => p,
            Err(_) => {
                loopback_active_flag.store(false, Ordering::Release);
                let _ = sub_room.close().await;
                let _ = pub_room.close().await;
                self.loopback.uplink_paused = false;
                return Err(VoiceError::Transport(
                    "failed to publish loopback microphone track".to_string(),
                ));
            }
        };

        let audio_for_rec = audio.clone();
        if let Err(err) = run_on_mta_audio_thread("loopback_start_recording", move || {
            audio_for_rec
                .start_recording()
                .map_err(|e| VoiceError::Transport(format!("loopback start_recording failed: {e}")))
        }) {
            loopback_active_flag.store(false, Ordering::Release);
            let _ = pub_room
                .local_participant()
                .unpublish_track(&pub_audio_pub.sid())
                .await;
            let _ = sub_room.close().await;
            let _ = pub_room.close().await;
            self.loopback.uplink_paused = false;
            return Err(err);
        }

        let (cancel_tx, cancel_rx) = watch::channel(false);
        let meter = Arc::clone(&self.loopback.meter);
        let deafened_flag = Arc::clone(&self.loopback.deafened);
        let active_flag = Arc::clone(&self.loopback.active);
        let telemetry = Arc::clone(&self.loopback.telemetry);
        let meter_origin = self.loopback.meter_origin;

        if let Ok(mut slot) = telemetry.lock() {
            *slot = Some(LoopbackTelemetry {
                rtt_ms: None,
                jitter_ms: None,
                packet_loss_pct: None,
                bitrate_kbps: None,
                audio_codec: Some("opus".to_string()),
                audio_profile: Some(audio_profile),
            });
        }

        // Reuse `NativeAudioStream` for subscribed loopback audio playback + metering.
        let sub_task = tokio::spawn(run_loopback_subscriber_event_loop(
            sub_events,
            cancel_rx.clone(),
            Arc::clone(&active_flag),
            Arc::clone(&deafened_flag),
            Arc::clone(&self.loopback.gain_bits),
            Arc::clone(&meter),
            meter_origin,
        ));

        let telemetry_task = tokio::spawn(run_loopback_telemetry_poll_loop(
            Arc::clone(&sub_room),
            Arc::clone(&pub_room),
            audio_profile,
            Arc::clone(&active_flag),
            telemetry,
            cancel_rx,
        ));

        self.loopback.mode = LoopbackMode::Server;
        self.loopback.active_session_id = Some(session_id);
        self.loopback.pub_room = Some(pub_room);
        self.loopback.sub_room = Some(sub_room);
        self.loopback.pub_audio_pub = Some(pub_audio_pub);
        self.loopback.cancel_tx = Some(cancel_tx);
        self.loopback.tasks = vec![sub_task, telemetry_task];
        Ok(())
    }

    /// Synchronous wrapper around [`Self::start_server_loopback_async`].
    pub fn start_server_loopback(
        &mut self,
        params: ServerLoopbackParams,
    ) -> Result<(), VoiceError> {
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.start_server_loopback_async(params))
    }

    /// Stops any active local or server loopback session cleanly:
    /// disables the active flag and cancels/awaits tasks FIRST before releasing
    /// rooms or resetting the ring buffer (prevents UAF).
    pub async fn stop_loopback_async(&mut self) {
        self.loopback.active.store(false, Ordering::Release);
        if let Some(tx) = self.loopback.cancel_tx.take() {
            let _ = tx.send(true);
        }
        let tasks = std::mem::take(&mut self.loopback.tasks);
        for task in tasks {
            task.abort();
            let _ = task.await;
        }
        if let Some(pub_track) = self.loopback.pub_audio_pub.take() {
            if let Some(pub_room) = &self.loopback.pub_room {
                let _ = pub_room
                    .local_participant()
                    .unpublish_track(&pub_track.sid())
                    .await;
            }
        }
        if self.loopback.mode == LoopbackMode::Server {
            stop_platform_audio_recording(&self.platform_audio);
            if let Ok(mut shared) = self.shared.lock() {
                shared.recording_active = false;
            }
            // If no normal room is connected, drop PlatformAudio cleanly.
            if self.room.is_none() {
                self.stop_noise_suppression();
                take_and_stop_platform_audio(&self.platform_audio);
                if let Ok(mut shared) = self.shared.lock() {
                    shared.clear_platform_audio_state();
                }
            }
        }
        if let Some(sub_room) = self.loopback.sub_room.take() {
            let _ = sub_room.close().await;
        }
        if let Some(pub_room) = self.loopback.pub_room.take() {
            let _ = pub_room.close().await;
        }
        self.loopback.ring.request_reset();
        self.loopback.meter.reset();
        if let Ok(mut slot) = self.loopback.telemetry.lock() {
            *slot = None;
        }
        self.loopback.active_session_id = None;
        self.loopback.uplink_paused = false;
        self.loopback.mode = LoopbackMode::Off;
        if let Ok(mut shared) = self.shared.lock() {
            shared.loopback_active = false;
        }
    }

    /// Synchronous wrapper around [`Self::stop_loopback_async`].
    pub fn stop_loopback(&mut self) -> Result<(), VoiceError> {
        if self.loopback.mode == LoopbackMode::Off
            && self.loopback.pub_room.is_none()
            && self.loopback.sub_room.is_none()
        {
            return Ok(());
        }
        if let Some(handle) = self
            .runtime_handle
            .clone()
            .or_else(|| self.owned_runtime.as_ref().map(|rt| rt.handle().clone()))
        {
            handle.block_on(self.stop_loopback_async());
        } else {
            // Local-only offline teardown without spawning a Tokio runtime.
            self.loopback.active.store(false, Ordering::Release);
            if let Some(tx) = self.loopback.cancel_tx.take() {
                let _ = tx.send(true);
            }
            for task in self.loopback.tasks.drain(..) {
                task.abort();
            }
            self.loopback.ring.request_reset();
            self.loopback.meter.reset();
            if let Ok(mut slot) = self.loopback.telemetry.lock() {
                *slot = None;
            }
            self.loopback.active_session_id = None;
            self.loopback.uplink_paused = false;
            self.loopback.mode = LoopbackMode::Off;
            if let Ok(mut shared) = self.shared.lock() {
                shared.loopback_active = false;
            }
        }
        Ok(())
    }

    fn pause_normal_uplink_for_loopback(&self) {
        self.set_local_pub_muted(true);
        stop_platform_audio_recording(&self.platform_audio);
        if let Ok(mut shared) = self.shared.lock() {
            shared.transmitting = false;
            shared.recording_active = false;
            shared.loopback_active = true;
            shared.sync_local_participant();
        }
        self.sync_local_meter_suppression();
    }

    /// Returns a strictly redacted E2EE runtime status snapshot.
    pub fn e2ee_status(&self) -> E2eeKeyStatus {
        self.shared
            .lock()
            .map(|s| s.e2ee.status())
            .unwrap_or_default()
    }

    /// Configures and installs E2EE key material for the shared slot or a
    /// specific participant. Zeroizes temporary key buffers on every exit path.
    pub fn set_e2ee_key(
        &mut self,
        participant_id: Option<&str>,
        key_index: i32,
        key_bytes: Vec<u8>,
        input_mode: E2eeKeyInputMode,
    ) -> Result<(), VoiceError> {
        let mut provider_copy = key_bytes.clone();
        let res = {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            shared
                .e2ee
                .set_key(participant_id, key_index, key_bytes, input_mode)
        };
        if res.is_err() {
            zeroize_bytes(&mut provider_copy);
            return res;
        }

        if let Some(provider) = &self.e2ee_key_provider {
            let applied = match participant_id.map(str::trim).filter(|id| !id.is_empty()) {
                None => provider.set_shared_key(provider_copy.clone(), key_index),
                Some(pid) => provider.set_key(
                    &ParticipantIdentity::from(pid.to_string()),
                    key_index,
                    provider_copy.clone(),
                ),
            };
            zeroize_bytes(&mut provider_copy);
            if !applied {
                return Err(VoiceError::Unsupported(format!(
                    "KeyProvider rejected E2EE key at index {key_index}"
                )));
            }
            if let Some(room) = &self.room {
                room.e2ee_manager().set_enabled(true);
            }
        } else {
            zeroize_bytes(&mut provider_copy);
        }
        Ok(())
    }

    /// Rotates E2EE key material and updates the live LiveKit `KeyProvider` if connected.
    pub fn rotate_e2ee_key(
        &mut self,
        participant_id: Option<&str>,
        key_index: Option<i32>,
        key_bytes: Vec<u8>,
        input_mode: E2eeKeyInputMode,
    ) -> Result<i32, VoiceError> {
        let mut provider_copy = key_bytes.clone();
        let next_idx = {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            shared
                .e2ee
                .rotate_key(participant_id, key_index, key_bytes, input_mode)
        };
        let target_idx = match next_idx {
            Ok(idx) => idx,
            Err(err) => {
                zeroize_bytes(&mut provider_copy);
                return Err(err);
            }
        };

        if let Some(provider) = &self.e2ee_key_provider {
            let applied = match participant_id.map(str::trim).filter(|id| !id.is_empty()) {
                None => provider.set_shared_key(provider_copy.clone(), target_idx),
                Some(pid) => provider.set_key(
                    &ParticipantIdentity::from(pid.to_string()),
                    target_idx,
                    provider_copy.clone(),
                ),
            };
            zeroize_bytes(&mut provider_copy);
            if !applied {
                return Err(VoiceError::Unsupported(format!(
                    "KeyProvider rejected rotated E2EE key at index {target_idx}"
                )));
            }
        } else {
            zeroize_bytes(&mut provider_copy);
        }
        Ok(target_idx)
    }

    /// Ratchets the specified (or current) E2EE key slot in the LiveKit `KeyProvider`.
    /// Derived ratchet key bytes are immediately zeroized and never logged or returned.
    pub fn ratchet_e2ee_key(
        &mut self,
        participant_id: Option<&str>,
        key_index: Option<i32>,
    ) -> Result<i32, VoiceError> {
        let target_idx = {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            shared.e2ee.record_ratchet(participant_id, key_index)?
        };
        if let Some(provider) = &self.e2ee_key_provider {
            let derived = match participant_id.map(str::trim).filter(|id| !id.is_empty()) {
                None => provider.ratchet_shared_key(target_idx),
                Some(pid) => {
                    provider.ratchet_key(&ParticipantIdentity::from(pid.to_string()), target_idx)
                }
            };
            match derived {
                Some(mut bytes) => {
                    zeroize_bytes(&mut bytes);
                }
                None => {
                    return Err(VoiceError::Unsupported(format!(
                        "KeyProvider ratchet_key failed at index {target_idx}"
                    )));
                }
            }
        }
        Ok(target_idx)
    }

    /// Disables E2EE encryption and volatile-zeroizes all held key material.
    pub fn clear_e2ee_keys(&mut self) {
        let (cfg, pids) = self
            .shared
            .lock()
            .map(|mut s| {
                let cfg = s.e2ee.config().clone();
                let pids = s.e2ee.participant_ids();
                s.e2ee.clear_and_zeroize();
                (cfg, pids)
            })
            .unwrap_or_else(|_| (E2eeConfig::disabled(), Vec::new()));
        if let Some(room) = &self.room {
            room.e2ee_manager().set_enabled(false);
        }
        if let Some(provider) = self.e2ee_key_provider.take() {
            zeroize_livekit_key_provider(&provider, &cfg, &pids);
        }
    }

    /// Pops the next validated inbound `mumbo.channel.switch` command (if any).
    pub fn poll_channel_switch(&mut self) -> Option<crate::ChannelSwitchPayload> {
        self.shared
            .lock()
            .ok()
            .and_then(|mut s| s.channel_switch_inbox.pop())
    }

    /// Validates an inbound `mumbo.channel.switch` RPC payload directly (used by
    /// C ABI and deterministic unit tests without needing a live SFU).
    pub fn handle_channel_switch_rpc(
        &mut self,
        caller_identity: &str,
        rpc_request_id: &str,
        payload: &str,
        now_unix_ms: i64,
    ) -> Result<String, RpcError> {
        handle_inbound_channel_switch_rpc(
            &self.shared,
            caller_identity,
            rpc_request_id,
            payload,
            now_unix_ms,
        )
    }

    /// Updates the dual-threshold VAD hysteresis configuration for capture gating.
    pub fn set_vad_config(&mut self, config: VadConfig) {
        if let Ok(mut shared) = self.shared.lock() {
            shared.input_gate.set_vad_config(config);
        }
    }

    /// Returns the currently active sanitized VAD hysteresis configuration.
    pub fn vad_config(&self) -> VadConfig {
        self.shared
            .lock()
            .map(|s| s.input_gate.vad_config())
            .unwrap_or_default()
    }

    /// Gates a captured PCM16 frame in place using the shared [`AudioTransmitGate`]
    /// with zero per-frame heap allocation, aligned with `deafened => muted`.
    ///
    /// Observes raw pre-mute energy into `local_input_monitor_meter` before the
    /// gate zeroes `samples` on mute/deafen/non-transmitting, without affecting
    /// uplink audio, `local_audio_level`, or `is_speaking`.
    pub fn gate_capture_frame_in_place(&self, samples: &mut [i16], delta_ms: f64) -> bool {
        let Ok(mut shared) = self.shared.lock() else {
            samples.fill(0);
            return false;
        };
        if matches!(shared.state, VoiceConnectionState::Connected) && !samples.is_empty() {
            let now_ms = meter_now_ms(shared.meter_origin);
            self.local_input_monitor_meter
                .observe_pcm_i16(samples, now_ms);
        }
        let (muted, deafened) = (shared.options.muted, shared.options.deafened);
        shared.input_gate.sync_flags(muted, deafened);
        shared.input_gate_processed = true;
        shared
            .input_gate
            .process_pcm_frame_in_place(samples, delta_ms)
    }

    /// Updates Push-to-Talk active state while honoring the `deafened => muted` invariant.
    pub async fn set_ptt_active_async(&mut self, active: bool) -> Result<(), VoiceError> {
        let effective = {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            if !matches!(shared.state, VoiceConnectionState::Connected) {
                return Err(VoiceError::NotConnected);
            }
            let (muted, deafened) = (shared.options.muted, shared.options.deafened);
            shared.input_gate.sync_flags(muted, deafened);
            shared.input_gate.set_ptt_active(active);
            shared.input_gate.is_ptt_active()
        };
        self.set_transmitting_async(effective).await
    }

    /// Synchronous wrapper around [`Self::set_ptt_active_async`].
    pub fn set_ptt_active(&mut self, active: bool) -> Result<(), VoiceError> {
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.set_ptt_active_async(active))
    }

    /// Advances the adapter into `Reconnecting` using the configured backoff
    /// policy, or `Failed` once `max_attempts` is exhausted.
    pub fn on_reconnecting(&mut self, attempt: u32, jitter_sample: f64) -> Option<Duration> {
        self.shared
            .lock()
            .ok()
            .and_then(|mut s| s.apply_reconnecting(attempt, jitter_sample))
    }

    /// Transitions the adapter back to `Connected` after a reconnect succeeds.
    pub fn on_reconnected(&mut self) -> Result<(), VoiceError> {
        let mut shared = self
            .shared
            .lock()
            .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
        if !matches!(shared.state, VoiceConnectionState::Reconnecting { .. }) {
            return Err(VoiceError::NotConnected);
        }
        shared.reconnect_attempt = 0;
        shared.state = VoiceConnectionState::Connected;
        Ok(())
    }

    /// Ensures a Tokio runtime handle is available for synchronous
    /// [`VoiceTransport`] calls.
    fn ensure_runtime_handle(&mut self) -> Result<Handle, VoiceError> {
        if let Some(handle) = &self.runtime_handle {
            return Ok(handle.clone());
        }
        if let Some(rt) = &self.owned_runtime {
            return Ok(rt.handle().clone());
        }
        let rt = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .worker_threads(2)
            .thread_name("mumbo-voice-lk")
            .build()
            .map_err(|e| VoiceError::Transport(format!("failed to create tokio runtime: {e}")))?;
        let handle = rt.handle().clone();
        self.owned_runtime = Some(rt);
        Ok(handle)
    }

    /// Connects to a real LiveKit room asynchronously without opening the
    /// microphone on join.
    pub async fn connect_async(
        &mut self,
        params: VoiceJoinParams,
        mut options: VoiceMediaOptions,
    ) -> Result<(), VoiceError> {
        // Always tear down any active loopback or local mic preview lease before
        // joining a normal channel to avoid dual-producer mic capture races.
        self.stop_loopback_async().await;
        self.mic_preview.force_stop();
        {
            let shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            if matches!(
                shared.state,
                VoiceConnectionState::Connecting
                    | VoiceConnectionState::Connected
                    | VoiceConnectionState::Reconnecting { .. }
            ) {
                return Err(VoiceError::AlreadyConnected);
            }
            options.deafened |= shared.options.deafened;
            options.muted |= shared.options.muted || options.deafened;
        }
        self.config.validate()?;
        validate_join_params(&params)?;

        // Validate and wire SFrame E2EE fail-closed before opening the LiveKit room.
        let e2ee_cfg = E2eeConfig::from_media_options(&options)?;
        let e2ee_provider = if e2ee_cfg.enabled {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            shared.e2ee.configure(e2ee_cfg.clone())?;
            Some(build_livekit_key_provider(&e2ee_cfg, &shared.e2ee)?)
        } else {
            if let Ok(mut shared) = self.shared.lock() {
                let _ = shared.e2ee.configure(E2eeConfig::disabled());
            }
            None
        };

        if let Ok(mut shared) = self.shared.lock() {
            shared.reset_uplink();
            shared.state = VoiceConnectionState::Connecting;
            shared.options = options.clone();
        }

        let mix_auto_subscribe_off = self
            .audio_mix
            .lock()
            .ok()
            .is_some_and(|am| am.coordinator.effective_mode() == DownlinkAudioMode::Mixed);
        let mut room_options = RoomOptions::default();
        room_options.auto_subscribe = if mix_auto_subscribe_off {
            false
        } else {
            self.config.auto_subscribe
        };
        room_options.dynacast = self.config.dynacast;
        room_options.connect_timeout = Duration::from_millis(self.config.connect_timeout_ms);
        apply_media_options_to_room_options(&mut room_options, &options);
        if let Some(provider) = &e2ee_provider {
            room_options.encryption = Some(E2eeOptions {
                encryption_type: EncryptionType::Gcm,
                key_provider: provider.clone(),
            });
        }

        let (room, events) = match Room::connect(&params.url, &params.token, room_options).await {
            Ok(pair) => pair,
            Err(err) => {
                if let Some(provider) = &e2ee_provider {
                    let pids = self
                        .shared
                        .lock()
                        .map(|s| s.e2ee.participant_ids())
                        .unwrap_or_default();
                    zeroize_livekit_key_provider(provider, &e2ee_cfg, &pids);
                }
                if let Ok(mut shared) = self.shared.lock() {
                    shared.options.e2ee_enabled = false;
                    shared.options.e2ee_mode = "none".to_string();
                    shared.options.e2ee_config = None;
                    shared.e2ee.clear_and_zeroize();
                    shared.state = VoiceConnectionState::Failed {
                        reason: err.to_string(),
                    };
                }
                return Err(VoiceError::Transport(err.to_string()));
            }
        };

        if e2ee_cfg.enabled {
            room.e2ee_manager().set_enabled(true);
        }
        self.e2ee_key_provider = e2ee_provider;

        let room = Arc::new(room);
        let stream_split = params.stream_split;
        self.disconnect_stream_room_async().await;

        let mut initial_remote_audio = Vec::new();
        let mut initial_mix_actions = Vec::new();
        let local_p = room.local_participant();
        let local_id = if !params.identity.is_empty() {
            params.identity.clone()
        } else {
            local_p.identity().0
        };
        if let Ok(mut am) = self.audio_mix.lock() {
            am.coordinator.set_own_identity(local_id.clone());
            if e2ee_cfg.enabled || options.e2ee_enabled || options.e2ee_mode != "none" {
                let now_ms = am.now_ms();
                let actions = am.coordinator.enforce_e2ee_lock(now_ms);
                am.pending_actions.extend(actions.iter().cloned());
                initial_mix_actions.extend(actions);
            }
        }

        // Seed participant roster and already-subscribed remote audio tracks
        // from the joined room snapshot (excluding hidden `mumbo-mixer`).
        {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            shared.participants.clear();
            let local_name = if !params.display_name.is_empty() {
                params.display_name.clone()
            } else {
                local_p.name()
            };
            shared.upsert_participant(ParticipantState {
                identity: local_id,
                display_name: local_name,
                is_muted: options.muted,
                is_speaking: false,
                is_deafened: options.deafened,
                audio_level: 0.0,
            });
            for (_, remote) in room.remote_participants() {
                let remote_id = remote.identity().0;
                let (is_mixer, expected_mix_name, router_snapshot) = self
                    .audio_mix
                    .lock()
                    .ok()
                    .map(|am| {
                        (
                            am.is_hidden_mixer(&remote_id),
                            am.coordinator.mix_track_name(),
                            am.coordinator.router(),
                        )
                    })
                    .unwrap_or_else(|| {
                        (
                            is_mixer_identity(&remote_id, DEFAULT_MIXER_IDENTITY),
                            String::new(),
                            AudioMixSubscriptionRouter::default(),
                        )
                    });
                if is_mixer {
                    if let Ok(mut am) = self.audio_mix.lock() {
                        let now_ms = am.now_ms();
                        initial_mix_actions.extend(
                            am.handle_event(AudioMixEvent::MixerPresence { present: true }, now_ms),
                        );
                    }
                    for (sid, publication) in remote.track_publications() {
                        if publication.kind() != TrackKind::Audio {
                            continue;
                        }
                        if !expected_mix_name.is_empty() && publication.name() == expected_mix_name
                        {
                            if let Ok(mut am) = self.audio_mix.lock() {
                                let now_ms = am.now_ms();
                                initial_mix_actions.extend(am.handle_event(
                                    AudioMixEvent::MixTrackPublished {
                                        sid: sid.to_string(),
                                    },
                                    now_ms,
                                ));
                            }
                        }
                        let remote_pub = RemoteAudioPublication {
                            participant_identity: remote_id.clone(),
                            track_name: publication.name(),
                            source: map_livekit_audio_source(publication.source()),
                            is_muted: publication.is_muted(),
                        };
                        if let Some(RemoteTrack::Audio(audio_track)) = publication.track() {
                            if router_snapshot.decide(&remote_pub).decision
                                == SubscriptionDecision::Subscribe
                            {
                                initial_remote_audio.push((
                                    sid.to_string(),
                                    MIX_TRACK_INTERNAL_PARTICIPANT_KEY.to_string(),
                                    audio_track,
                                ));
                                if let Ok(mut am) = self.audio_mix.lock() {
                                    let now_ms = am.now_ms();
                                    initial_mix_actions.extend(
                                        am.handle_event(AudioMixEvent::MixTrackSubscribed, now_ms),
                                    );
                                }
                            } else {
                                publication.set_subscribed(false);
                            }
                        }
                    }
                    continue;
                }
                shared.upsert_participant(ParticipantState {
                    identity: remote_id.clone(),
                    display_name: remote.name(),
                    is_muted: false,
                    is_speaking: remote.is_speaking(),
                    is_deafened: false,
                    audio_level: remote.audio_level(),
                });
                if let Ok(mut am) = self.audio_mix.lock() {
                    let now_ms = am.now_ms();
                    initial_mix_actions.extend(am.handle_event(
                        AudioMixEvent::RemoteParticipantJoined {
                            identity: remote_id.clone(),
                        },
                        now_ms,
                    ));
                }
                for (sid, publication) in remote.track_publications() {
                    if stream_split && publication.source() == TrackSource::ScreenshareAudio {
                        continue;
                    }
                    if let Some(RemoteTrack::Audio(audio_track)) = publication.track() {
                        let remote_pub = RemoteAudioPublication {
                            participant_identity: remote_id.clone(),
                            track_name: publication.name(),
                            source: map_livekit_audio_source(publication.source()),
                            is_muted: publication.is_muted(),
                        };
                        if router_snapshot.decide(&remote_pub).decision
                            == SubscriptionDecision::Subscribe
                        {
                            initial_remote_audio.push((
                                sid.to_string(),
                                remote_id.clone(),
                                audio_track,
                            ));
                            if publication.source() == TrackSource::Microphone {
                                if let Ok(mut am) = self.audio_mix.lock() {
                                    let now_ms = am.now_ms();
                                    initial_mix_actions.extend(am.handle_event(
                                        AudioMixEvent::DirectTrackSubscribed {
                                            identity: remote_id.clone(),
                                        },
                                        now_ms,
                                    ));
                                }
                            }
                        } else {
                            publication.set_subscribed(false);
                        }
                    }
                }
            }
            shared.options = options.clone();
            shared.refresh_active_aec_mode();
            shared.input_gate.sync_options(&options);
            shared
                .input_gate
                .set_post_vad_agc_enabled(options.effective_post_vad_agc());
            shared.stream_split = stream_split;
            shared.active_join = Some(params);
            shared.qos = None;
            shared.reconnect_attempt = 0;
            shared.transmitting = false;
            shared.channel_switch_validator.reset();
            shared.channel_switch_inbox.clear();
            shared.state = VoiceConnectionState::Connected;
        }

        self.stream_split.store(stream_split, Ordering::Release);

        // Register inbound `mumbo.channel.switch` PerformRpc handler backed by #219 validator.
        let rpc_shared = Arc::clone(&self.shared);
        room.local_participant().register_rpc_method(
            self.config.fast_switch_rpc_method.clone(),
            move |data: RpcInvocationData| {
                let shared = Arc::clone(&rpc_shared);
                Box::pin(async move {
                    handle_inbound_channel_switch_rpc(
                        &shared,
                        data.caller_identity.as_str(),
                        &data.request_id,
                        &data.payload,
                        current_unix_ms(),
                    )
                })
            },
        );

        self.session_active.store(true, Ordering::Release);
        self.remote_audio.reset_for_session(options.deafened);
        let initial_router = self
            .audio_mix
            .lock()
            .ok()
            .map(|am| am.coordinator.router())
            .unwrap_or_default();
        self.video_stage.scan_room_publications_filtered_routed(
            &room,
            !stream_split,
            Some(&initial_router),
        );
        apply_audio_mix_room_actions(&room, &initial_router, &initial_mix_actions);
        self.sync_local_meter_suppression();

        for (track_sid, participant_id, audio_track) in initial_remote_audio {
            subscribe_livekit_audio_track(
                track_sid,
                participant_id,
                audio_track,
                &self.shared,
                &self.session_active,
                &self.platform_audio,
                &self.remote_audio,
            );
        }

        let new_room_gen = self.room_generation.fetch_add(1, Ordering::AcqRel) + 1;
        let (qos_cancel_tx, qos_cancel_rx) = watch::channel(false);
        let qos_task = tokio::spawn(run_qos_stats_poll_loop(
            Arc::clone(&room),
            Arc::clone(&self.local_audio_track),
            Arc::clone(&self.shared),
            Arc::clone(&self.session_active),
            qos_cancel_rx,
            new_room_gen,
            Arc::clone(&self.room_generation),
        ));

        let event_task = tokio::spawn(run_room_event_loop(
            events,
            RoomEventLoopContext {
                room: Some(Arc::clone(&room)),
                shared: Arc::clone(&self.shared),
                session_active: Arc::clone(&self.session_active),
                platform_audio: Arc::clone(&self.platform_audio),
                remote_audio: Arc::clone(&self.remote_audio),
                local_meter: Arc::clone(&self.local_meter),
                local_input_monitor_meter: Arc::clone(&self.local_input_monitor_meter),
                local_meter_suppressed: Arc::clone(&self.local_meter_suppressed),
                expected_room_gen: new_room_gen,
                room_generation: Arc::clone(&self.room_generation),
                switch_coordinator: Arc::clone(&self.switch_coordinator),
                video_stage: Arc::clone(&self.video_stage),
                stream_split: Arc::clone(&self.stream_split),
                stream_audio_sids: Arc::clone(&self.stream_room.audio_sids),
                audio_mix: Arc::clone(&self.audio_mix),
            },
        ));

        self.room = Some(room);
        self.event_task = Some(event_task);
        self.qos_cancel_tx = Some(qos_cancel_tx);
        self.qos_task = Some(qos_task);
        Ok(())
    }

    /// Synchronous wrapper around [`Self::switch_channel_warm_async`].
    pub fn switch_channel_warm(
        &mut self,
        generation: u64,
        mut params: VoiceJoinParams,
        options: VoiceMediaOptions,
    ) -> Result<bool, VoiceError> {
        let handle = match self.ensure_runtime_handle() {
            Ok(h) => h,
            Err(err) => {
                zeroize_string(&mut params.token);
                self.fail_warm_switch(generation, &err.to_string());
                return Err(err);
            }
        };
        handle.block_on(self.switch_channel_warm_async(generation, params, options))
    }

    /// Performs a generation-fenced channel switch.
    ///
    /// On same-server switches (`is_same_server_origin` matches the active URL),
    /// retains `PlatformAudio` warm without calling `take_and_stop_platform_audio`,
    /// bumps `room_generation` to fence late events from the detached room, and
    /// spawns `old_room.close().await` asynchronously on the Tokio runtime.
    ///
    /// On cross-server switches, performs full cold teardown (including
    /// `take_and_stop_platform_audio`, E2EE volatile zeroization, and
    /// `SharedRoomState::clear_session`).
    ///
    /// Returns `Ok(false)` as a safe no-op if `generation` is stale or cancelled.
    /// `params.token` is always scrubbed via `zeroize_string` on every exit path.
    pub async fn switch_channel_warm_async(
        &mut self,
        generation: u64,
        mut params: VoiceJoinParams,
        mut options: VoiceMediaOptions,
    ) -> Result<bool, VoiceError> {
        if !self.is_switch_generation_current(generation) {
            zeroize_string(&mut params.token);
            return Ok(false);
        }

        self.stop_loopback_async().await;
        self.mic_preview.force_stop();

        if !self.is_switch_generation_current(generation) {
            zeroize_string(&mut params.token);
            return Ok(false);
        }

        if let Err(err) = self.config.validate() {
            zeroize_string(&mut params.token);
            let msg = sanitize_switch_error(&err.to_string());
            self.fail_warm_switch(generation, &msg);
            return Err(err);
        }
        if let Err(err) = validate_join_params(&params) {
            zeroize_string(&mut params.token);
            let msg = sanitize_switch_error(&err.to_string());
            self.fail_warm_switch(generation, &msg);
            return Err(err);
        }

        let (
            active_url,
            active_room_name,
            was_connected,
            was_transmitting,
            was_recording,
            prev_deafened,
            prev_muted,
        ) = {
            let snap = self.shared.lock().map_err(|_| ()).map(|shared| {
                (
                    shared.active_join.as_ref().map(|j| j.url.clone()),
                    shared.active_join.as_ref().map(|j| j.room_name.clone()),
                    matches!(shared.state, VoiceConnectionState::Connected),
                    shared.transmitting,
                    shared.recording_active,
                    shared.options.deafened,
                    shared.options.muted,
                )
            });
            match snap {
                Ok(values) => values,
                Err(_) => {
                    zeroize_string(&mut params.token);
                    let msg = "state lock poisoned".to_string();
                    self.fail_warm_switch(generation, &msg);
                    return Err(VoiceError::Transport(msg));
                }
            }
        };

        let had_active_room = self.room.is_some() || active_room_name.is_some();
        let same_server = was_connected
            && self.room.is_some()
            && active_url
                .as_deref()
                .is_some_and(|cur| is_same_server_origin(cur, &params.url));
        let changing_room =
            active_room_name.as_deref() != Some(params.room_name.as_str()) || !same_server;

        if same_server {
            options.deafened |= prev_deafened;
            options.muted |= prev_muted || options.deafened;
        } else {
            options.muted |= options.deafened;
        }

        let e2ee_cfg = match E2eeConfig::from_media_options(&options) {
            Ok(cfg) => cfg,
            Err(err) => {
                zeroize_string(&mut params.token);
                let msg = sanitize_switch_error(&err.to_string());
                self.fail_warm_switch(generation, &msg);
                return Err(err);
            }
        };

        // Never carry stale E2EE key material across distinct rooms (same-server
        // or cross-server). Zeroize old keys and fail closed when target requires E2EE.
        if had_active_room && changing_room {
            self.clear_e2ee_keys();
            if e2ee_cfg.enabled {
                zeroize_string(&mut params.token);
                let msg = "target room requires fresh E2EE key material".to_string();
                self.fail_warm_switch(generation, &msg);
                return Err(VoiceError::Unsupported(msg));
            }
        }

        let e2ee_provider = if e2ee_cfg.enabled {
            let build_res = (|| -> Result<KeyProvider, VoiceError> {
                let mut shared = self
                    .shared
                    .lock()
                    .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
                shared.e2ee.configure(e2ee_cfg.clone())?;
                build_livekit_key_provider(&e2ee_cfg, &shared.e2ee)
            })();
            match build_res {
                Ok(provider) => Some(provider),
                Err(err) => {
                    zeroize_string(&mut params.token);
                    let msg = sanitize_switch_error(&err.to_string());
                    self.fail_warm_switch(generation, &msg);
                    return Err(err);
                }
            }
        } else {
            if let Ok(mut shared) = self.shared.lock() {
                let _ = shared.e2ee.configure(E2eeConfig::disabled());
            }
            None
        };

        if !self.advance_warm_switch(
            generation,
            ChannelSwitchPhase::ConnectingMedia,
            0.35,
            same_server,
        ) {
            zeroize_string(&mut params.token);
            if let Some(provider) = &e2ee_provider {
                let pids = self
                    .shared
                    .lock()
                    .map(|s| s.e2ee.participant_ids())
                    .unwrap_or_default();
                zeroize_livekit_key_provider(provider, &e2ee_cfg, &pids);
            }
            return Ok(false);
        }

        // Track whether we tore down/detached an active room so late cancel cleans up safely.
        let mut detached_old_room = false;
        let (active_stream_node_id, active_stream_room_name) = self.stream_room.active_target();
        let teardown_stream_room = should_teardown_stream_room_on_switch(
            same_server,
            &params,
            active_stream_node_id.as_deref(),
            active_stream_room_name.as_deref(),
        );
        if teardown_stream_room {
            self.disconnect_stream_room_async().await;
        }
        let target_stream_split = params.stream_split;

        if same_server {
            // Warm same-server path: retain PlatformAudio without calling
            // take_and_stop_platform_audio, fence old loops, detach old room,
            // and spawn old_room.close().await asynchronously on Tokio.
            detached_old_room = true;
            self.room_generation.fetch_add(1, Ordering::AcqRel);
            self.session_active.store(false, Ordering::Release);
            if let Some(tx) = self.qos_cancel_tx.take() {
                let _ = tx.send(true);
            }
            if let Some(task) = self.qos_task.take() {
                task.abort();
            }
            self.stop_local_audio_meter();
            if teardown_stream_room {
                self.video_stage
                    .reset_session_async(self.room.as_ref())
                    .await;
                let _ = self.remote_audio.clear_all(true);
            } else {
                self.video_stage
                    .reset_primary_room_tracks_async(self.room.as_ref())
                    .await;
                let excluded = self.stream_room.audio_sids.lock().ok().map(|s| s.clone());
                let _ = self.remote_audio.clear_all_except(false, excluded.as_ref());
            }
            if let Ok(mut track_slot) = self.local_audio_track.lock() {
                *track_slot = None;
            }
            self.local_audio_pub = None;

            if let Some(task) = self.event_task.take() {
                task.abort();
            }
            if let Some(old_room) = self.room.take() {
                old_room
                    .local_participant()
                    .unregister_rpc_method(self.config.fast_switch_rpc_method.clone());
                self.spawn_detached_room_close(old_room);
            }
            if let Ok(mut shared) = self.shared.lock() {
                shared.prepare_same_server_uplink(&params.identity, &options);
                if let Some(mut old_join) = shared.active_join.take() {
                    zeroize_string(&mut old_join.token);
                }
                shared.participants.clear();
                shared.server_speakers.clear();
                shared.qos = None;
                shared.transmitting = false;
                shared.channel_switch_validator.reset();
                shared.channel_switch_inbox.clear();
                shared.state = VoiceConnectionState::Connecting;
                shared.options = options.clone();
            }
        } else {
            // Cross-server (or initial cold) path: full cold teardown before connecting.
            if had_active_room {
                detached_old_room = true;
                self.room_generation.fetch_add(1, Ordering::AcqRel);
                self.session_active.store(false, Ordering::Release);
                if let Some(tx) = self.qos_cancel_tx.take() {
                    let _ = tx.send(true);
                }
                if let Some(task) = self.qos_task.take() {
                    task.abort();
                    let _ = task.await;
                }
                self.stop_local_audio_meter();
                self.video_stage
                    .reset_session_async(self.room.as_ref())
                    .await;
                let _ = self.remote_audio.clear_all(true);
                if let Ok(mut track_slot) = self.local_audio_track.lock() {
                    *track_slot = None;
                }
                take_and_stop_platform_audio(&self.platform_audio);
                if let Some(room) = &self.room {
                    room.local_participant()
                        .unregister_rpc_method(self.config.fast_switch_rpc_method.clone());
                }
                if let Some(pub_track) = self.local_audio_pub.take() {
                    if let Some(room) = &self.room {
                        let _ = room
                            .local_participant()
                            .unpublish_track(&pub_track.sid())
                            .await;
                    }
                }
                if let Some(task) = self.event_task.take() {
                    task.abort();
                    let _ = task.await;
                }
                self.clear_e2ee_keys();
                if let Some(old_room) = self.room.take() {
                    let _ = old_room.close().await;
                }
                if let Ok(mut shared) = self.shared.lock() {
                    shared.clear_session();
                    shared.state = VoiceConnectionState::Connecting;
                    shared.options = options.clone();
                }
            } else if let Ok(mut shared) = self.shared.lock() {
                shared.state = VoiceConnectionState::Connecting;
                shared.options = options.clone();
            }
        }

        let mix_auto_subscribe_off = self
            .audio_mix
            .lock()
            .ok()
            .is_some_and(|am| am.coordinator.effective_mode() == DownlinkAudioMode::Mixed);
        let mut room_options = RoomOptions::default();
        room_options.auto_subscribe = if mix_auto_subscribe_off {
            false
        } else {
            self.config.auto_subscribe
        };
        room_options.dynacast = self.config.dynacast;
        room_options.connect_timeout = Duration::from_millis(self.config.connect_timeout_ms);
        apply_media_options_to_room_options(&mut room_options, &options);
        if let Some(provider) = &e2ee_provider {
            room_options.encryption = Some(E2eeOptions {
                encryption_type: EncryptionType::Gcm,
                key_provider: provider.clone(),
            });
        }

        let connect_res = Room::connect(&params.url, &params.token, room_options).await;
        zeroize_string(&mut params.token);

        if !self.is_switch_generation_current(generation) {
            if let Ok((stale_room, _)) = connect_res {
                self.spawn_detached_room_close(Arc::new(stale_room));
            }
            if let Some(provider) = &e2ee_provider {
                let pids = self
                    .shared
                    .lock()
                    .map(|s| s.e2ee.participant_ids())
                    .unwrap_or_default();
                zeroize_livekit_key_provider(provider, &e2ee_cfg, &pids);
            }
            if detached_old_room {
                self.disconnect_stream_room_async().await;
                let _ = self.remote_audio.clear_all(true);
                self.stream_split.store(false, Ordering::Release);
                take_and_stop_platform_audio(&self.platform_audio);
                if let Ok(mut shared) = self.shared.lock() {
                    shared.clear_session();
                }
                if let Ok(mut am) = self.audio_mix.lock() {
                    am.reset("");
                }
            }
            return Ok(false);
        }

        let (room, events) = match connect_res {
            Ok(pair) => pair,
            Err(err) => {
                let reason = sanitize_switch_error(&err.to_string());
                if let Some(provider) = &e2ee_provider {
                    let pids = self
                        .shared
                        .lock()
                        .map(|s| s.e2ee.participant_ids())
                        .unwrap_or_default();
                    zeroize_livekit_key_provider(provider, &e2ee_cfg, &pids);
                }
                self.disconnect_stream_room_async().await;
                let _ = self.remote_audio.clear_all(true);
                self.stream_split.store(false, Ordering::Release);
                take_and_stop_platform_audio(&self.platform_audio);
                if let Ok(mut shared) = self.shared.lock() {
                    shared.clear_platform_audio_state();
                    shared.options.e2ee_enabled = false;
                    shared.options.e2ee_mode = "none".to_string();
                    shared.options.e2ee_config = None;
                    shared.e2ee.clear_and_zeroize();
                    shared.recording_active = false;
                    shared.state = VoiceConnectionState::Failed {
                        reason: reason.clone(),
                    };
                }
                if let Ok(mut am) = self.audio_mix.lock() {
                    am.reset("");
                }
                self.fail_warm_switch(generation, &reason);
                return Err(VoiceError::Transport(reason));
            }
        };

        if e2ee_cfg.enabled {
            room.e2ee_manager().set_enabled(true);
        }
        self.e2ee_key_provider = e2ee_provider;

        let room = Arc::new(room);
        if !self.advance_warm_switch(
            generation,
            ChannelSwitchPhase::Finalizing,
            0.75,
            same_server,
        ) {
            self.clear_e2ee_keys();
            self.spawn_detached_room_close(room);
            self.disconnect_stream_room_async().await;
            let _ = self.remote_audio.clear_all(true);
            self.stream_split.store(false, Ordering::Release);
            take_and_stop_platform_audio(&self.platform_audio);
            if let Ok(mut shared) = self.shared.lock() {
                shared.clear_session();
            }
            if let Ok(mut am) = self.audio_mix.lock() {
                am.reset("");
            }
            return Ok(false);
        }

        let mut initial_remote_audio = Vec::new();
        let mut initial_mix_actions = Vec::new();
        let local_p = room.local_participant();
        let local_id = if !params.identity.is_empty() {
            params.identity.clone()
        } else {
            local_p.identity().0
        };
        if let Ok(mut am) = self.audio_mix.lock() {
            am.reset(&local_id);
            if e2ee_cfg.enabled || options.e2ee_enabled || options.e2ee_mode != "none" {
                let now_ms = am.now_ms();
                let actions = am.coordinator.enforce_e2ee_lock(now_ms);
                am.pending_actions.extend(actions.iter().cloned());
                initial_mix_actions.extend(actions);
            }
        }
        {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            shared.participants.clear();
            let local_name = if !params.display_name.is_empty() {
                params.display_name.clone()
            } else {
                local_p.name()
            };
            shared.upsert_participant(ParticipantState {
                identity: local_id,
                display_name: local_name,
                is_muted: options.muted,
                is_speaking: false,
                is_deafened: options.deafened,
                audio_level: 0.0,
            });
            for (_, remote) in room.remote_participants() {
                let remote_id = remote.identity().0;
                let (is_mixer, expected_mix_name, router_snapshot) = self
                    .audio_mix
                    .lock()
                    .ok()
                    .map(|am| {
                        (
                            am.is_hidden_mixer(&remote_id),
                            am.coordinator.mix_track_name(),
                            am.coordinator.router(),
                        )
                    })
                    .unwrap_or_else(|| {
                        (
                            is_mixer_identity(&remote_id, DEFAULT_MIXER_IDENTITY),
                            String::new(),
                            AudioMixSubscriptionRouter::default(),
                        )
                    });
                if is_mixer {
                    if let Ok(mut am) = self.audio_mix.lock() {
                        let now_ms = am.now_ms();
                        initial_mix_actions.extend(
                            am.handle_event(AudioMixEvent::MixerPresence { present: true }, now_ms),
                        );
                    }
                    for (sid, publication) in remote.track_publications() {
                        if publication.kind() != TrackKind::Audio {
                            continue;
                        }
                        if !expected_mix_name.is_empty() && publication.name() == expected_mix_name
                        {
                            if let Ok(mut am) = self.audio_mix.lock() {
                                let now_ms = am.now_ms();
                                initial_mix_actions.extend(am.handle_event(
                                    AudioMixEvent::MixTrackPublished {
                                        sid: sid.to_string(),
                                    },
                                    now_ms,
                                ));
                            }
                        }
                        let remote_pub = RemoteAudioPublication {
                            participant_identity: remote_id.clone(),
                            track_name: publication.name(),
                            source: map_livekit_audio_source(publication.source()),
                            is_muted: publication.is_muted(),
                        };
                        if let Some(RemoteTrack::Audio(audio_track)) = publication.track() {
                            if router_snapshot.decide(&remote_pub).decision
                                == SubscriptionDecision::Subscribe
                            {
                                initial_remote_audio.push((
                                    sid.to_string(),
                                    MIX_TRACK_INTERNAL_PARTICIPANT_KEY.to_string(),
                                    audio_track,
                                ));
                                if let Ok(mut am) = self.audio_mix.lock() {
                                    let now_ms = am.now_ms();
                                    initial_mix_actions.extend(
                                        am.handle_event(AudioMixEvent::MixTrackSubscribed, now_ms),
                                    );
                                }
                            } else {
                                publication.set_subscribed(false);
                            }
                        }
                    }
                    continue;
                }
                shared.upsert_participant(ParticipantState {
                    identity: remote_id.clone(),
                    display_name: remote.name(),
                    is_muted: false,
                    is_speaking: remote.is_speaking(),
                    is_deafened: false,
                    audio_level: remote.audio_level(),
                });
                if let Ok(mut am) = self.audio_mix.lock() {
                    let now_ms = am.now_ms();
                    initial_mix_actions.extend(am.handle_event(
                        AudioMixEvent::RemoteParticipantJoined {
                            identity: remote_id.clone(),
                        },
                        now_ms,
                    ));
                }
                for (sid, publication) in remote.track_publications() {
                    if target_stream_split && publication.source() == TrackSource::ScreenshareAudio
                    {
                        continue;
                    }
                    if let Some(RemoteTrack::Audio(audio_track)) = publication.track() {
                        let remote_pub = RemoteAudioPublication {
                            participant_identity: remote_id.clone(),
                            track_name: publication.name(),
                            source: map_livekit_audio_source(publication.source()),
                            is_muted: publication.is_muted(),
                        };
                        if router_snapshot.decide(&remote_pub).decision
                            == SubscriptionDecision::Subscribe
                        {
                            initial_remote_audio.push((
                                sid.to_string(),
                                remote_id.clone(),
                                audio_track,
                            ));
                            if publication.source() == TrackSource::Microphone {
                                if let Ok(mut am) = self.audio_mix.lock() {
                                    let now_ms = am.now_ms();
                                    initial_mix_actions.extend(am.handle_event(
                                        AudioMixEvent::DirectTrackSubscribed {
                                            identity: remote_id.clone(),
                                        },
                                        now_ms,
                                    ));
                                }
                            }
                        } else {
                            publication.set_subscribed(false);
                        }
                    }
                }
            }
            shared.options = options.clone();
            shared.refresh_active_aec_mode();
            shared.input_gate.sync_options(&options);
            shared
                .input_gate
                .set_post_vad_agc_enabled(options.effective_post_vad_agc());
            shared.stream_split = target_stream_split;
            shared.active_join = Some(params);
            shared.qos = None;
            shared.reconnect_attempt = 0;
            shared.transmitting = false;
            shared.recording_active = same_server && was_recording;
            shared.channel_switch_validator.reset();
            shared.channel_switch_inbox.clear();
            shared.state = VoiceConnectionState::Connected;
        }
        self.stream_split
            .store(target_stream_split, Ordering::Release);

        let rpc_shared = Arc::clone(&self.shared);
        room.local_participant().register_rpc_method(
            self.config.fast_switch_rpc_method.clone(),
            move |data: RpcInvocationData| {
                let shared = Arc::clone(&rpc_shared);
                Box::pin(async move {
                    handle_inbound_channel_switch_rpc(
                        &shared,
                        data.caller_identity.as_str(),
                        &data.request_id,
                        &data.payload,
                        current_unix_ms(),
                    )
                })
            },
        );

        let new_room_gen = self.room_generation.fetch_add(1, Ordering::AcqRel) + 1;
        self.session_active.store(true, Ordering::Release);
        if teardown_stream_room {
            self.remote_audio.reset_for_session(options.deafened);
        } else {
            let excluded = self.stream_room.audio_sids.lock().ok().map(|s| s.clone());
            self.remote_audio
                .reset_for_session_except(options.deafened, excluded.as_ref());
        }
        let warm_router = self
            .audio_mix
            .lock()
            .ok()
            .map(|am| am.coordinator.router())
            .unwrap_or_default();
        self.video_stage.scan_room_publications_filtered_routed(
            &room,
            !target_stream_split,
            Some(&warm_router),
        );
        apply_audio_mix_room_actions(&room, &warm_router, &initial_mix_actions);
        self.sync_local_meter_suppression();

        for (track_sid, participant_id, audio_track) in initial_remote_audio {
            subscribe_livekit_audio_track(
                track_sid,
                participant_id,
                audio_track,
                &self.shared,
                &self.session_active,
                &self.platform_audio,
                &self.remote_audio,
            );
        }

        let (qos_cancel_tx, qos_cancel_rx) = watch::channel(false);
        let qos_task = tokio::spawn(run_qos_stats_poll_loop(
            Arc::clone(&room),
            Arc::clone(&self.local_audio_track),
            Arc::clone(&self.shared),
            Arc::clone(&self.session_active),
            qos_cancel_rx,
            new_room_gen,
            Arc::clone(&self.room_generation),
        ));

        let event_task = tokio::spawn(run_room_event_loop(
            events,
            RoomEventLoopContext {
                room: Some(Arc::clone(&room)),
                shared: Arc::clone(&self.shared),
                session_active: Arc::clone(&self.session_active),
                platform_audio: Arc::clone(&self.platform_audio),
                remote_audio: Arc::clone(&self.remote_audio),
                local_meter: Arc::clone(&self.local_meter),
                local_input_monitor_meter: Arc::clone(&self.local_input_monitor_meter),
                local_meter_suppressed: Arc::clone(&self.local_meter_suppressed),
                expected_room_gen: new_room_gen,
                room_generation: Arc::clone(&self.room_generation),
                switch_coordinator: Arc::clone(&self.switch_coordinator),
                video_stage: Arc::clone(&self.video_stage),
                stream_split: Arc::clone(&self.stream_split),
                stream_audio_sids: Arc::clone(&self.stream_room.audio_sids),
                audio_mix: Arc::clone(&self.audio_mix),
            },
        ));

        self.room = Some(Arc::clone(&room));
        self.event_task = Some(event_task);
        self.qos_cancel_tx = Some(qos_cancel_tx);
        self.qos_task = Some(qos_task);

        // Reuse the warm PlatformAudio::rtc_source() to republish the mic track
        // when the user was actively transmitting and remains unmuted/undeafened.
        if same_server && was_transmitting && !options.muted && !options.deafened {
            match self.ensure_microphone_published(&room, &options).await {
                Ok(()) => {
                    let already_recording = self
                        .shared
                        .lock()
                        .map(|s| s.recording_active)
                        .unwrap_or(false);
                    if !already_recording {
                        if let Some(audio) = clone_platform_audio(&self.platform_audio) {
                            if run_on_mta_audio_thread("start_recording", move || {
                                audio.start_recording().map_err(|e| {
                                    VoiceError::Transport(format!("start_recording failed: {e}"))
                                })
                            })
                            .is_ok()
                            {
                                if let Ok(mut shared) = self.shared.lock() {
                                    shared.recording_active = true;
                                }
                            }
                        }
                    }
                    self.set_local_pub_muted(false);
                    if let Ok(mut shared) = self.shared.lock() {
                        shared.transmitting = true;
                        shared.sync_local_participant();
                    }
                    self.sync_local_meter_suppression();
                }
                Err(err) => {
                    eprintln!("[mumbo-voice] warm switch microphone republish failed: {err}");
                }
            }
        }

        self.complete_warm_switch(generation, same_server);
        Ok(true)
    }

    /// Disconnects from the active LiveKit room and releases audio playback and
    /// microphone capture resources.
    pub async fn disconnect_async(&mut self) -> Result<(), VoiceError> {
        self.stop_loopback_async().await;
        let is_disconnected = self
            .shared
            .lock()
            .map(|s| matches!(s.state, VoiceConnectionState::Disconnected))
            .unwrap_or(true);
        if is_disconnected && self.room.is_none() && self.stream_room.room.is_none() {
            return Err(VoiceError::NotConnected);
        }

        self.room_generation.fetch_add(1, Ordering::AcqRel);
        self.disconnect_stream_room_async().await;
        self.stream_split.store(false, Ordering::Release);
        if let Ok(mut coord) = self.switch_coordinator.lock() {
            coord.invalidate_for_disconnect();
        }
        self.session_active.store(false, Ordering::Release);
        if let Some(tx) = self.qos_cancel_tx.take() {
            let _ = tx.send(true);
        }
        if let Some(task) = self.qos_task.take() {
            task.abort();
            let _ = task.await;
        }
        self.stop_local_audio_meter();
        self.video_stage
            .reset_session_async(self.room.as_ref())
            .await;
        let _ = self.remote_audio.clear_all(true);

        self.stop_noise_suppression();
        // Stop recording and drop local audio resources before closing the room.
        if let Ok(mut track_slot) = self.local_audio_track.lock() {
            *track_slot = None;
        }
        take_and_stop_platform_audio(&self.platform_audio);

        if let Some(room) = &self.room {
            room.local_participant()
                .unregister_rpc_method(self.config.fast_switch_rpc_method.clone());
        }

        if let Some(pub_track) = self.local_audio_pub.take() {
            if let Some(room) = &self.room {
                let _ = room
                    .local_participant()
                    .unpublish_track(&pub_track.sid())
                    .await;
            }
        }

        if let Some(task) = self.event_task.take() {
            task.abort();
            let _ = task.await;
        }

        self.clear_e2ee_keys();

        if let Some(room) = self.room.take() {
            let _ = room.close().await;
        }

        if let Ok(mut shared) = self.shared.lock() {
            shared.clear_session();
        }
        if let Ok(mut am) = self.audio_mix.lock() {
            am.reset("");
        }
        Ok(())
    }

    /// Controls local microphone transmission (PTT / VAD).
    ///
    /// When `transmitting` becomes `true` while connected and neither muted
    /// nor deafened, this lazily initializes [`PlatformAudio`], publishes a
    /// microphone track, and begins recording.
    pub async fn set_transmitting_async(&mut self, transmitting: bool) -> Result<(), VoiceError> {
        let (is_connected, options) = {
            let shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            (
                matches!(shared.state, VoiceConnectionState::Connected),
                shared.options.clone(),
            )
        };
        if !is_connected {
            return Err(VoiceError::NotConnected);
        }

        if self.loopback.uplink_paused {
            // Keep normal channel uplink paused while audio loopback monitoring is active.
            if let Ok(mut shared) = self.shared.lock() {
                shared.transmitting = false;
                shared.sync_local_participant();
            }
            self.sync_local_meter_suppression();
            return Ok(());
        }
        let effective = transmitting && !options.muted && !options.deafened;
        if effective {
            let room = self.room.clone().ok_or(VoiceError::NotConnected)?;
            let resume_bitrate = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?
                .take_resume_bitrate(Instant::now());
            if let (Some(target), Some(publication)) =
                (resume_bitrate, self.local_audio_pub.as_ref())
            {
                if publication.is_muted()
                    && publication.track().is_some()
                    && publication
                        .publish_options()
                        .audio_encoding
                        .is_some_and(|a| a.max_bitrate != target)
                {
                    // LiveKit removes the publication even when sender teardown
                    // fails. Discard its stats handle before trying a fresh publish.
                    let result = room
                        .local_participant()
                        .unpublish_track(&publication.sid())
                        .await;
                    self.local_audio_pub = None;
                    if let Ok(mut slot) = self.local_audio_track.lock() {
                        *slot = None;
                    }
                    result.map_err(|e| {
                        VoiceError::Transport(format!("unpublish_track failed: {e}"))
                    })?;
                }
            }
            self.ensure_microphone_published(&room, &options).await?;
            let already_recording = self
                .shared
                .lock()
                .map(|s| s.recording_active)
                .unwrap_or(false);
            if !already_recording {
                if let Some(audio) = clone_platform_audio(&self.platform_audio) {
                    run_on_mta_audio_thread("start_recording", move || {
                        audio.start_recording().map_err(|e| {
                            VoiceError::Transport(format!("start_recording failed: {e}"))
                        })
                    })?;
                    if let Ok(mut shared) = self.shared.lock() {
                        shared.recording_active = true;
                    }
                }
            }
            self.set_local_pub_muted(false);
        } else {
            // Keep WASAPI capture running while published to avoid restart latency,
            // dropped syllables, and device-open failures on PTT/VAD toggles.
            self.set_local_pub_muted(true);
        }

        if let Ok(mut shared) = self.shared.lock() {
            if shared.transmitting != effective {
                shared.reset_feedback();
            }
            shared.transmitting = effective;
            shared.sync_local_participant();
        }
        self.sync_local_meter_suppression();
        Ok(())
    }

    /// Synchronous wrapper around [`Self::set_transmitting_async`].
    pub fn set_transmitting(&mut self, transmitting: bool) -> Result<(), VoiceError> {
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.set_transmitting_async(transmitting))
    }

    async fn ensure_microphone_published(
        &mut self,
        room: &Arc<Room>,
        options: &VoiceMediaOptions,
    ) -> Result<(), VoiceError> {
        if self.local_audio_pub.is_some() {
            return Ok(());
        }
        let (preferred_input, preferred_output) = self
            .shared
            .lock()
            .map(|s| {
                (
                    s.selected_input_device_id.clone(),
                    s.selected_output_device_id.clone(),
                )
            })
            .unwrap_or((None, None));
        let audio = get_or_init_platform_audio(
            &self.platform_audio,
            &self.shared,
            &self.session_active,
            Some(options),
            preferred_input.as_deref(),
            preferred_output.as_deref(),
        )?;
        let audio_for_apm = audio.clone();
        let (effective_aec, effective_ns) = options.effective_voice_processing();
        // WebRTC pre-VAD capture AGC is unconditionally disabled so it never
        // attenuates continuous speech below the VAD threshold or pumps silence;
        // Mumbo runs speech-only post-VAD AGC inside `AudioTransmitGate`.
        // `prefer_hardware_processing` stays `false` on desktop so WebRTC uses
        // software AEC3 rather than OS communications hooks.
        let apm_opts = AudioProcessingOptions {
            echo_cancellation: effective_aec,
            noise_suppression: effective_ns,
            auto_gain_control: false,
            prefer_hardware_processing: false,
        };
        let _ = run_on_mta_audio_thread("configure_audio_processing", move || {
            let _ = audio_for_apm.configure_audio_processing(apm_opts);
            Ok(())
        });
        if let Ok(mut shared) = self.shared.lock() {
            shared.active_aec_mode =
                resolve_active_aec_mode(effective_aec, shared.hardware_aec_available);
        }

        self.start_noise_suppression();

        let track = LocalAudioTrack::create_audio_track("microphone", audio.rtc_source());
        let track_for_stats = track.clone();
        let publish_params = {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            shared.reset_feedback();
            shared.uplink.publish_params(options, Instant::now())
        };
        let publish_options = audio_publish_options_from_profile(&publish_params);
        let pub_track = room
            .local_participant()
            .publish_track(LocalTrack::Audio(track), publish_options)
            .await
            .map_err(|e| VoiceError::Transport(format!("publish_track failed: {e}")))?;
        if let Ok(mut slot) = self.local_audio_track.lock() {
            *slot = Some(track_for_stats);
        }
        // Do NOT attach `NativeAudioStream` to an `RtcAudioSource::Device` local
        // audio track: in `webrtc-sys` v0.4.2, `create_device_audio_track` uses
        // WebRTC's `LocalAudioSource`, whose `AddSink` never receives Platform ADM
        // capture PCM frames (and risks a null `AudioTrack` AV if creation failed).
        // `local_meter` remains active for future direct-capture PCM feeding and
        // falls back cleanly to `ActiveSpeakersChanged` when no PCM is observed.
        self.local_audio_pub = Some(pub_track);
        Ok(())
    }

    /// Performs a fast channel switch using LiveKit `PerformRpc`.
    pub async fn fast_switch_channel_async(
        &mut self,
        params: VoiceJoinParams,
    ) -> Result<(), VoiceError> {
        let is_connected = self
            .shared
            .lock()
            .map(|s| matches!(s.state, VoiceConnectionState::Connected))
            .unwrap_or(false);
        if !is_connected {
            return Err(VoiceError::NotConnected);
        }
        self.config.validate()?;
        validate_join_params(&params)?;

        let room = self.room.clone().ok_or(VoiceError::NotConnected)?;
        let payload = serde_json::json!({
            "channel_id": params.channel_id,
            "room_name": params.room_name,
        })
        .to_string();
        let timeout = Duration::from_millis(self.config.connect_timeout_ms);
        room.local_participant()
            .perform_rpc(PerformRpcData {
                destination_identity: params.identity.clone(),
                method: self.config.fast_switch_rpc_method.clone(),
                payload,
                response_timeout: timeout,
                max_round_trip_latency: timeout,
            })
            .await
            .map_err(|e| VoiceError::Transport(format!("fast switch RPC failed: {e}")))?;

        if let Ok(mut shared) = self.shared.lock() {
            let local = ParticipantState {
                identity: params.identity.clone(),
                display_name: params.display_name.clone(),
                is_muted: shared.options.muted,
                is_speaking: false,
                is_deafened: shared.options.deafened,
                audio_level: 0.0,
            };
            shared.active_join = Some(params);
            shared.participants = vec![local];
        }
        Ok(())
    }
}

impl Drop for LiveKitVoiceAdapter {
    fn drop(&mut self) {
        // Flip loopback inactive & abort worker tasks before releasing rooms/audio.
        self.loopback.active.store(false, Ordering::Release);
        if let Some(tx) = self.loopback.cancel_tx.take() {
            let _ = tx.send(true);
        }
        for task in self.loopback.tasks.drain(..) {
            task.abort();
        }
        self.loopback.ring.request_reset();
        self.loopback.meter.reset();
        let loopback_pub = self.loopback.pub_room.take();
        let loopback_sub = self.loopback.sub_room.take();
        if let Some(handle) = self
            .runtime_handle
            .as_ref()
            .or_else(|| self.owned_runtime.as_ref().map(Runtime::handle))
        {
            if let Some(sub_room) = loopback_sub {
                drop(handle.spawn(async move {
                    let _ = sub_room.close().await;
                }));
            }
            if let Some(pub_room) = loopback_pub {
                drop(handle.spawn(async move {
                    let _ = pub_room.close().await;
                }));
            }
        }
        self.room_generation.fetch_add(1, Ordering::AcqRel);
        if let Ok(mut coord) = self.switch_coordinator.lock() {
            coord.invalidate_for_disconnect();
        }
        self.session_active.store(false, Ordering::Release);
        if let Some(tx) = self.qos_cancel_tx.take() {
            let _ = tx.send(true);
        }
        if let Some(task) = self.qos_task.take() {
            task.abort();
        }
        self.stop_local_audio_meter();
        self.stop_noise_suppression();
        let rt_handle_opt = self
            .runtime_handle
            .as_ref()
            .or_else(|| self.owned_runtime.as_ref().map(Runtime::handle));
        self.stream_room
            .stream_generation
            .fetch_add(1, Ordering::AcqRel);
        if let Some(task) = self.stream_room.event_task.take() {
            task.abort();
        }
        if let Ok(mut sids) = self.stream_room.audio_sids.lock() {
            sids.clear();
        }
        let dropped_stream_room = self.stream_room.room.take();
        self.video_stage
            .reset_stream_room_tracks_sync(dropped_stream_room.clone(), rt_handle_opt);
        self.stream_room.clear_inner();
        if let (Some(room), Some(handle)) = (dropped_stream_room, rt_handle_opt) {
            drop(handle.spawn(async move {
                let _ = room.close().await;
            }));
        }
        self.stream_split.store(false, Ordering::Release);
        self.video_stage
            .reset_session_sync(self.room.clone(), rt_handle_opt);
        let _ = self.remote_audio.clear_all(true);
        if let Ok(mut slot) = self.local_audio_track.lock() {
            *slot = None;
        }
        take_and_stop_platform_audio(&self.platform_audio);
        if let Some(task) = self.event_task.take() {
            task.abort();
        }
        self.clear_e2ee_keys();
        if let Ok(mut shared) = self.shared.lock() {
            shared.clear_session();
        }
        if let Some(room) = self.room.take() {
            if let Some(handle) = self
                .runtime_handle
                .as_ref()
                .or_else(|| self.owned_runtime.as_ref().map(Runtime::handle))
            {
                drop(handle.spawn(async move {
                    let _ = room.close().await;
                }));
            }
        }
    }
}

async fn run_local_loopback_monitor_task(
    mut stream: NativeAudioStream,
    mut cancel_rx: watch::Receiver<bool>,
    active: Arc<AtomicBool>,
    deafened: Arc<AtomicBool>,
    gain_bits: Arc<std::sync::atomic::AtomicU32>,
    meter: Arc<AtomicAudioMeter>,
    meter_origin: Instant,
) {
    // Dedicated per-task buffer: never share `self.loopback.ring` across concurrent
    // Tokio tasks so strict SPSC invariants hold even during rapid track resubscribes.
    let mut scaled_buf = Vec::<i16>::new();
    loop {
        if !active.load(Ordering::Acquire) || *cancel_rx.borrow() {
            break;
        }
        tokio::select! {
            biased;
            changed = cancel_rx.changed() => {
                if changed.is_err() || *cancel_rx.borrow() {
                    break;
                }
            }
            maybe_frame = poll_fn(|cx| std::pin::Pin::new(&mut stream).poll_next(cx)) => {
                let Some(frame) = maybe_frame else {
                    break;
                };
                if !active.load(Ordering::Acquire) {
                    break;
                }
                let is_deafened = deafened.load(Ordering::Acquire);
                let gain = clamp_loopback_gain(f32::from_bits(gain_bits.load(Ordering::Acquire)));
                if is_deafened || gain == 0.0 {
                    meter.reset();
                    continue;
                }
                if scaled_buf.len() < frame.data.len() {
                    scaled_buf.resize(frame.data.len(), 0);
                }
                for (dst, &src) in scaled_buf[..frame.data.len()]
                    .iter_mut()
                    .zip(frame.data.iter())
                {
                    *dst = (src as f32 * gain).round().clamp(-32_768.0, 32_767.0) as i16;
                }
                meter.observe_pcm_i16(&scaled_buf[..frame.data.len()], meter_now_ms(meter_origin));
            }
        }
    }
    meter.reset();
    stream.close();
}

async fn run_loopback_subscriber_event_loop(
    mut events: mpsc::UnboundedReceiver<RoomEvent>,
    mut cancel_rx: watch::Receiver<bool>,
    active: Arc<AtomicBool>,
    deafened: Arc<AtomicBool>,
    gain_bits: Arc<std::sync::atomic::AtomicU32>,
    meter: Arc<AtomicAudioMeter>,
    meter_origin: Instant,
) {
    let mut stream_tasks: HashMap<String, (watch::Sender<bool>, JoinHandle<()>)> = HashMap::new();

    loop {
        if !active.load(Ordering::Acquire) || *cancel_rx.borrow() {
            break;
        }
        tokio::select! {
            biased;
            changed = cancel_rx.changed() => {
                if changed.is_err() || *cancel_rx.borrow() {
                    break;
                }
            }
            maybe_event = events.recv() => {
                let Some(event) = maybe_event else {
                    break;
                };
                match event {
                    RoomEvent::TrackSubscribed {
                        track: RemoteTrack::Audio(audio_track),
                        publication,
                        ..
                    } => {
                        let sid = publication.sid().to_string();
                        if let Some((old_tx, old_task)) = stream_tasks.remove(&sid) {
                            let _ = old_tx.send(true);
                            old_task.abort();
                        }
                        if deafened.load(Ordering::Acquire) {
                            audio_track.disable();
                        } else {
                            audio_track.enable();
                        }
                        let (tx, rx) = watch::channel(false);
                        let stream = NativeAudioStream::with_options(
                            audio_track.rtc_track(),
                            REMOTE_AUDIO_SAMPLE_RATE_HZ,
                            REMOTE_AUDIO_CHANNELS,
                            NativeAudioStreamOptions {
                                queue_size_frames: Some(REMOTE_AUDIO_QUEUE_FRAMES),
                            },
                        );
                        // Scale/gate subscribed SFU loopback PCM via `gain_bits` and `deafened`
                        // inside a per-task buffer (no shared SPSC ring contention).
                        // Direct OS speaker playout is driven by WebRTC AdmProxy (`PlatformAudio`).
                        let task = tokio::spawn(run_local_loopback_monitor_task(
                            stream,
                            rx,
                            Arc::clone(&active),
                            Arc::clone(&deafened),
                            Arc::clone(&gain_bits),
                            Arc::clone(&meter),
                            meter_origin,
                        ));
                        stream_tasks.insert(sid, (tx, task));
                    }
                    RoomEvent::TrackUnsubscribed {
                        track: RemoteTrack::Audio(_),
                        publication,
                        ..
                    } => {
                        let sid = publication.sid().to_string();
                        if let Some((old_tx, old_task)) = stream_tasks.remove(&sid) {
                            let _ = old_tx.send(true);
                            old_task.abort();
                        }
                        meter.reset();
                    }
                    RoomEvent::Disconnected { .. } => {
                        break;
                    }
                    _ => {}
                }
            }
        }
    }

    for (_, (tx, task)) in stream_tasks.drain() {
        let _ = tx.send(true);
        task.abort();
    }
    meter.reset();
}

async fn run_loopback_telemetry_poll_loop(
    sub_room: Arc<Room>,
    pub_room: Arc<Room>,
    audio_profile: crate::AudioProfile,
    active: Arc<AtomicBool>,
    telemetry: Arc<Mutex<Option<LoopbackTelemetry>>>,
    mut cancel_rx: watch::Receiver<bool>,
) {
    let mut prev: Option<(RtcStatsSample, Instant)> = None;
    let mut ticker = tokio::time::interval(Duration::from_secs(1));
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    loop {
        if !active.load(Ordering::Acquire) || *cancel_rx.borrow() {
            break;
        }
        tokio::select! {
            biased;
            changed = cancel_rx.changed() => {
                if changed.is_err() || *cancel_rx.borrow() {
                    break;
                }
            }
            _ = ticker.tick() => {
                if !active.load(Ordering::Acquire) {
                    break;
                }
                let sub_stats = sub_room.get_stats().await.ok();
                let pub_stats = pub_room.get_stats().await.ok();
                let mut combined = SessionStats {
                    subscriber_stats: Vec::new(),
                    publisher_stats: Vec::new(),
                };
                if let Some(s) = sub_stats {
                    combined.subscriber_stats.extend(s.subscriber_stats);
                    combined.publisher_stats.extend(s.publisher_stats);
                }
                if let Some(p) = pub_stats {
                    combined.subscriber_stats.extend(p.subscriber_stats);
                    combined.publisher_stats.extend(p.publisher_stats);
                }
                let sample = extract_audio_qos_sample(&combined, &[]);
                let now = Instant::now();
                let qos = match &prev {
                    Some((prev_sample, prev_at)) => compute_audio_qos_stats(
                        Some(prev_sample),
                        &sample,
                        now.duration_since(*prev_at).as_secs_f64(),
                    ),
                    None => compute_audio_qos_stats(None, &sample, 0.0),
                };
                prev = Some((sample, now));
                if active.load(Ordering::Acquire) {
                    if let Ok(mut slot) = telemetry.lock() {
                        *slot = Some(LoopbackTelemetry {
                            rtt_ms: Some(qos.rtt_ms),
                            jitter_ms: Some(qos.jitter_ms),
                            packet_loss_pct: Some(qos.packet_loss_pct),
                            bitrate_kbps: Some(qos.bitrate_kbps),
                            audio_codec: Some("opus".to_string()),
                            audio_profile: Some(audio_profile),
                        });
                    }
                }
            }
        }
    }
}

async fn run_qos_stats_poll_loop(
    room: Arc<Room>,
    local_audio_track: Arc<Mutex<Option<LocalAudioTrack>>>,
    shared: Arc<Mutex<SharedRoomState>>,
    session_active: Arc<AtomicBool>,
    mut cancel_rx: watch::Receiver<bool>,
    expected_room_gen: u64,
    room_generation: Arc<AtomicU64>,
) {
    let mut prev: Option<(RtcStatsSample, Instant)> = None;
    let mut ticker = tokio::time::interval(QOS_POLL_INTERVAL);
    ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);

    loop {
        if !session_active.load(Ordering::Acquire)
            || room_generation.load(Ordering::Acquire) != expected_room_gen
            || *cancel_rx.borrow()
        {
            break;
        }
        tokio::select! {
            biased;
            changed = cancel_rx.changed() => {
                if changed.is_err() || *cancel_rx.borrow() {
                    break;
                }
            }
            _ = ticker.tick() => {
                if !session_active.load(Ordering::Acquire)
                    || room_generation.load(Ordering::Acquire) != expected_room_gen
                {
                    break;
                }
                let Ok(session_stats) = room.get_stats().await else {
                    continue;
                };
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                let Ok(epoch) = shared.lock().map(|s| s.feedback_epoch) else { break };
                let local_track = local_audio_track.lock().ok().and_then(|g| g.clone());
                let track_stats = match local_track {
                    Some(track) => track.get_stats().await.unwrap_or_default(),
                    None => Vec::new(),
                };
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                let sample = extract_audio_qos_sample(&session_stats, &track_stats);
                let report = microphone_report(&track_stats);
                let now = Instant::now();
                let qos = match &prev {
                    Some((prev_sample, prev_at)) => compute_audio_qos_stats(
                        Some(prev_sample),
                        &sample,
                        now.duration_since(*prev_at).as_secs_f64(),
                    ),
                    None => compute_audio_qos_stats(None, &sample, 0.0),
                };
                prev = Some((sample, now));
                if session_active.load(Ordering::Acquire)
                    && room_generation.load(Ordering::Acquire) == expected_room_gen
                {
                    if let Ok(mut state) = shared.lock() {
                        if room_generation.load(Ordering::Acquire) == expected_room_gen {
                            state.qos = Some(qos);
                            state.observe_microphone(epoch, report, now);
                        }
                    }
                }
            }
        }
    }
}

#[cfg(windows)]
mod com_mta {
    use std::ffi::c_void;

    const COINIT_MULTITHREADED: u32 = 0x0;

    #[link(name = "ole32")]
    extern "system" {
        fn CoInitializeEx(pv_reserved: *mut c_void, dw_coinit: u32) -> i32;
        fn CoUninitialize();
    }

    /// RAII guard that initializes COM in the multi-threaded apartment (MTA) on
    /// a dedicated worker thread and balances `CoInitializeEx` with
    /// `CoUninitialize` on thread exit.
    pub(super) struct ComMtaGuard {
        should_uninitialize: bool,
    }

    impl ComMtaGuard {
        pub(super) fn enter() -> Self {
            // SAFETY: `pv_reserved` must be NULL and `COINIT_MULTITHREADED`
            // initializes COM as MTA on this fresh worker thread. `hr >= 0`
            // (`S_OK` / `S_FALSE`) requires a matching `CoUninitialize` call.
            let hr = unsafe { CoInitializeEx(std::ptr::null_mut(), COINIT_MULTITHREADED) };
            Self {
                should_uninitialize: hr >= 0,
            }
        }
    }

    impl Drop for ComMtaGuard {
        fn drop(&mut self) {
            if self.should_uninitialize {
                // SAFETY: Paired with a successful `CoInitializeEx` on this thread.
                unsafe { CoUninitialize() };
            }
        }
    }
}

/// Runs a `PlatformAudio` / WASAPI operation on a fresh background OS thread.
///
/// On Windows, WinUI 3 calls FFI entrypoints from its COM STA UI thread, which
/// collides with WebRTC's WASAPI `AudioDeviceModule` (which expects COM MTA).
/// Spawning a clean worker thread that initializes COM as MTA (`COINIT_MULTITHREADED`)
/// ensures `PlatformAudio::new`, device enumeration, and device switching run
/// safely without altering the caller thread's apartment.
fn run_on_mta_audio_thread<T, F>(op_name: &'static str, f: F) -> Result<T, VoiceError>
where
    T: Send + 'static,
    F: FnOnce() -> Result<T, VoiceError> + Send + 'static,
{
    let handle = std::thread::Builder::new()
        .name("mumbo-audio-mta".to_string())
        .spawn(move || {
            #[cfg(windows)]
            let _com_guard = com_mta::ComMtaGuard::enter();
            f()
        })
        .map_err(|e| {
            VoiceError::Transport(format!(
                "{op_name}: failed to spawn MTA audio worker thread: {e}"
            ))
        })?;

    handle.join().map_err(|_| {
        VoiceError::Transport(format!(
            "{op_name}: MTA audio worker thread panicked unexpectedly"
        ))
    })?
}

fn sync_noise_suppression(shared: &Mutex<SharedRoomState>, enabled: &AtomicBool) {
    let Ok((requested, music_mode)) = shared.lock().map(|s| {
        let music_mode =
            s.options.hi_res_audio || s.options.audio_profile == AudioProfile::MusicHiFi;
        (s.options.noise_suppression, music_mode)
    }) else {
        return;
    };
    NoiseSuppressionControl::global().sync(
        requested && enabled.load(Ordering::Acquire),
        music_mode,
        set_webrtc_noise_suppression,
    );
}

fn clone_platform_audio(slot: &Arc<Mutex<Option<PlatformAudio>>>) -> Option<PlatformAudio> {
    slot.lock().ok().and_then(|guard| guard.clone())
}

fn stop_platform_audio_recording(slot: &Arc<Mutex<Option<PlatformAudio>>>) {
    if let Some(audio) = clone_platform_audio(slot) {
        if let Err(err) = run_on_mta_audio_thread("stop_recording", move || {
            audio
                .stop_recording()
                .map_err(|e| VoiceError::Transport(format!("stop_recording failed: {e}")))
        }) {
            eprintln!("[mumbo-voice] {err}");
        }
    }
}

fn take_and_stop_platform_audio(slot: &Arc<Mutex<Option<PlatformAudio>>>) {
    let taken = slot.lock().ok().and_then(|mut guard| guard.take());
    if let Some(audio) = taken {
        if let Err(err) = run_on_mta_audio_thread("take_and_stop_platform_audio", move || {
            let result = audio
                .stop_recording()
                .map_err(|e| VoiceError::Transport(format!("stop_recording failed: {e}")));
            drop(audio);
            result
        }) {
            eprintln!("[mumbo-voice] {err}");
        }
    }
}

fn enumerate_platform_audio_devices(
    audio: &PlatformAudio,
    selected_input_id: Option<String>,
    selected_output_id: Option<String>,
) -> AudioDeviceList {
    let inputs = audio
        .recording_devices()
        .map(|d| {
            let name = if d.name.trim().is_empty() {
                format!("Input {}", d.index + 1)
            } else {
                d.name
            };
            AudioDeviceInfo {
                id: d.id.as_str().to_string(),
                name,
                kind: AudioDeviceKind::Input,
                index: d.index,
                is_default: d.index == 0,
            }
        })
        .collect();
    let outputs = audio
        .playout_devices()
        .map(|d| {
            let name = if d.name.trim().is_empty() {
                format!("Output {}", d.index + 1)
            } else {
                d.name
            };
            AudioDeviceInfo {
                id: d.id.as_str().to_string(),
                name,
                kind: AudioDeviceKind::Output,
                index: d.index,
                is_default: d.index == 0,
            }
        })
        .collect();

    AudioDeviceList {
        inputs,
        outputs,
        selected_input_id,
        selected_output_id,
        error: None,
    }
}

fn apply_preferred_devices(
    audio: &PlatformAudio,
    preferred_input: Option<&str>,
    preferred_output: Option<&str>,
) {
    if let Some(id) = preferred_input {
        let devices: Vec<_> = audio.recording_devices().collect();
        if let Some(idx) =
            match_audio_device_index(&devices, id, |d| d.id.as_str(), |d| d.name.as_str())
        {
            if let Err(err) = audio.set_recording_device(&devices[idx].id) {
                eprintln!(
                    "[mumbo-voice] {}",
                    format_audio_device_error(
                        AudioDeviceKind::Input,
                        "preferred selection",
                        Some(id),
                        err,
                    )
                );
            }
        } else {
            eprintln!(
                "[mumbo-voice] {}",
                format_audio_device_not_found_error(AudioDeviceKind::Input, id, devices.len())
            );
        }
    }
    if let Some(id) = preferred_output {
        let devices: Vec<_> = audio.playout_devices().collect();
        if let Some(idx) =
            match_audio_device_index(&devices, id, |d| d.id.as_str(), |d| d.name.as_str())
        {
            if let Err(err) = audio.set_playout_device(&devices[idx].id) {
                eprintln!(
                    "[mumbo-voice] {}",
                    format_audio_device_error(
                        AudioDeviceKind::Output,
                        "preferred selection",
                        Some(id),
                        err,
                    )
                );
            }
        } else {
            eprintln!(
                "[mumbo-voice] {}",
                format_audio_device_not_found_error(AudioDeviceKind::Output, id, devices.len())
            );
        }
    }
}

/// Read-only boolean summary of Linux `PULSE_PROP_media.role` and
/// `PIPEWIRE_PROPS` captured *once* before the very first `PlatformAudio::new()`.
///
/// Storing only booleans ensures raw environment strings are never retained or
/// exposed via diagnostics.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[cfg_attr(not(any(target_os = "linux", test)), allow(dead_code))]
struct LinuxPreAdmEnvObservation {
    pulse_set: bool,
    pulse_non_phone: bool,
    pipewire_set: bool,
    pipewire_non_phone: bool,
}

impl LinuxPreAdmEnvObservation {
    #[cfg(any(target_os = "linux", test))]
    fn from_raw(pulse_role: Option<&str>, pipewire_props: Option<&str>) -> Self {
        let pulse_trimmed = pulse_role.map(str::trim).filter(|s| !s.is_empty());
        let pw_trimmed = pipewire_props.map(str::trim).filter(|s| !s.is_empty());
        Self {
            pulse_set: pulse_trimmed.is_some(),
            pulse_non_phone: pulse_trimmed.is_some_and(|v| !v.eq_ignore_ascii_case("phone")),
            pipewire_set: pw_trimmed.is_some(),
            pipewire_non_phone: pw_trimmed.is_some_and(pipewire_props_has_non_phone_role),
        }
    }

    fn non_phone_ready(self) -> bool {
        self.pulse_non_phone && self.pipewire_non_phone
    }
}

/// Checks whether a `PIPEWIRE_PROPS` string specifies at least one non-empty,
/// non-`phone` `media.role` value and never specifies `media.role = phone`.
#[cfg(any(target_os = "linux", test))]
fn pipewire_props_has_non_phone_role(raw: &str) -> bool {
    let bytes = raw.as_bytes();
    let needle = b"media.role";
    let mut found_valid = false;
    let mut i = 0;
    while i + needle.len() <= bytes.len() {
        let matches = bytes[i..i + needle.len()].eq_ignore_ascii_case(needle);
        let boundary_before = i == 0
            || matches!(
                bytes[i - 1],
                b' ' | b'\t' | b'\n' | b'\r' | b'{' | b',' | b';' | b'"' | b'\''
            );
        if matches && boundary_before {
            let mut j = i + needle.len();
            if j < bytes.len() && (bytes[j] == b'"' || bytes[j] == b'\'') {
                j += 1;
            }
            while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                j += 1;
            }
            if j < bytes.len() && (bytes[j] == b'=' || bytes[j] == b':') {
                j += 1;
                while j < bytes.len() && bytes[j].is_ascii_whitespace() {
                    j += 1;
                }
                let quote = if j < bytes.len() && (bytes[j] == b'"' || bytes[j] == b'\'') {
                    let q = bytes[j];
                    j += 1;
                    Some(q)
                } else {
                    None
                };
                let start = j;
                while j < bytes.len() {
                    let b = bytes[j];
                    let is_end = match quote {
                        Some(q) => b == q,
                        None => {
                            b.is_ascii_whitespace()
                                || matches!(b, b',' | b'}' | b';' | b'"' | b'\'')
                        }
                    };
                    if is_end {
                        break;
                    }
                    j += 1;
                }
                let value = raw[start..j].trim();
                if value.is_empty() || value.eq_ignore_ascii_case("phone") {
                    return false;
                }
                found_valid = true;
                i = j;
                continue;
            }
        }
        i += 1;
    }
    found_valid
}

/// Captures Linux pre-ADM env state once prior to the first `PlatformAudio::new()`.
///
/// Strictly read-only: never overwrites explicit user env overrides and never
/// calls `std::env::set_var` from worker threads or after audio initialization.
#[cfg(target_os = "linux")]
fn observe_linux_pre_adm_env_once() -> LinuxPreAdmEnvObservation {
    use std::sync::OnceLock;
    static OBSERVATION: OnceLock<LinuxPreAdmEnvObservation> = OnceLock::new();
    *OBSERVATION.get_or_init(|| {
        let pulse = std::env::var("PULSE_PROP_media.role").ok();
        let pipewire = std::env::var("PIPEWIRE_PROPS").ok();
        LinuxPreAdmEnvObservation::from_raw(pulse.as_deref(), pipewire.as_deref())
    })
}

fn resolve_applied_mechanism(
    role: AudioRole,
    linux_obs: Option<LinuxPreAdmEnvObservation>,
    windows_endpoint_pinned: bool,
) -> &'static str {
    if role == AudioRole::SystemCallMode {
        return "system_call_mode";
    }
    #[cfg(target_os = "windows")]
    {
        let _ = linux_obs;
        if windows_endpoint_pinned {
            "wasapi_endpoint_pinned"
        } else {
            "wasapi_default_unpinned"
        }
    }
    #[cfg(target_os = "linux")]
    {
        let _ = windows_endpoint_pinned;
        match linux_obs {
            Some(obs) if obs.non_phone_ready() => "linux_pre_adm_env",
            Some(obs)
                if (obs.pulse_set && !obs.pulse_non_phone)
                    || (obs.pipewire_set && !obs.pipewire_non_phone) =>
            {
                "linux_pre_adm_env_user_override"
            }
            Some(_) => "linux_pre_adm_env_missing",
            None => "linux_pre_adm_env_pending",
        }
    }
    #[cfg(not(any(target_os = "windows", target_os = "linux")))]
    {
        let _ = linux_obs;
        if windows_endpoint_pinned {
            "wasapi_endpoint_pinned"
        } else {
            "desktop_non_ducking_default"
        }
    }
}

/// Initializes or returns the cached [`PlatformAudio`] instance.
///
/// Verified `livekit-0.15.0` / `webrtc-sys-0.4.2` constraints:
/// - **Linux**: observes `PULSE_PROP_media.role` / `PIPEWIRE_PROPS` read-only
///   via a `OnceLock` *before* the very first `PlatformAudio::new()` (never
///   overwriting user overrides or mutating process env on worker threads).
/// - **Windows**: `WindowsDeviceType` is not exposed over Rust FFI, so hosts
///   resolve concrete `eConsole` endpoint IDs and pass them via
///   `set_input_device` / `set_output_device`.
/// - **AEC reporting**: derives [`ActiveAecMode`] from
///   [`VoiceMediaOptions::effective_voice_processing`] and
///   `PlatformAudio::is_hardware_aec_available()` instead of blindly trusting
///   `PlatformAudio::active_aec_type()` (which always returns `Software` on desktop).
fn get_or_init_platform_audio(
    slot: &Arc<Mutex<Option<PlatformAudio>>>,
    shared: &Arc<Mutex<SharedRoomState>>,
    session_active: &AtomicBool,
    options: Option<&VoiceMediaOptions>,
    preferred_input: Option<&str>,
    preferred_output: Option<&str>,
) -> Result<PlatformAudio, VoiceError> {
    if !session_active.load(Ordering::Acquire) {
        return Err(VoiceError::NotConnected);
    }
    if let Some(existing) = clone_platform_audio(slot) {
        return Ok(existing);
    }

    let owned_options = options.cloned();
    let owned_input = preferred_input.map(ToOwned::to_owned);
    let owned_output = preferred_output.map(ToOwned::to_owned);
    let (created, hw_aec, linux_obs) = run_on_mta_audio_thread("PlatformAudio::new", move || {
        #[cfg(target_os = "linux")]
        let linux_obs = Some(observe_linux_pre_adm_env_once());
        #[cfg(not(target_os = "linux"))]
        let linux_obs: Option<LinuxPreAdmEnvObservation> = None;

        let created = PlatformAudio::new()
            .map_err(|e| VoiceError::Transport(format!("PlatformAudio::new failed: {e}")))?;
        let hw_aec = created.is_hardware_aec_available();
        if let Some(opts) = owned_options.as_ref() {
            let (effective_aec, effective_ns) = opts.effective_voice_processing();
            let _ = created.configure_audio_processing(AudioProcessingOptions {
                echo_cancellation: effective_aec,
                noise_suppression: effective_ns,
                auto_gain_control: false,
                prefer_hardware_processing: false,
            });
        }
        apply_preferred_devices(&created, owned_input.as_deref(), owned_output.as_deref());
        Ok((created, hw_aec, linux_obs))
    })?;

    let (stored, inserted) = match slot.lock() {
        Ok(mut guard) => {
            if !session_active.load(Ordering::Acquire) {
                (None, false)
            } else if let Some(existing) = guard.as_ref() {
                (Some(existing.clone()), false)
            } else {
                *guard = Some(created.clone());
                (Some(created.clone()), true)
            }
        }
        Err(_) => (None, false),
    };

    if inserted {
        if let Ok(mut state) = shared.lock() {
            state.platform_audio_initialized = true;
            state.hardware_aec_available = hw_aec;
            if linux_obs.is_some() {
                state.linux_pre_adm_env = linux_obs;
                state.audio_role_applied_pre_adm =
                    linux_obs.is_some_and(LinuxPreAdmEnvObservation::non_phone_ready);
            }
            state.refresh_active_aec_mode();
        }
    }

    match stored {
        Some(audio) => Ok(audio),
        None => {
            let _ = run_on_mta_audio_thread("drop_platform_audio", move || {
                drop(created);
                Ok(())
            });
            Err(VoiceError::NotConnected)
        }
    }
}

fn subscribe_livekit_audio_track(
    track_sid: String,
    participant_identity: String,
    audio_track: RemoteAudioTrack,
    shared: &Arc<Mutex<SharedRoomState>>,
    session_active: &Arc<AtomicBool>,
    platform_audio: &Arc<Mutex<Option<PlatformAudio>>>,
    remote_audio: &Arc<RemoteAudioRegistry>,
) {
    if !session_active.load(Ordering::Acquire) {
        return;
    }

    // Lazily acquire PlatformAudio so WebRTC's AdmProxy switches from synthetic
    // mode to real OS speaker playout without enabling microphone recording.
    let (options, meter_origin, preferred_input, preferred_output) = shared
        .lock()
        .ok()
        .map(|s| {
            (
                Some(s.options.clone()),
                s.meter_origin,
                s.selected_input_device_id.clone(),
                s.selected_output_device_id.clone(),
            )
        })
        .unwrap_or_else(|| (None, Instant::now(), None, None));
    if let Err(err) = get_or_init_platform_audio(
        platform_audio,
        shared,
        session_active,
        options.as_ref(),
        preferred_input.as_deref(),
        preferred_output.as_deref(),
    ) {
        // Headless environments without audio hardware still keep track
        // subscription lifecycle and deafen gating intact.
        eprintln!(
            "[mumbo-voice] lazy PlatformAudio initialization on remote track subscribe failed: {err}"
        );
    }

    let track_for_stream = audio_track.clone();
    let track_sid_for_gain = track_sid.clone();
    let remote_audio_for_gain = Arc::clone(remote_audio);
    let track_control: Arc<dyn RemoteAudioTrackControl> = Arc::new(audio_track);
    remote_audio.subscribe_track(
        track_sid,
        participant_identity,
        track_control,
        move |cancel_rx, deafened, frames_processed, meter| {
            let stream = NativeAudioStream::with_options(
                track_for_stream.rtc_track(),
                REMOTE_AUDIO_SAMPLE_RATE_HZ,
                REMOTE_AUDIO_CHANNELS,
                NativeAudioStreamOptions {
                    queue_size_frames: Some(REMOTE_AUDIO_QUEUE_FRAMES),
                },
            );
            tokio::spawn(run_remote_audio_stream_task(
                stream,
                cancel_rx,
                deafened,
                frames_processed,
                meter,
                meter_origin,
                track_sid_for_gain,
                remote_audio_for_gain,
            ))
        },
    );
}

#[allow(clippy::too_many_arguments)]
async fn run_remote_audio_stream_task(
    mut stream: NativeAudioStream,
    mut cancel_rx: watch::Receiver<bool>,
    deafened: Arc<AtomicBool>,
    frames_processed: Arc<AtomicU64>,
    meter: Arc<AtomicAudioMeter>,
    meter_origin: Instant,
    track_sid: String,
    remote_audio: Arc<RemoteAudioRegistry>,
) {
    let mut gain_buf = Vec::<i16>::new();
    loop {
        if *cancel_rx.borrow() {
            break;
        }
        tokio::select! {
            biased;
            changed = cancel_rx.changed() => {
                if changed.is_err() || *cancel_rx.borrow() {
                    break;
                }
            }
            maybe_frame = poll_fn(|cx| std::pin::Pin::new(&mut stream).poll_next(cx)) => {
                let Some(frame) = maybe_frame else {
                    break;
                };
                if deafened.load(Ordering::Acquire) {
                    meter.reset();
                    continue;
                }
                frames_processed.fetch_add(1, Ordering::Relaxed);
                let gain = remote_audio.screen_audio_gain(&track_sid);
                if (gain - 1.0).abs() <= f32::EPSILON {
                    meter.observe_pcm_i16(&frame.data, meter_now_ms(meter_origin));
                } else {
                    gain_buf.clear();
                    gain_buf.extend_from_slice(&frame.data);
                    apply_pcm_i16_gain(&mut gain_buf, gain);
                    meter.observe_pcm_i16(&gain_buf, meter_now_ms(meter_origin));
                }
            }
        }
    }
    meter.reset();
    stream.close();
}

struct RoomEventLoopContext {
    room: Option<Arc<Room>>,
    shared: Arc<Mutex<SharedRoomState>>,
    session_active: Arc<AtomicBool>,
    platform_audio: Arc<Mutex<Option<PlatformAudio>>>,
    remote_audio: Arc<RemoteAudioRegistry>,
    local_meter: Arc<AtomicAudioMeter>,
    local_input_monitor_meter: Arc<AtomicAudioMeter>,
    local_meter_suppressed: Arc<AtomicBool>,
    expected_room_gen: u64,
    room_generation: Arc<AtomicU64>,
    switch_coordinator: Arc<Mutex<ChannelSwitchCoordinator>>,
    video_stage: Arc<LiveKitVideoStageRuntime>,
    stream_split: Arc<AtomicBool>,
    stream_audio_sids: Arc<Mutex<HashSet<String>>>,
    audio_mix: Arc<Mutex<AudioMixRuntime>>,
}

async fn run_room_event_loop(
    mut events: mpsc::UnboundedReceiver<RoomEvent>,
    ctx: RoomEventLoopContext,
) {
    let RoomEventLoopContext {
        room,
        shared,
        session_active,
        platform_audio,
        remote_audio,
        local_meter,
        local_input_monitor_meter,
        local_meter_suppressed,
        expected_room_gen,
        room_generation,
        switch_coordinator,
        video_stage,
        stream_split,
        stream_audio_sids,
        audio_mix,
    } = ctx;
    let mut audio_mix_ticker = tokio::time::interval(AUDIO_MIX_TICK_INTERVAL);
    audio_mix_ticker.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        if room_generation.load(Ordering::Acquire) != expected_room_gen {
            break;
        }
        let maybe_event = tokio::select! {
            biased;
            ev = events.recv() => ev,
            _ = audio_mix_ticker.tick() => {
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                let tick_res = audio_mix.lock().ok().and_then(|mut am| {
                    if !am.coordinator.is_configured() {
                        return None;
                    }
                    let now_ms = am.now_ms();
                    let actions = am.handle_event(AudioMixEvent::Tick, now_ms);
                    Some((am.coordinator.router(), actions))
                });
                if let Some((router, actions)) = tick_res {
                    if let Some(ref room) = room {
                        apply_audio_mix_room_actions(room, &router, &actions);
                    }
                }
                continue;
            }
        };
        let Some(event) = maybe_event else {
            break;
        };
        if room_generation.load(Ordering::Acquire) != expected_room_gen {
            break;
        }
        match event {
            RoomEvent::ParticipantConnected(participant) => {
                let id = participant.identity().0;
                let is_mixer = audio_mix
                    .lock()
                    .ok()
                    .map(|am| am.is_hidden_mixer(&id))
                    .unwrap_or_else(|| is_mixer_identity(&id, DEFAULT_MIXER_IDENTITY));
                if is_mixer {
                    let res = audio_mix.lock().ok().map(|mut am| {
                        let now_ms = am.now_ms();
                        let actions =
                            am.handle_event(AudioMixEvent::MixerPresence { present: true }, now_ms);
                        (am.coordinator.router(), actions)
                    });
                    if let Some((router, actions)) = res {
                        if let Some(ref room) = room {
                            apply_audio_mix_room_actions(room, &router, &actions);
                        }
                    }
                    continue;
                }
                {
                    let Ok(mut state) = shared.lock() else {
                        break;
                    };
                    if room_generation.load(Ordering::Acquire) != expected_room_gen {
                        break;
                    }
                    state.upsert_participant(ParticipantState {
                        identity: id.clone(),
                        display_name: participant.name(),
                        is_muted: false,
                        is_speaking: participant.is_speaking(),
                        is_deafened: false,
                        audio_level: participant.audio_level(),
                    });
                }
                let res = audio_mix.lock().ok().map(|mut am| {
                    let now_ms = am.now_ms();
                    let actions = am.handle_event(
                        AudioMixEvent::RemoteParticipantJoined { identity: id },
                        now_ms,
                    );
                    (am.coordinator.router(), actions)
                });
                if let Some((router, actions)) = res {
                    if let Some(ref room) = room {
                        apply_audio_mix_room_actions(room, &router, &actions);
                    }
                }
            }
            RoomEvent::ParticipantDisconnected(participant) => {
                let identity = participant.identity().0;
                let is_mixer = audio_mix
                    .lock()
                    .ok()
                    .map(|am| am.is_hidden_mixer(&identity))
                    .unwrap_or_else(|| is_mixer_identity(&identity, DEFAULT_MIXER_IDENTITY));
                if is_mixer {
                    let res = audio_mix.lock().ok().map(|mut am| {
                        let now_ms = am.now_ms();
                        let actions = am
                            .handle_event(AudioMixEvent::MixerPresence { present: false }, now_ms);
                        (am.coordinator.router(), actions)
                    });
                    let _ =
                        remote_audio.remove_participant_tracks(MIX_TRACK_INTERNAL_PARTICIPANT_KEY);
                    if let Some((router, actions)) = res {
                        if let Some(ref room) = room {
                            apply_audio_mix_room_actions(room, &router, &actions);
                        }
                    }
                    continue;
                }
                {
                    let Ok(mut state) = shared.lock() else {
                        break;
                    };
                    if room_generation.load(Ordering::Acquire) != expected_room_gen {
                        break;
                    }
                    state.remove_participant(&identity);
                }
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                if let Ok(mut am) = audio_mix.lock() {
                    let now_ms = am.now_ms();
                    let _ = am.handle_event(
                        AudioMixEvent::RemoteParticipantLeft {
                            identity: identity.clone(),
                        },
                        now_ms,
                    );
                }
                if stream_split.load(Ordering::Acquire) {
                    let excluded = stream_audio_sids.lock().ok().map(|s| s.clone());
                    let _ =
                        remote_audio.remove_participant_tracks_except(&identity, excluded.as_ref());
                } else {
                    video_stage.handle_participant_disconnected(&identity);
                    let _ = remote_audio.remove_participant_tracks(&identity);
                }
            }
            RoomEvent::TrackPublished {
                publication,
                participant,
            } => {
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                if stream_split.load(Ordering::Acquire)
                    && (publication.kind() == TrackKind::Video
                        || publication.source() == TrackSource::ScreenshareAudio)
                {
                    continue;
                }
                let pid = participant.identity().0;
                let (router, actions) = audio_mix
                    .lock()
                    .ok()
                    .map(|mut am| {
                        let mut emitted = Vec::new();
                        if publication.kind() == TrackKind::Audio && am.is_hidden_mixer(&pid) {
                            let expected = am.coordinator.mix_track_name();
                            if !expected.is_empty() && publication.name() == expected {
                                let now_ms = am.now_ms();
                                emitted = am.handle_event(
                                    AudioMixEvent::MixTrackPublished {
                                        sid: publication.sid().to_string(),
                                    },
                                    now_ms,
                                );
                            }
                        }
                        (am.coordinator.router(), emitted)
                    })
                    .unwrap_or_else(|| (AudioMixSubscriptionRouter::default(), Vec::new()));
                video_stage.handle_remote_publication_discovered_routed(
                    &publication,
                    &participant,
                    Some(&router),
                );
                if let Some(ref room) = room {
                    apply_audio_mix_room_actions(room, &router, &actions);
                }
            }
            RoomEvent::TrackUnpublished {
                publication,
                participant,
            } => {
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                if stream_split.load(Ordering::Acquire)
                    && (publication.kind() == TrackKind::Video
                        || publication.source() == TrackSource::ScreenshareAudio)
                {
                    continue;
                }
                let pid = participant.identity().0;
                let is_mixer = audio_mix
                    .lock()
                    .ok()
                    .map(|mut am| {
                        if !am.is_hidden_mixer(&pid) {
                            return false;
                        }
                        if publication.kind() == TrackKind::Audio {
                            let expected = am.coordinator.mix_track_name();
                            if !expected.is_empty() && publication.name() == expected {
                                let now_ms = am.now_ms();
                                let _ = am.handle_event(
                                    AudioMixEvent::MixTrackUnpublished {
                                        sid: Some(publication.sid().to_string()),
                                    },
                                    now_ms,
                                );
                            }
                        }
                        true
                    })
                    .unwrap_or_else(|| is_mixer_identity(&pid, DEFAULT_MIXER_IDENTITY));
                if !is_mixer {
                    video_stage.handle_track_unpublished(&publication);
                }
            }
            RoomEvent::TrackSubscribed {
                track: RemoteTrack::Audio(audio_track),
                publication,
                participant,
            } => {
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                if stream_split.load(Ordering::Acquire)
                    && publication.source() == TrackSource::ScreenshareAudio
                {
                    continue;
                }
                let pid = participant.identity().0;
                let sid = publication.sid().to_string();
                let (is_mixer, router) = audio_mix
                    .lock()
                    .ok()
                    .map(|am| (am.is_hidden_mixer(&pid), am.coordinator.router()))
                    .unwrap_or_else(|| {
                        (
                            is_mixer_identity(&pid, DEFAULT_MIXER_IDENTITY),
                            AudioMixSubscriptionRouter::default(),
                        )
                    });
                if is_mixer {
                    let remote_pub = RemoteAudioPublication {
                        participant_identity: pid,
                        track_name: publication.name(),
                        source: map_livekit_audio_source(publication.source()),
                        is_muted: publication.is_muted(),
                    };
                    let (allow_mix, post_actions, post_router) = audio_mix
                        .lock()
                        .ok()
                        .map(|mut am| {
                            let expected = am.coordinator.mix_track_name();
                            let is_own_mix = !expected.is_empty() && publication.name() == expected;
                            let allow = is_own_mix
                                && (router.decide(&remote_pub).decision
                                    == SubscriptionDecision::Subscribe
                                    || am.coordinator.is_configured());
                            if allow {
                                let now_ms = am.now_ms();
                                let actions =
                                    am.handle_event(AudioMixEvent::MixTrackSubscribed, now_ms);
                                let still_wants_mix = !actions
                                    .iter()
                                    .any(|a| matches!(a, AudioMixAction::UnsubscribeMix));
                                (still_wants_mix, actions, am.coordinator.router())
                            } else {
                                (false, Vec::new(), am.coordinator.router())
                            }
                        })
                        .unwrap_or_else(|| (false, Vec::new(), router));
                    if !allow_mix {
                        publication.set_subscribed(false);
                        if let Some(ref room) = room {
                            apply_audio_mix_room_actions(room, &post_router, &post_actions);
                        }
                        continue;
                    }
                    // Route mix track through playout + deafen gating without
                    // attributing PCM levels or speaking state to any participant.
                    subscribe_livekit_audio_track(
                        sid,
                        MIX_TRACK_INTERNAL_PARTICIPANT_KEY.to_string(),
                        audio_track,
                        &shared,
                        &session_active,
                        &platform_audio,
                        &remote_audio,
                    );
                    if let Some(ref room) = room {
                        apply_audio_mix_room_actions(room, &post_router, &post_actions);
                    }
                    continue;
                }
                let remote_pub = RemoteAudioPublication {
                    participant_identity: pid.clone(),
                    track_name: publication.name(),
                    source: map_livekit_audio_source(publication.source()),
                    is_muted: publication.is_muted(),
                };
                if !should_accept_remote_audio_subscription(&router, &remote_pub) {
                    publication.set_subscribed(false);
                    continue;
                }
                subscribe_livekit_audio_track(
                    sid,
                    pid.clone(),
                    audio_track,
                    &shared,
                    &session_active,
                    &platform_audio,
                    &remote_audio,
                );
                if publication.source() == TrackSource::Microphone {
                    if let Ok(mut am) = audio_mix.lock() {
                        let now_ms = am.now_ms();
                        let _ = am.handle_event(
                            AudioMixEvent::DirectTrackSubscribed { identity: pid },
                            now_ms,
                        );
                    }
                }
            }
            RoomEvent::TrackSubscribed {
                track: RemoteTrack::Video(video_track),
                publication,
                participant,
            } => {
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                if stream_split.load(Ordering::Acquire) {
                    continue;
                }
                video_stage.handle_video_track_subscribed(
                    video_track,
                    &publication,
                    &participant,
                    expected_room_gen,
                    Arc::clone(&room_generation),
                );
            }
            RoomEvent::TrackUnsubscribed {
                track: RemoteTrack::Audio(_),
                publication,
                participant,
            } => {
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                if stream_split.load(Ordering::Acquire)
                    && publication.source() == TrackSource::ScreenshareAudio
                {
                    continue;
                }
                let _ = remote_audio.unsubscribe_track(&publication.sid().to_string());
                let pid = participant.identity().0;
                if let Ok(mut am) = audio_mix.lock() {
                    let now_ms = am.now_ms();
                    if am.is_hidden_mixer(&pid) {
                        let expected = am.coordinator.mix_track_name();
                        if !expected.is_empty() && publication.name() == expected {
                            let _ = am.handle_event(
                                AudioMixEvent::MixTrackUnsubscribed {
                                    sid: Some(publication.sid().to_string()),
                                },
                                now_ms,
                            );
                        }
                    } else if publication.source() == TrackSource::Microphone {
                        let _ = am.handle_event(
                            AudioMixEvent::DirectTrackUnsubscribed { identity: pid },
                            now_ms,
                        );
                    }
                }
            }
            RoomEvent::TrackUnsubscribed {
                track: RemoteTrack::Video(_),
                publication,
                ..
            } => {
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                if stream_split.load(Ordering::Acquire) {
                    continue;
                }
                video_stage.handle_video_track_unsubscribed(&publication.sid().to_string());
            }
            RoomEvent::ActiveSpeakersChanged { speakers } => {
                let mixer_id = audio_mix
                    .lock()
                    .ok()
                    .map(|am| am.coordinator.mixer_identity().to_string())
                    .unwrap_or_else(|| DEFAULT_MIXER_IDENTITY.to_string());
                let Ok(mut state) = shared.lock() else {
                    break;
                };
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                let speaker_map: HashMap<String, f32> = speakers
                    .iter()
                    .filter(|s| {
                        let id = s.identity().0;
                        !(is_mixer_identity(&id, &mixer_id)
                            || is_mixer_identity(&id, DEFAULT_MIXER_IDENTITY))
                    })
                    .map(|s| (s.identity().0, sanitize_audio_level(s.audio_level())))
                    .collect();
                let local_id = state.active_join.as_ref().map(|j| j.identity.clone());
                let loopback_active = state.loopback_active;
                let local_suppressed = state.options.muted
                    || state.options.deafened
                    || !state.transmitting
                    || loopback_active;
                state.server_speakers.clear();
                for (id, level) in &speaker_map {
                    if local_id.as_deref() == Some(id.as_str()) {
                        // Never allow lagged server `ActiveSpeakersChanged` to light up
                        // the local participant's talking state.
                        continue;
                    }
                    state.server_speakers.insert(id.clone(), (true, *level));
                }
                let local_speaking = resolve_local_speaking(LocalSpeakingInputs {
                    connected: matches!(state.state, VoiceConnectionState::Connected),
                    is_muted: state.options.muted,
                    is_deafened: state.options.deafened,
                    transmitting: state.transmitting,
                    loopback_active,
                    transmit_mode: state.input_gate.mode(),
                    ptt_active: state.input_gate.is_ptt_active(),
                    processor_active: state.input_gate_processed,
                    gate_open: state.input_gate_processed && state.input_gate.is_gate_open(),
                });
                for p in &mut state.participants {
                    let is_local = local_id.as_deref() == Some(p.identity.as_str());
                    if is_local {
                        p.is_speaking = local_speaking;
                        if local_suppressed {
                            p.audio_level = 0.0;
                        }
                    } else if let Some(&level) = speaker_map.get(&p.identity) {
                        p.is_speaking = true;
                        p.audio_level = level;
                    } else {
                        p.is_speaking = false;
                        p.audio_level = 0.0;
                    }
                }
            }
            RoomEvent::TrackMuted {
                participant,
                publication,
            } => {
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                if let livekit::prelude::TrackPublication::Remote(remote_pub) = &publication {
                    if !(stream_split.load(Ordering::Acquire)
                        && (remote_pub.kind() == TrackKind::Video
                            || remote_pub.source() == TrackSource::ScreenshareAudio))
                    {
                        video_stage.handle_track_muted(remote_pub, true);
                    }
                }
                if publication.kind() == TrackKind::Audio {
                    let Ok(mut state) = shared.lock() else {
                        break;
                    };
                    if room_generation.load(Ordering::Acquire) != expected_room_gen {
                        break;
                    }
                    let id = participant_identity(&participant);
                    state.server_speakers.remove(&id);
                    if let Some(p) = state.participants.iter_mut().find(|p| p.identity == id) {
                        p.is_muted = true;
                        p.is_speaking = false;
                        p.audio_level = 0.0;
                    }
                }
            }
            RoomEvent::TrackUnmuted {
                participant,
                publication,
            } => {
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                if let livekit::prelude::TrackPublication::Remote(remote_pub) = &publication {
                    if !(stream_split.load(Ordering::Acquire)
                        && (remote_pub.kind() == TrackKind::Video
                            || remote_pub.source() == TrackSource::ScreenshareAudio))
                    {
                        video_stage.handle_track_muted(remote_pub, false);
                    }
                }
                if publication.kind() == TrackKind::Audio {
                    let Ok(mut state) = shared.lock() else {
                        break;
                    };
                    if room_generation.load(Ordering::Acquire) != expected_room_gen {
                        break;
                    }
                    let id = participant_identity(&participant);
                    if let Some(p) = state.participants.iter_mut().find(|p| p.identity == id) {
                        p.is_muted = false;
                    }
                }
            }
            RoomEvent::Reconnecting => {
                let Ok(mut state) = shared.lock() else {
                    break;
                };
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                let attempt = state.reconnect_attempt;
                state.reconnect_attempt = state.reconnect_attempt.saturating_add(1);
                let _ = state.apply_reconnecting(attempt, 0.0);
            }
            RoomEvent::Reconnected => {
                let Ok(mut state) = shared.lock() else {
                    break;
                };
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                state.reconnect_attempt = 0;
                state.state = VoiceConnectionState::Connected;
            }
            RoomEvent::Disconnected { .. } => {
                // Fence late Disconnected events from superseded rooms so they
                // can never tear down a newly active warm-switched session.
                if room_generation.load(Ordering::Acquire) != expected_room_gen {
                    break;
                }
                session_active.store(false, Ordering::Release);
                local_meter_suppressed.store(true, Ordering::Release);
                local_meter.reset();
                local_input_monitor_meter.reset();
                video_stage.reset_session_sync(None, None);
                let _ = remote_audio.clear_all(true);
                take_and_stop_platform_audio(&platform_audio);
                if let Ok(mut state) = shared.lock() {
                    if room_generation.load(Ordering::Acquire) != expected_room_gen {
                        break;
                    }
                    state.clear_session();
                }
                if room_generation.load(Ordering::Acquire) == expected_room_gen {
                    if let Ok(mut coord) = switch_coordinator.lock() {
                        coord.invalidate_for_disconnect();
                    }
                    if let Ok(mut am) = audio_mix.lock() {
                        am.reset("");
                    }
                }
                break;
            }
            _ => {}
        }
    }
}

fn participant_identity(participant: &Participant) -> String {
    participant.identity().0
}

struct StreamRoomEventLoopContext {
    shared: Arc<Mutex<SharedRoomState>>,
    session_active: Arc<AtomicBool>,
    platform_audio: Arc<Mutex<Option<PlatformAudio>>>,
    remote_audio: Arc<RemoteAudioRegistry>,
    video_stage: Arc<LiveKitVideoStageRuntime>,
    expected_stream_gen: u64,
    stream_generation: Arc<AtomicU64>,
    audio_sids: Arc<Mutex<HashSet<String>>>,
    inner: Arc<Mutex<StreamRoomStateInner>>,
}

/// Generation-fenced event loop for the secondary Live-Stream room.
/// Routes video and `ScreenshareAudio` / `Unknown` (WHIP) audio events without
/// ever starting microphone capture or mutating primary voice room state.
async fn run_stream_room_event_loop(
    mut events: mpsc::UnboundedReceiver<RoomEvent>,
    ctx: StreamRoomEventLoopContext,
) {
    let StreamRoomEventLoopContext {
        shared,
        session_active,
        platform_audio,
        remote_audio,
        video_stage,
        expected_stream_gen,
        stream_generation,
        audio_sids,
        inner,
    } = ctx;
    while let Some(event) = events.recv().await {
        if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
            break;
        }
        match event {
            RoomEvent::ParticipantDisconnected(participant) => {
                let identity = participant.identity().0;
                video_stage.handle_stream_room_participant_disconnected_fenced(
                    &identity,
                    expected_stream_gen,
                    &stream_generation,
                );
                let owned_snapshot = audio_sids
                    .lock()
                    .ok()
                    .map(|owned| owned.clone())
                    .unwrap_or_default();
                let sids_to_unsub: Vec<String> = remote_audio
                    .inner
                    .lock()
                    .ok()
                    .map(|reg| {
                        reg.entries
                            .iter()
                            .filter(|(sid, entry)| {
                                entry.participant_identity == identity
                                    && owned_snapshot.contains(*sid)
                            })
                            .map(|(sid, _)| sid.clone())
                            .collect()
                    })
                    .unwrap_or_default();
                for sid in sids_to_unsub {
                    if let Ok(mut owned) = audio_sids.lock() {
                        owned.remove(&sid);
                    }
                    let _ = remote_audio.unsubscribe_track(&sid);
                }
            }
            RoomEvent::TrackPublished {
                publication,
                participant,
            } => {
                video_stage.handle_stream_room_publication_discovered_fenced(
                    &publication,
                    &participant,
                    session_active.load(Ordering::Acquire),
                    expected_stream_gen,
                    &stream_generation,
                );
            }
            RoomEvent::TrackUnpublished { publication, .. } => {
                let sid = publication.sid().to_string();
                video_stage.handle_stream_room_track_unpublished_fenced(
                    &publication,
                    expected_stream_gen,
                    &stream_generation,
                );
                let removed = audio_sids
                    .lock()
                    .ok()
                    .is_some_and(|mut owned| owned.remove(&sid));
                if removed && stream_generation.load(Ordering::Acquire) == expected_stream_gen {
                    let _ = remote_audio.unsubscribe_track(&sid);
                }
            }
            RoomEvent::TrackSubscribed {
                track: RemoteTrack::Audio(audio_track),
                publication,
                participant,
            } => {
                let source = publication.source();
                if !matches!(source, TrackSource::ScreenshareAudio | TrackSource::Unknown) {
                    continue;
                }
                if !session_active.load(Ordering::Acquire)
                    || stream_generation.load(Ordering::Acquire) != expected_stream_gen
                {
                    continue;
                }
                let sid = publication.sid().to_string();
                if let Ok(mut owned) = audio_sids.lock() {
                    owned.insert(sid.clone());
                }
                subscribe_livekit_audio_track(
                    sid,
                    participant.identity().0,
                    audio_track,
                    &shared,
                    &session_active,
                    &platform_audio,
                    &remote_audio,
                );
            }
            RoomEvent::TrackSubscribed {
                track: RemoteTrack::Video(video_track),
                publication,
                participant,
            } => {
                video_stage.handle_stream_room_video_track_subscribed_fenced(
                    video_track,
                    &publication,
                    &participant,
                    expected_stream_gen,
                    Arc::clone(&stream_generation),
                );
            }
            RoomEvent::TrackUnsubscribed {
                track: RemoteTrack::Audio(_),
                publication,
                ..
            } => {
                let sid = publication.sid().to_string();
                let removed = audio_sids
                    .lock()
                    .ok()
                    .is_some_and(|mut owned| owned.remove(&sid));
                if removed && stream_generation.load(Ordering::Acquire) == expected_stream_gen {
                    let _ = remote_audio.unsubscribe_track(&sid);
                }
            }
            RoomEvent::TrackUnsubscribed {
                track: RemoteTrack::Video(_),
                publication,
                ..
            } => {
                video_stage.handle_stream_room_video_track_unsubscribed_fenced(
                    &publication.sid().to_string(),
                    expected_stream_gen,
                    &stream_generation,
                );
            }
            RoomEvent::TrackMuted {
                publication: livekit::prelude::TrackPublication::Remote(remote_pub),
                ..
            } => {
                video_stage.handle_stream_room_track_muted_fenced(
                    &remote_pub,
                    true,
                    expected_stream_gen,
                    &stream_generation,
                );
            }
            RoomEvent::TrackUnmuted {
                publication: livekit::prelude::TrackPublication::Remote(remote_pub),
                ..
            } => {
                video_stage.handle_stream_room_track_muted_fenced(
                    &remote_pub,
                    false,
                    expected_stream_gen,
                    &stream_generation,
                );
            }
            RoomEvent::Reconnecting => {
                if let Ok(mut state) = inner.lock() {
                    if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                        break;
                    }
                    state.state = VoiceConnectionState::Reconnecting {
                        attempt: 0,
                        delay_ms: 0,
                    };
                }
            }
            RoomEvent::Reconnected => {
                if let Ok(mut state) = inner.lock() {
                    if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                        break;
                    }
                    state.state = VoiceConnectionState::Connected;
                    state.last_error = None;
                }
            }
            RoomEvent::Disconnected { .. } => {
                if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                    break;
                }
                video_stage.reset_stream_room_tracks_sync(None, None);
                let sids_to_unsub: Vec<String> = audio_sids
                    .lock()
                    .ok()
                    .map(|mut set| set.drain().collect())
                    .unwrap_or_default();
                for sid in sids_to_unsub {
                    let _ = remote_audio.unsubscribe_track(&sid);
                }
                if let Ok(mut state) = inner.lock() {
                    if stream_generation.load(Ordering::Acquire) == expected_stream_gen {
                        state.clear();
                    }
                }
                break;
            }
            _ => {}
        }
    }
}

impl VoiceTransport for LiveKitVoiceAdapter {
    fn set_noise_suppression_enabled(&mut self, enabled: bool) {
        self.noise_suppression_enabled
            .store(enabled, Ordering::Release);
        if self.noise_suppression_task.is_some() {
            sync_noise_suppression(&self.shared, &self.noise_suppression_enabled);
        }
    }

    fn noise_suppression_status(&self) -> NoiseSuppressionStatus {
        if self.noise_suppression_task.is_none() {
            return NoiseSuppressionStatus::idle(
                self.noise_suppression_enabled.load(Ordering::Acquire),
            );
        }
        NoiseSuppressionControl::global().status()
    }

    fn state(&self) -> VoiceConnectionState {
        self.shared
            .lock()
            .map(|s| s.state.clone())
            .unwrap_or(VoiceConnectionState::Disconnected)
    }

    fn connect(
        &mut self,
        params: VoiceJoinParams,
        options: VoiceMediaOptions,
    ) -> Result<(), VoiceError> {
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.connect_async(params, options))
    }

    fn disconnect(&mut self) -> Result<(), VoiceError> {
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.disconnect_async())
    }

    fn set_muted(&mut self, muted: bool) -> Result<(), VoiceError> {
        let (connected, effective_muted, should_unmute_pub) = {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            let connected = matches!(shared.state, VoiceConnectionState::Connected);
            let effective_muted = muted || shared.options.deafened;
            if connected && shared.options.muted && !effective_muted {
                shared.refresh_on_resume = true;
            }
            shared.options.muted = effective_muted;
            shared.input_gate.set_muted(effective_muted);
            if effective_muted {
                shared.reset_feedback();
                shared.transmitting = false;
            }
            shared.sync_local_participant();
            let should_unmute_pub =
                connected && !effective_muted && shared.transmitting && !shared.options.deafened;
            (connected, effective_muted, should_unmute_pub)
        };
        if connected && self.local_audio_pub.is_some() && (effective_muted || should_unmute_pub) {
            let _ = self.ensure_runtime_handle()?;
            // Keep WASAPI capture running while published so unmuting resumes
            // immediately without sending silence or restarting the OS stream.
            self.set_local_pub_muted(effective_muted);
        }
        self.sync_local_meter_suppression();
        Ok(())
    }

    fn set_deafened(&mut self, deafened: bool) -> Result<(), VoiceError> {
        self.loopback.deafened.store(deafened, Ordering::Release);
        if deafened {
            self.loopback.meter.reset();
        }
        let connected = {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            let connected = matches!(shared.state, VoiceConnectionState::Connected);
            shared.options.deafened = deafened;
            shared.input_gate.set_deafened(deafened);
            if deafened {
                shared.reset_feedback();
                shared.options.muted = true;
                shared.transmitting = false;
            }
            shared.sync_local_participant();
            connected
        };
        self.remote_audio.set_deafened(deafened);
        if connected && deafened && self.local_audio_pub.is_some() {
            let _ = self.ensure_runtime_handle()?;
            // Keep WASAPI capture running while published; mute via track state.
            self.set_local_pub_muted(true);
        }
        self.sync_local_meter_suppression();
        Ok(())
    }

    fn media_options(&self) -> VoiceMediaOptions {
        self.shared
            .lock()
            .map(|s| s.options.clone())
            .unwrap_or_default()
    }

    fn set_connection_options(
        &mut self,
        auto_reconnect: bool,
        force_relay: bool,
    ) -> Result<(), VoiceError> {
        let mut shared = self
            .shared
            .lock()
            .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
        shared.options.auto_reconnect = auto_reconnect;
        shared.options.force_relay = force_relay;
        Ok(())
    }

    fn set_audio_quality(
        &mut self,
        target_bitrate_bps: Option<u64>,
        hi_res_audio: bool,
        auto_gain_control: bool,
    ) -> Result<(), VoiceError> {
        let (connected, old_params, new_params, new_options, was_transmitting, prev_vp) = {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            let prev_vp = shared.options.effective_voice_processing();
            let old_params = AudioPublishParams::from_media_options(&shared.options);
            shared.options.target_bitrate_bps = target_bitrate_bps.map(crate::clamp_bitrate_bps);
            shared.options.hi_res_audio = hi_res_audio;
            shared.options.auto_gain_control = auto_gain_control;
            let effective_agc = shared.options.effective_post_vad_agc();
            shared.input_gate.set_post_vad_agc_enabled(effective_agc);
            shared.refresh_active_aec_mode();
            let new_params = AudioPublishParams::from_media_options(&shared.options);
            if old_params != new_params {
                shared.reset_uplink();
            }
            let connected = matches!(shared.state, VoiceConnectionState::Connected);
            (
                connected,
                old_params,
                new_params,
                shared.options.clone(),
                shared.transmitting,
                prev_vp,
            )
        };

        let next_vp = new_options.effective_voice_processing();
        if next_vp != prev_vp {
            if let Some(audio) = clone_platform_audio(&self.platform_audio) {
                let apm_opts = AudioProcessingOptions {
                    echo_cancellation: next_vp.0,
                    noise_suppression: next_vp.1,
                    auto_gain_control: false,
                    prefer_hardware_processing: false,
                };
                let _ = run_on_mta_audio_thread("configure_audio_processing", move || {
                    let _ = audio.configure_audio_processing(apm_opts);
                    Ok(())
                });
            }
        }

        if connected && self.local_audio_pub.is_some() && old_params != new_params {
            let room = self.room.clone().ok_or(VoiceError::NotConnected)?;
            let handle = self.ensure_runtime_handle()?;
            if let Some(old_pub) = self.local_audio_pub.take() {
                let room_unpub = room.clone();
                let _ = handle.block_on(async move {
                    room_unpub
                        .local_participant()
                        .unpublish_track(&old_pub.sid())
                        .await
                });
            }
            if let Ok(mut slot) = self.local_audio_track.lock() {
                *slot = None;
            }
            handle.block_on(self.ensure_microphone_published(&room, &new_options))?;
            if !was_transmitting || new_options.muted || new_options.deafened {
                self.set_local_pub_muted(true);
            }
        }
        if self.noise_suppression_task.is_some() {
            sync_noise_suppression(&self.shared, &self.noise_suppression_enabled);
        }
        Ok(())
    }

    fn audio_role(&self) -> AudioRole {
        self.shared
            .lock()
            .map(|s| s.options.audio_role)
            .unwrap_or_default()
    }

    fn set_audio_role(&mut self, role: AudioRole) -> Result<(), VoiceError> {
        let mut shared = self
            .shared
            .lock()
            .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
        shared.options.audio_role = role;
        Ok(())
    }

    fn audio_role_status(&self) -> AudioRoleStatus {
        let Ok(shared) = self.shared.lock() else {
            return AudioRoleStatus::default();
        };
        let effective_aec = shared.options.effective_voice_processing().0;
        let active_aec_mode = if shared.platform_audio_initialized {
            resolve_active_aec_mode(effective_aec, shared.hardware_aec_available)
        } else {
            ActiveAecMode::None
        };
        let applied_mechanism = resolve_applied_mechanism(
            shared.options.audio_role,
            shared.linux_pre_adm_env,
            shared.windows_endpoint_pinned,
        );
        AudioRoleStatus {
            audio_role: shared.options.audio_role,
            applied_mechanism: applied_mechanism.to_string(),
            linux_pre_adm_env_applied: shared.audio_role_applied_pre_adm,
            windows_endpoint_pinned: shared.windows_endpoint_pinned,
            active_aec_mode,
            effective_echo_cancellation: effective_aec,
        }
    }

    fn participants(&self) -> Vec<ParticipantState> {
        let Ok(shared) = self.shared.lock() else {
            return Vec::new();
        };
        let connected = matches!(shared.state, VoiceConnectionState::Connected);
        let now_ms = meter_now_ms(shared.meter_origin);
        let local_id = shared.active_join.as_ref().map(|j| j.identity.as_str());
        let loopback_active = shared.loopback_active || self.loopback.mode != LoopbackMode::Off;
        let local_suppressed = !connected
            || shared.options.muted
            || shared.options.deafened
            || !shared.transmitting
            || loopback_active;
        let local_speaking = resolve_local_speaking(LocalSpeakingInputs {
            connected,
            is_muted: shared.options.muted,
            is_deafened: shared.options.deafened,
            transmitting: shared.transmitting,
            loopback_active,
            transmit_mode: shared.input_gate.mode(),
            ptt_active: shared.input_gate.is_ptt_active(),
            processor_active: shared.input_gate_processed,
            gate_open: shared.input_gate_processed && shared.input_gate.is_gate_open(),
        });
        let deafened = shared.options.deafened;

        let mixer_id = self
            .audio_mix
            .lock()
            .ok()
            .map(|am| am.coordinator.mixer_identity().to_string())
            .unwrap_or_else(|| DEFAULT_MIXER_IDENTITY.to_string());
        shared
            .participants
            .iter()
            .filter(|p| {
                !(is_mixer_identity(&p.identity, &mixer_id)
                    || is_mixer_identity(&p.identity, DEFAULT_MIXER_IDENTITY))
            })
            .cloned()
            .map(|mut p| {
                let (server_speaking, server_level) = shared
                    .server_speakers
                    .get(&p.identity)
                    .copied()
                    .unwrap_or((p.is_speaking, p.audio_level));
                let (level, speaking) = if local_id == Some(p.identity.as_str()) {
                    let (meter_level, _) =
                        self.local_meter
                            .fused_state(now_ms, false, server_level, local_suppressed);
                    (meter_level, local_speaking)
                } else {
                    self.remote_audio.fused_participant_state(
                        &p.identity,
                        now_ms,
                        server_speaking,
                        server_level,
                        !connected || deafened || p.is_muted,
                    )
                };
                p.audio_level = level;
                p.is_speaking = speaking;
                p
            })
            .collect()
    }

    fn qos_stats(&self) -> Option<AudioQoSStats> {
        self.shared.lock().ok().and_then(|s| s.qos.clone())
    }

    fn fast_switch_channel(&mut self, params: VoiceJoinParams) -> Result<(), VoiceError> {
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.fast_switch_channel_async(params))
    }

    fn connect_stream_room(&mut self, mut params: StreamRoomJoinParams) -> Result<(), VoiceError> {
        let handle = match self.ensure_runtime_handle() {
            Ok(h) => h,
            Err(err) => {
                zeroize_string(&mut params.token);
                let sanitized = sanitize_stream_room_error(&err.to_string());
                self.stream_room.set_failed(&sanitized);
                return Err(VoiceError::Transport(sanitized));
            }
        };
        handle.block_on(self.connect_stream_room_async(params))
    }

    fn disconnect_stream_room(&mut self) -> Result<(), VoiceError> {
        if self.stream_room.room.is_none() && self.stream_room.event_task.is_none() {
            self.stream_room
                .stream_generation
                .fetch_add(1, Ordering::AcqRel);
            if let Ok(mut sids) = self.stream_room.audio_sids.lock() {
                sids.clear();
            }
            self.video_stage.reset_stream_room_tracks_sync(None, None);
            self.stream_room.clear_inner();
            return Ok(());
        }
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.disconnect_stream_room_async());
        Ok(())
    }

    fn stream_room_status(&self) -> StreamRoomStatusSnapshot {
        let primary_split = self.stream_split.load(Ordering::Acquire);
        self.stream_room.status_snapshot(primary_split)
    }

    fn list_audio_devices(&self) -> AudioDeviceList {
        let (selected_input, selected_output) = self
            .shared
            .lock()
            .map(|s| {
                (
                    s.selected_input_device_id.clone(),
                    s.selected_output_device_id.clone(),
                )
            })
            .unwrap_or((None, None));

        let active_audio = clone_platform_audio(&self.platform_audio);
        let selected_input_fallback = selected_input.clone();
        let selected_output_fallback = selected_output.clone();

        // Always run PlatformAudio creation and WASAPI enumeration on a clean
        // MTA worker thread; when idle/disconnected, drop the temporary handle
        // before returning so the cold-start invariant remains intact.
        let result = run_on_mta_audio_thread("list_audio_devices", move || {
            if let Some(audio) = active_audio {
                return Ok(enumerate_platform_audio_devices(
                    &audio,
                    selected_input,
                    selected_output,
                ));
            }
            let temp_audio = PlatformAudio::new().map_err(|e| {
                VoiceError::Transport(format!(
                    "PlatformAudio::new failed during audio device enumeration: {e}"
                ))
            })?;
            let list =
                enumerate_platform_audio_devices(&temp_audio, selected_input, selected_output);
            drop(temp_audio);
            Ok(list)
        });

        match result {
            Ok(list) => {
                if let Ok(mut shared) = self.shared.lock() {
                    shared.last_audio_error = None;
                }
                list
            }
            Err(err) => {
                let diagnostic = err.to_string();
                eprintln!("[mumbo-voice] list_audio_devices failed: {diagnostic}");
                if let Ok(mut shared) = self.shared.lock() {
                    shared.last_audio_error = Some(diagnostic.clone());
                }
                AudioDeviceList {
                    inputs: Vec::new(),
                    outputs: Vec::new(),
                    selected_input_id: selected_input_fallback,
                    selected_output_id: selected_output_fallback,
                    error: Some(diagnostic),
                }
            }
        }
    }

    fn set_input_device(&mut self, device_id: Option<&str>) -> Result<(), VoiceError> {
        let normalized = normalize_audio_device_id(device_id);
        let active_audio = clone_platform_audio(&self.platform_audio);
        let (is_transmitting, audio_role) = self
            .shared
            .lock()
            .map(|s| (s.transmitting, s.options.audio_role))
            .unwrap_or((false, AudioRole::NonDuckingMedia));

        let result = run_on_mta_audio_thread("set_input_device", move || match normalized {
            Some(requested_id) => {
                let has_active_audio = active_audio.is_some();
                let audio = match active_audio {
                    Some(audio) => audio,
                    None => PlatformAudio::new().map_err(|e| {
                        format_audio_device_error(
                            AudioDeviceKind::Input,
                            "backend initialization",
                            Some(&requested_id),
                            e,
                        )
                    })?,
                };
                let devices: Vec<_> = audio.recording_devices().collect();
                let idx = match_audio_device_index(
                    &devices,
                    &requested_id,
                    |d| d.id.as_str(),
                    |d| d.name.as_str(),
                )
                .ok_or_else(|| {
                    format_audio_device_not_found_error(
                        AudioDeviceKind::Input,
                        &requested_id,
                        devices.len(),
                    )
                })?;
                let matched = &devices[idx];
                let canonical_id = matched.id.as_str().to_string();
                if has_active_audio {
                    // Only call `switch_recording_device` while actively
                    // transmitting so muted/idle state never restarts capture.
                    if is_transmitting {
                        audio.switch_recording_device(&matched.id).map_err(|e| {
                            format_audio_device_error(
                                AudioDeviceKind::Input,
                                "live switch",
                                Some(&canonical_id),
                                e,
                            )
                        })?;
                    } else {
                        audio.set_recording_device(&matched.id).map_err(|e| {
                            format_audio_device_error(
                                AudioDeviceKind::Input,
                                "selection",
                                Some(&canonical_id),
                                e,
                            )
                        })?;
                    }
                }
                Ok(Some(canonical_id))
            }
            None => {
                // Under Windows NonDuckingMedia, never silently assume enumerated
                // index `0` equals WASAPI `eConsole` when resetting without a
                // host-resolved endpoint ID.
                #[cfg(windows)]
                let skip_index_zero_reset = audio_role == AudioRole::NonDuckingMedia;
                #[cfg(not(windows))]
                let skip_index_zero_reset = {
                    let _ = audio_role;
                    false
                };
                if !skip_index_zero_reset {
                    if let Some(audio) = active_audio {
                        if let Some(default_dev) = audio.recording_devices().next() {
                            if is_transmitting {
                                audio
                                    .switch_recording_device(&default_dev.id)
                                    .map_err(|e| {
                                        format_audio_device_error(
                                            AudioDeviceKind::Input,
                                            "reset to default",
                                            None,
                                            e,
                                        )
                                    })?;
                            } else {
                                audio.set_recording_device(&default_dev.id).map_err(|e| {
                                    format_audio_device_error(
                                        AudioDeviceKind::Input,
                                        "reset to default",
                                        None,
                                        e,
                                    )
                                })?;
                            }
                        }
                    }
                }
                Ok(None)
            }
        });

        match result {
            Ok(selected_id) => {
                if let Ok(mut shared) = self.shared.lock() {
                    shared.selected_input_device_id = selected_id;
                    shared.windows_endpoint_pinned = is_wasapi_endpoint_pinned(
                        shared.selected_input_device_id.as_deref(),
                        shared.selected_output_device_id.as_deref(),
                    );
                    shared.last_audio_error = None;
                }
                Ok(())
            }
            Err(err) => {
                eprintln!("[mumbo-voice] {err}");
                if let Ok(mut shared) = self.shared.lock() {
                    shared.last_audio_error = Some(err.to_string());
                }
                Err(err)
            }
        }
    }

    fn set_output_device(&mut self, device_id: Option<&str>) -> Result<(), VoiceError> {
        let normalized = normalize_audio_device_id(device_id);
        let active_audio = clone_platform_audio(&self.platform_audio);
        let audio_role = self
            .shared
            .lock()
            .map(|s| s.options.audio_role)
            .unwrap_or(AudioRole::NonDuckingMedia);

        let result = run_on_mta_audio_thread("set_output_device", move || match normalized {
            Some(requested_id) => {
                let has_active_audio = active_audio.is_some();
                let audio = match active_audio {
                    Some(audio) => audio,
                    None => PlatformAudio::new().map_err(|e| {
                        format_audio_device_error(
                            AudioDeviceKind::Output,
                            "backend initialization",
                            Some(&requested_id),
                            e,
                        )
                    })?,
                };
                // `livekit::PlatformAudio::switch_playout_device` does not check
                // existence on desktop, so verify explicitly before switching.
                let devices: Vec<_> = audio.playout_devices().collect();
                let idx = match_audio_device_index(
                    &devices,
                    &requested_id,
                    |d| d.id.as_str(),
                    |d| d.name.as_str(),
                )
                .ok_or_else(|| {
                    format_audio_device_not_found_error(
                        AudioDeviceKind::Output,
                        &requested_id,
                        devices.len(),
                    )
                })?;
                let matched = &devices[idx];
                let canonical_id = matched.id.as_str().to_string();
                if has_active_audio {
                    audio.switch_playout_device(&matched.id).map_err(|e| {
                        format_audio_device_error(
                            AudioDeviceKind::Output,
                            "live switch",
                            Some(&canonical_id),
                            e,
                        )
                    })?;
                }
                Ok(Some(canonical_id))
            }
            None => {
                // Under Windows NonDuckingMedia, never silently assume enumerated
                // index `0` equals WASAPI `eConsole` when resetting without a
                // host-resolved endpoint ID.
                #[cfg(windows)]
                let skip_index_zero_reset = audio_role == AudioRole::NonDuckingMedia;
                #[cfg(not(windows))]
                let skip_index_zero_reset = {
                    let _ = audio_role;
                    false
                };
                if !skip_index_zero_reset {
                    if let Some(audio) = active_audio {
                        if let Some(default_dev) = audio.playout_devices().next() {
                            audio.switch_playout_device(&default_dev.id).map_err(|e| {
                                format_audio_device_error(
                                    AudioDeviceKind::Output,
                                    "reset to default",
                                    None,
                                    e,
                                )
                            })?;
                        }
                    }
                }
                Ok(None)
            }
        });

        match result {
            Ok(selected_id) => {
                if let Ok(mut shared) = self.shared.lock() {
                    shared.selected_output_device_id = selected_id;
                    shared.windows_endpoint_pinned = is_wasapi_endpoint_pinned(
                        shared.selected_input_device_id.as_deref(),
                        shared.selected_output_device_id.as_deref(),
                    );
                    shared.last_audio_error = None;
                }
                Ok(())
            }
            Err(err) => {
                eprintln!("[mumbo-voice] {err}");
                if let Ok(mut shared) = self.shared.lock() {
                    shared.last_audio_error = Some(err.to_string());
                }
                Err(err)
            }
        }
    }

    fn start_local_mic_preview(&mut self) -> Result<bool, VoiceError> {
        let selected = self
            .shared
            .lock()
            .ok()
            .and_then(|s| s.selected_input_device_id.clone());
        self.mic_preview.set_input_device(selected.as_deref());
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
        let now_ms = {
            let Ok(shared) = self.shared.lock() else {
                return 0.0;
            };
            if !matches!(shared.state, VoiceConnectionState::Connected) {
                return 0.0;
            }
            meter_now_ms(shared.meter_origin)
        };
        self.local_input_monitor_meter.fresh_level(now_ms)
    }

    fn local_input_monitor_dbfs(&self) -> f32 {
        local_meter_dbfs(self.local_input_monitor_level())
    }

    /// Feeds a host-observed pre-mute normalized input level into the local-only
    /// monitor meter (never sent to the SFU and never affects `local_audio_level`
    /// or `is_speaking`).
    ///
    /// Note (`webrtc-sys` v0.4.2 ADM constraint): `NativeAudioStream` cannot
    /// attach to an `RtcAudioSource::Device` local track to pull Platform ADM
    /// capture PCM frames during a LiveKit call; host monitors on Windows and
    /// Linux should feed real pre-mute levels here or via
    /// [`Self::observe_local_input_monitor_pcm_i16`].
    fn observe_local_input_monitor_level(&self, raw_level: f32) {
        let now_ms = {
            let Ok(shared) = self.shared.lock() else {
                return;
            };
            if !matches!(shared.state, VoiceConnectionState::Connected) {
                return;
            }
            meter_now_ms(shared.meter_origin)
        };
        self.local_input_monitor_meter
            .observe_level(sanitize_audio_level(raw_level), now_ms);
    }

    fn observe_local_input_monitor_pcm_i16(&self, samples: &[i16]) {
        if samples.is_empty() {
            return;
        }
        let now_ms = {
            let Ok(shared) = self.shared.lock() else {
                return;
            };
            if !matches!(shared.state, VoiceConnectionState::Connected) {
                return;
            }
            meter_now_ms(shared.meter_origin)
        };
        self.local_input_monitor_meter
            .observe_pcm_i16(samples, now_ms);
    }

    fn configure_audio_mix(&mut self, mut config: AudioMixSessionConfig) -> Result<(), VoiceError> {
        config
            .validate()
            .map_err(|err| VoiceError::InvalidEndpoint(err.to_string()))?;
        if let Ok(shared) = self.shared.lock() {
            if config
                .own_identity
                .as_deref()
                .is_none_or(|id| id.is_empty())
            {
                if let Some(join) = &shared.active_join {
                    config.own_identity = Some(join.identity.clone());
                }
            }
            let e2ee_status = shared.e2ee.status();
            let is_active = matches!(
                shared.state,
                VoiceConnectionState::Connecting
                    | VoiceConnectionState::Connected
                    | VoiceConnectionState::Reconnecting { .. }
            );
            if e2ee_status.state != crate::E2eeRuntimeState::Disabled
                || (is_active
                    && (shared.options.e2ee_enabled
                        || shared.options.e2ee_mode != "none"
                        || shared
                            .options
                            .e2ee_config
                            .as_ref()
                            .is_some_and(|c| c.enabled)))
            {
                config.e2ee_active = true;
            }
            if e2ee_status.has_key {
                config.has_e2ee_key = true;
            }
        }
        let (router, actions) = {
            let mut am = self
                .audio_mix
                .lock()
                .map_err(|_| VoiceError::Transport("audio mix lock poisoned".to_string()))?;
            let now_ms = am.now_ms();
            let actions = am.handle_event(AudioMixEvent::Configure { config }, now_ms);
            (am.coordinator.router(), actions)
        };
        if let Some(room) = &self.room {
            apply_audio_mix_room_actions(room, &router, &actions);
            let stream_split = self.stream_split.load(Ordering::Acquire);
            self.video_stage.scan_room_publications_filtered_routed(
                room,
                !stream_split,
                Some(&router),
            );
        }
        Ok(())
    }

    fn reset_audio_mix(&mut self) {
        if let Ok(mut am) = self.audio_mix.lock() {
            am.reset("");
        }
    }

    fn push_audio_mix_event(&mut self, event: AudioMixEvent) -> Result<(), VoiceError> {
        let now_ms = self
            .audio_mix
            .lock()
            .map(|am| am.now_ms())
            .map_err(|_| VoiceError::Transport("audio mix lock poisoned".to_string()))?;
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
                .map_err(|err| VoiceError::InvalidEndpoint(err.to_string()))?;
        }
        let (router, actions) = {
            let mut am = self
                .audio_mix
                .lock()
                .map_err(|_| VoiceError::Transport("audio mix lock poisoned".to_string()))?;
            let actions = am.handle_event(event, now_ms);
            (am.coordinator.router(), actions)
        };
        if let Some(room) = &self.room {
            apply_audio_mix_room_actions(room, &router, &actions);
        }
        Ok(())
    }

    fn drain_audio_mix_actions(&mut self) -> Vec<AudioMixAction> {
        self.audio_mix
            .lock()
            .map(|mut am| am.drain_actions())
            .unwrap_or_default()
    }

    fn audio_mix_status(&self) -> AudioMixStatus {
        self.audio_mix
            .lock()
            .map(|am| am.coordinator.status())
            .unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        compute_fs_epoch_fingerprint, derive_sframe_epoch_key, format_fs_epoch_id,
        E2EE_DEFAULT_KEY_RING_SIZE, E2EE_DEFAULT_RATCHET_SALT, E2EE_DEFAULT_RATCHET_WINDOW_SIZE,
        E2EE_KEY_SIZE_128_BYTES, E2EE_KEY_SIZE_256_BYTES,
    };

    #[test]
    fn microphone_report_requires_fresh_matching_rtcp_feedback() {
        use livekit::webrtc::stats::{OutboundRtpStats, RemoteInboundRtpStats};
        let mut out = OutboundRtpStats::default();
        out.stream.kind = "audio".into();
        out.stream.ssrc = 123;
        out.rtc.id = "local".into();
        out.rtc.timestamp = 20_000_000;
        out.outbound.remote_id = "remote".into();
        out.sent.packets_sent = 90;
        let mut remote = RemoteInboundRtpStats::default();
        remote.stream.kind = "audio".into();
        remote.rtc.timestamp = 19_000_000;
        remote.rtc.id = "remote".into();
        remote.remote_inbound.local_id = "local".into();
        remote.remote_inbound.fraction_lost = 0.15;
        remote.remote_inbound.round_trip_time = 0.21;
        remote.remote_inbound.round_trip_time_measurements = 4;
        let pair = |r| {
            microphone_report(&[
                RtcStats::RemoteInboundRtp(r),
                RtcStats::OutboundRtp(out.clone()),
            ])
        };
        let sample = pair(remote.clone()).unwrap();
        assert_eq!(
            (sample.ssrc, sample.sent, sample.timestamp_us),
            (123, 90, 19_000_000)
        );
        assert_eq!((sample.loss, sample.rtt), (0.15, 0.21));
        remote.remote_inbound.local_id = "screen".into();
        assert!(pair(remote.clone()).is_none());
        remote.remote_inbound.local_id = "local".into();
        remote.rtc.timestamp = 1;
        assert!(pair(remote.clone()).is_none());
        remote.rtc.timestamp = 21_000_000;
        assert!(pair(remote).is_none());
    }

    #[test]
    fn microphone_budget_reaches_livekit_only_on_publication_or_deliberate_resume() {
        let now = Instant::now();
        let mut adapter = LiveKitVoiceAdapter::default();
        let mut state = adapter.shared.lock().unwrap();
        state.active_join = Some(sample_join("first"));
        state.state = VoiceConnectionState::Connected;
        state.transmitting = true;
        let report = |n: i64| {
            Some(Report {
                ssrc: 1,
                timestamp_us: n * 2_000_000,
                sent: n as u64 * 100,
                loss: 0.1,
                rtt: if n == 1 { 0.04 } else { 0.20 },
            })
        };
        state.observe_microphone(0, report(1), now);
        state.observe_microphone(0, report(2), now);
        state.observe_microphone(1, report(3), now);
        assert_eq!(
            state
                .uplink
                .publish_params(&state.options, now)
                .max_bitrate_bps,
            128_000
        );
        state.observe_microphone(0, report(3), now);
        let params = state.uplink.publish_params(&state.options, now);
        assert_eq!(
            audio_publish_options_from_profile(&params)
                .audio_encoding
                .unwrap()
                .max_bitrate,
            64_000
        );
        assert_eq!(state.take_resume_bitrate(now), None);
        drop(state);
        adapter.set_muted(true).unwrap();
        adapter.set_muted(false).unwrap();
        let mut state = adapter.shared.lock().unwrap();
        assert!(!state.transmitting);
        assert_eq!(state.take_resume_bitrate(now), Some(64_000));
        assert_eq!(state.take_resume_bitrate(now), None);
        let options = VoiceMediaOptions::default();
        state.prepare_same_server_uplink("alice", &options);
        assert_eq!(
            state.uplink.publish_params(&options, now).max_bitrate_bps,
            64_000
        );
        state.prepare_same_server_uplink("bob", &options);
        assert_eq!(
            state
                .uplink
                .publish_params(&state.options, now)
                .max_bitrate_bps,
            128_000
        );
    }

    fn sample_join(room: &str) -> VoiceJoinParams {
        VoiceJoinParams {
            url: "wss://livekit.example.com".to_string(),
            token: "lk-token".to_string(),
            channel_id: "general".to_string(),
            room_name: room.to_string(),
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
    fn reconnect_backoff_and_offline_guard_checks() {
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
        assert!(!adapter.is_transmitting());
        assert!(clone_platform_audio(&adapter.platform_audio).is_none());
        assert_eq!(adapter.remote_audio.active_track_count(), 0);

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
    }

    struct FakeRemoteTrack {
        enabled: AtomicBool,
    }

    impl FakeRemoteTrack {
        fn new() -> Arc<Self> {
            Arc::new(Self {
                enabled: AtomicBool::new(true),
            })
        }

        fn is_enabled(&self) -> bool {
            self.enabled.load(Ordering::Acquire)
        }
    }

    impl RemoteAudioTrackControl for FakeRemoteTrack {
        fn set_enabled(&self, enabled: bool) {
            self.enabled.store(enabled, Ordering::Release);
        }
    }

    struct DropFlagGuard(Arc<AtomicBool>);

    impl Drop for DropFlagGuard {
        fn drop(&mut self) {
            self.0.store(true, Ordering::Release);
        }
    }

    fn spawn_fake_pump(
        mut frame_rx: mpsc::UnboundedReceiver<i16>,
        dropped: Arc<AtomicBool>,
    ) -> impl FnOnce(
        watch::Receiver<bool>,
        Arc<AtomicBool>,
        Arc<AtomicU64>,
        Arc<AtomicAudioMeter>,
    ) -> JoinHandle<()> {
        move |mut cancel_rx, deafened, frames_processed, meter| {
            let guard = DropFlagGuard(dropped);
            let origin = Instant::now();
            tokio::spawn(async move {
                let _guard = guard;
                loop {
                    if *cancel_rx.borrow() {
                        break;
                    }
                    tokio::select! {
                        biased;
                        changed = cancel_rx.changed() => {
                            if changed.is_err() || *cancel_rx.borrow() {
                                break;
                            }
                        }
                        frame = frame_rx.recv() => {
                            let Some(sample) = frame else {
                                break;
                            };
                            if deafened.load(Ordering::Acquire) {
                                meter.reset();
                                continue;
                            }
                            frames_processed.fetch_add(1, Ordering::Relaxed);
                            let pcm = [sample; 160];
                            meter.observe_pcm_i16(&pcm, meter_now_ms(origin));
                        }
                    }
                }
                meter.reset();
            })
        }
    }

    #[tokio::test]
    async fn remote_audio_subscribe_deafen_unsubscribe_and_cleanup() {
        let registry = Arc::new(RemoteAudioRegistry::new());
        // Inactive session rejects subscriptions cleanly without spawning tasks.
        let rejected_track = FakeRemoteTrack::new();
        let (_, rejected_rx) = mpsc::unbounded_channel();
        let rejected_dropped = Arc::new(AtomicBool::new(false));
        assert!(!registry.subscribe_track(
            "TR_inactive".to_string(),
            "bob".to_string(),
            rejected_track,
            spawn_fake_pump(rejected_rx, Arc::clone(&rejected_dropped)),
        ));
        assert_eq!(registry.active_track_count(), 0);
        assert!(!rejected_dropped.load(Ordering::Acquire));

        registry.reset_for_session(false);

        let track_bob_1 = FakeRemoteTrack::new();
        let (tx_bob_1, rx_bob_1) = mpsc::unbounded_channel();
        let dropped_bob_1 = Arc::new(AtomicBool::new(false));
        assert!(registry.subscribe_track(
            "TR_bob_1".to_string(),
            "bob".to_string(),
            Arc::clone(&track_bob_1) as Arc<dyn RemoteAudioTrackControl>,
            spawn_fake_pump(rx_bob_1, Arc::clone(&dropped_bob_1)),
        ));
        assert!(track_bob_1.is_enabled());
        assert_eq!(registry.active_track_count(), 1);

        tx_bob_1.send(42).expect("send frame");
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(registry.frames_processed(), 1);

        // Deafen silences all active tracks and suppresses incoming frames.
        registry.set_deafened(true);
        assert!(!track_bob_1.is_enabled());
        tx_bob_1.send(99).expect("send suppressed frame");
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(registry.frames_processed(), 1);

        // New track subscribed while deafened starts disabled and drops frames.
        let track_carol = FakeRemoteTrack::new();
        let (tx_carol, rx_carol) = mpsc::unbounded_channel();
        let dropped_carol = Arc::new(AtomicBool::new(false));
        assert!(registry.subscribe_track(
            "TR_carol".to_string(),
            "carol".to_string(),
            Arc::clone(&track_carol) as Arc<dyn RemoteAudioTrackControl>,
            spawn_fake_pump(rx_carol, Arc::clone(&dropped_carol)),
        ));
        assert!(!track_carol.is_enabled());
        tx_carol.send(7).expect("send suppressed carol frame");
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(registry.frames_processed(), 1);

        // Undeafen resumes all still-subscribed tracks.
        registry.set_deafened(false);
        assert!(track_bob_1.is_enabled());
        assert!(track_carol.is_enabled());
        tx_carol.send(8).expect("send resumed carol frame");
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(registry.frames_processed(), 2);

        // Duplicate TrackSid replaces and drops old task without leaking.
        let track_bob_1_new = FakeRemoteTrack::new();
        let (_tx_bob_1_new, rx_bob_1_new) = mpsc::unbounded_channel();
        let dropped_bob_1_new = Arc::new(AtomicBool::new(false));
        assert!(registry.subscribe_track(
            "TR_bob_1".to_string(),
            "bob".to_string(),
            Arc::clone(&track_bob_1_new) as Arc<dyn RemoteAudioTrackControl>,
            spawn_fake_pump(rx_bob_1_new, Arc::clone(&dropped_bob_1_new)),
        ));
        assert_eq!(registry.active_track_count(), 2);
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert!(dropped_bob_1.load(Ordering::Acquire));
        assert!(!dropped_bob_1_new.load(Ordering::Acquire));

        // Add a second track for bob, then remove all bob tracks on ParticipantDisconnected.
        let track_bob_2 = FakeRemoteTrack::new();
        let (_tx_bob_2, rx_bob_2) = mpsc::unbounded_channel();
        let dropped_bob_2 = Arc::new(AtomicBool::new(false));
        assert!(registry.subscribe_track(
            "TR_bob_2".to_string(),
            "bob".to_string(),
            Arc::clone(&track_bob_2) as Arc<dyn RemoteAudioTrackControl>,
            spawn_fake_pump(rx_bob_2, Arc::clone(&dropped_bob_2)),
        ));
        assert_eq!(registry.active_track_count(), 3);
        assert_eq!(registry.remove_participant_tracks("bob"), 2);
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert!(!track_bob_1_new.is_enabled());
        assert!(!track_bob_2.is_enabled());
        assert!(dropped_bob_1_new.load(Ordering::Acquire));
        assert!(dropped_bob_2.load(Ordering::Acquire));
        assert!(track_carol.is_enabled());
        assert!(!dropped_carol.load(Ordering::Acquire));
        assert_eq!(registry.active_track_count(), 1);

        // Unsubscribe carol cleanly.
        assert!(registry.unsubscribe_track("TR_carol"));
        assert!(!registry.unsubscribe_track("TR_carol"));
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert!(!track_carol.is_enabled());
        assert!(dropped_carol.load(Ordering::Acquire));
        assert_eq!(registry.active_track_count(), 0);

        // Disconnected clears remaining tracks and rejects new subscriptions.
        let track_eve = FakeRemoteTrack::new();
        let (_tx_eve, rx_eve) = mpsc::unbounded_channel();
        let dropped_eve = Arc::new(AtomicBool::new(false));
        assert!(registry.subscribe_track(
            "TR_eve".to_string(),
            "eve".to_string(),
            Arc::clone(&track_eve) as Arc<dyn RemoteAudioTrackControl>,
            spawn_fake_pump(rx_eve, Arc::clone(&dropped_eve)),
        ));
        assert_eq!(registry.clear_all(true), 1);
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert!(!track_eve.is_enabled());
        assert!(dropped_eve.load(Ordering::Acquire));
        assert_eq!(registry.active_track_count(), 0);
        let track_post = FakeRemoteTrack::new();
        let (_tx_post, rx_post) = mpsc::unbounded_channel();
        assert!(!registry.subscribe_track(
            "TR_post".to_string(),
            "eve".to_string(),
            track_post,
            spawn_fake_pump(rx_post, Arc::new(AtomicBool::new(false))),
        ));
    }

    #[tokio::test]
    async fn remote_audio_concurrent_deafen_disconnect_and_drop_cleanup() {
        let registry = Arc::new(RemoteAudioRegistry::new());
        registry.reset_for_session(false);

        let mut handles = Vec::new();
        let mut dropped_flags = Vec::new();
        for i in 0..16usize {
            let reg = Arc::clone(&registry);
            let dropped = Arc::new(AtomicBool::new(false));
            dropped_flags.push(Arc::clone(&dropped));
            handles.push(tokio::spawn(async move {
                let sid = format!("TR_{i}");
                let pid = format!("user_{}", i % 3);
                let track = FakeRemoteTrack::new();
                let (tx, rx) = mpsc::unbounded_channel();
                let _ = reg.subscribe_track(
                    sid.clone(),
                    pid,
                    Arc::clone(&track) as Arc<dyn RemoteAudioTrackControl>,
                    spawn_fake_pump(rx, dropped),
                );
                let _ = tx.send(i as i16);
                reg.set_deafened(i % 2 == 0);
                tokio::task::yield_now().await;
                let _ = reg.unsubscribe_track(&sid);
            }));
        }

        for handle in handles {
            handle.await.expect("concurrent task must not panic");
        }
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(registry.active_track_count(), 0);
        assert!(dropped_flags.iter().all(|f| f.load(Ordering::Acquire)));

        // VoiceTransport::set_deafened and disconnect_async drive remote audio gating/cleanup.
        let mut adapter = LiveKitVoiceAdapter::default();
        if let Ok(mut shared) = adapter.shared.lock() {
            shared.state = VoiceConnectionState::Connected;
        }
        adapter.session_active.store(true, Ordering::Release);
        adapter.remote_audio.reset_for_session(false);
        let track_disc = FakeRemoteTrack::new();
        let (_tx_disc, rx_disc) = mpsc::unbounded_channel();
        let dropped_disc = Arc::new(AtomicBool::new(false));
        let remote_audio_ref = Arc::clone(&adapter.remote_audio);
        assert!(adapter.remote_audio.subscribe_track(
            "TR_disc".to_string(),
            "frank".to_string(),
            Arc::clone(&track_disc) as Arc<dyn RemoteAudioTrackControl>,
            spawn_fake_pump(rx_disc, Arc::clone(&dropped_disc)),
        ));
        adapter.set_deafened(true).expect("deafen succeeds");
        assert!(!track_disc.is_enabled());
        assert!(adapter.media_options().deafened);
        assert!(adapter.media_options().muted);
        adapter.set_deafened(false).expect("undeafen succeeds");
        assert!(track_disc.is_enabled());
        assert!(!adapter.media_options().deafened);
        adapter
            .disconnect_async()
            .await
            .expect("disconnect succeeds");
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(remote_audio_ref.active_track_count(), 0);
        assert!(!track_disc.is_enabled());
        assert!(dropped_disc.load(Ordering::Acquire));

        // Adapter Drop cleanly deactivates and drains active tracks.
        let adapter = LiveKitVoiceAdapter::default();
        adapter.session_active.store(true, Ordering::Release);
        adapter.remote_audio.reset_for_session(false);
        let track = FakeRemoteTrack::new();
        let (_tx, rx) = mpsc::unbounded_channel();
        let dropped = Arc::new(AtomicBool::new(false));
        let remote_audio_ref = Arc::clone(&adapter.remote_audio);
        assert!(adapter.remote_audio.subscribe_track(
            "TR_drop".to_string(),
            "dave".to_string(),
            Arc::clone(&track) as Arc<dyn RemoteAudioTrackControl>,
            spawn_fake_pump(rx, Arc::clone(&dropped)),
        ));
        assert_eq!(remote_audio_ref.active_track_count(), 1);
        drop(adapter);
        tokio::time::sleep(Duration::from_millis(20)).await;
        assert_eq!(remote_audio_ref.active_track_count(), 0);
        assert!(!track.is_enabled());
        assert!(dropped.load(Ordering::Acquire));
    }

    #[tokio::test]
    async fn remote_audio_pcm_metering_fuses_and_zeroes_on_deafen_and_disconnect() {
        let mut adapter = LiveKitVoiceAdapter::default();
        let origin = adapter.shared.lock().expect("lock shared").meter_origin;
        {
            let mut shared = adapter.shared.lock().expect("lock shared");
            shared.state = VoiceConnectionState::Connected;
            shared.active_join = Some(sample_join("mumbo-meter"));
            shared.upsert_participant(ParticipantState {
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                is_muted: false,
                is_speaking: false,
                is_deafened: false,
                audio_level: 0.0,
            });
            shared.upsert_participant(ParticipantState {
                identity: "bob".to_string(),
                display_name: "Bob".to_string(),
                is_muted: false,
                is_speaking: false,
                is_deafened: false,
                audio_level: 0.0,
            });
        }
        adapter.session_active.store(true, Ordering::Release);
        adapter.remote_audio.reset_for_session(false);

        let track_bob = FakeRemoteTrack::new();
        let (tx_bob, mut rx_bob) = mpsc::unbounded_channel::<i16>();
        let remote_audio_ref = Arc::clone(&adapter.remote_audio);
        assert!(remote_audio_ref.subscribe_track(
            "TR_bob_meter".to_string(),
            "bob".to_string(),
            Arc::clone(&track_bob) as Arc<dyn RemoteAudioTrackControl>,
            move |mut cancel_rx, deafened, frames_processed, meter| {
                tokio::spawn(async move {
                    loop {
                        if *cancel_rx.borrow() {
                            break;
                        }
                        tokio::select! {
                            biased;
                            changed = cancel_rx.changed() => {
                                if changed.is_err() || *cancel_rx.borrow() {
                                    break;
                                }
                            }
                            frame = rx_bob.recv() => {
                                let Some(sample) = frame else {
                                    break;
                                };
                                if deafened.load(Ordering::Acquire) {
                                    meter.reset();
                                    continue;
                                }
                                frames_processed.fetch_add(1, Ordering::Relaxed);
                                let pcm = [sample; 160];
                                meter.observe_pcm_i16(&pcm, meter_now_ms(origin));
                            }
                        }
                    }
                    meter.reset();
                })
            },
        ));

        // Loud remote PCM raises Bob's level and speaking flag quickly.
        tx_bob.send(16_384).expect("send loud sample");
        tokio::time::sleep(Duration::from_millis(20)).await;
        let participants = adapter.participants();
        let bob = participants.iter().find(|p| p.identity == "bob").unwrap();
        assert!(bob.is_speaking);
        assert!(bob.audio_level > 0.2);

        // Local mic stays zeroed when not transmitting even if server claims speaking.
        {
            let mut shared = adapter.shared.lock().expect("lock shared");
            shared
                .server_speakers
                .insert("alice".to_string(), (true, 0.8));
        }
        assert_eq!(adapter.local_audio_level(), 0.0);
        let alice = adapter
            .participants()
            .into_iter()
            .find(|p| p.identity == "alice")
            .unwrap();
        assert!(!alice.is_speaking);
        assert_eq!(alice.audio_level, 0.0);

        // Deafen zeroes both local and remote metered levels.
        adapter.set_deafened(true).expect("deafen");
        let bob_deafened = adapter
            .participants()
            .into_iter()
            .find(|p| p.identity == "bob")
            .unwrap();
        assert!(!bob_deafened.is_speaking);
        assert_eq!(bob_deafened.audio_level, 0.0);
        assert_eq!(adapter.local_audio_level(), 0.0);

        // Disconnect clears everything cleanly.
        adapter.disconnect_async().await.expect("disconnect");
        assert_eq!(adapter.local_audio_level(), 0.0);
        assert!(adapter.participants().is_empty());
    }

    #[test]
    fn livekit_sframe_forward_secrecy_options_and_golden_vectors_match_apple() {
        let cfg = E2eeConfig::for_mode("sframe_ratchet").expect("sframe_ratchet preset");
        let opts = build_livekit_key_provider_options(&cfg).expect("key provider options");
        assert_eq!(opts.ratchet_salt, E2EE_DEFAULT_RATCHET_SALT.as_bytes());
        assert_eq!(opts.ratchet_window_size, E2EE_DEFAULT_RATCHET_WINDOW_SIZE);
        assert_eq!(opts.key_ring_size, E2EE_DEFAULT_KEY_RING_SIZE);
        assert_eq!(cfg.key_size_bytes, E2EE_KEY_SIZE_256_BYTES);
        assert!(matches!(
            opts.key_derivation_algorithm,
            KeyDerivationAlgorithm::HKDF
        ));

        let to_hex = |bytes: &[u8]| -> String {
            bytes.iter().map(|b| format!("{b:02x}")).collect::<String>()
        };
        let ikm: Vec<u8> = (0x00u8..0x20u8).collect();
        let mut e1 =
            derive_sframe_epoch_key(&ikm, 1, 0, &opts.ratchet_salt, E2EE_KEY_SIZE_256_BYTES)
                .expect("epoch 1");
        assert_eq!(
            to_hex(&e1),
            "566234adbc42097e7466b6568c1cbfa7772ea689293227ab4cc647a501c906a8"
        );
        let mut e1_128 =
            derive_sframe_epoch_key(&ikm, 1, 0, &opts.ratchet_salt, E2EE_KEY_SIZE_128_BYTES)
                .expect("epoch 1 128-bit");
        assert_eq!(to_hex(&e1_128), "566234adbc42097e7466b6568c1cbfa7");

        let fp = compute_fs_epoch_fingerprint(
            "mumbo-vault",
            1,
            0,
            &[("alice", &[0x11u8; 32]), ("bob", &[0x22u8; 32])],
        );
        assert_eq!(fp, "E43C-51B6-D2FE-31D2-1EAE-19B5-F6BE-F70C");
        assert_eq!(format_fs_epoch_id(1, 0, &fp), "ep-1-k0-E43C51B6");

        zeroize_bytes(&mut e1);
        zeroize_bytes(&mut e1_128);
    }

    #[test]
    fn livekit_adapter_prejoin_mute_and_deafen_succeed_while_disconnected() {
        let mut adapter = LiveKitVoiceAdapter::new(LiveKitAdapterConfig::default());
        assert_eq!(adapter.state(), VoiceConnectionState::Disconnected);
        assert!(clone_platform_audio(&adapter.platform_audio).is_none());
        assert!(adapter.owned_runtime.is_none());

        // Pre-join mute/unmute succeeds without returning NotConnected or spawning runtime/audio.
        adapter.set_muted(true).expect("pre-join mute succeeds");
        assert!(adapter.media_options().muted);
        assert!(!adapter.media_options().deafened);
        assert!(!adapter.is_transmitting());
        assert_eq!(adapter.state(), VoiceConnectionState::Disconnected);
        assert!(clone_platform_audio(&adapter.platform_audio).is_none());
        assert!(adapter.owned_runtime.is_none());

        adapter.set_muted(false).expect("pre-join unmute succeeds");
        assert!(!adapter.media_options().muted);

        // Pre-join deafen implies muted and prevents unmuting while deafened.
        adapter
            .set_deafened(true)
            .expect("pre-join deafen succeeds");
        assert!(adapter.media_options().deafened);
        assert!(adapter.media_options().muted);
        assert!(!adapter.is_transmitting());
        assert!(adapter.remote_audio.deafened.load(Ordering::Acquire));

        adapter
            .set_muted(false)
            .expect("set_muted while deafened returns Ok");
        assert!(
            adapter.media_options().muted,
            "deafened => muted invariant must hold while disconnected"
        );

        // Undeafen keeps muted until explicitly unmuted.
        adapter
            .set_deafened(false)
            .expect("pre-join undeafen succeeds");
        assert!(!adapter.media_options().deafened);
        assert!(adapter.media_options().muted);
        assert!(!adapter.remote_audio.deafened.load(Ordering::Acquire));
        assert!(clone_platform_audio(&adapter.platform_audio).is_none());
        assert!(adapter.owned_runtime.is_none());
    }

    #[tokio::test]
    async fn stale_room_event_loop_disconnected_does_not_clear_new_session() {
        let shared = Arc::new(Mutex::new(SharedRoomState::new(ReconnectPolicy::default())));
        let session_active = Arc::new(AtomicBool::new(true));
        let platform_audio = Arc::new(Mutex::new(None));
        let remote_audio = Arc::new(RemoteAudioRegistry::new());
        remote_audio.reset_for_session(false);
        let local_meter = Arc::new(AtomicAudioMeter::new());
        let local_input_monitor_meter = Arc::new(AtomicAudioMeter::new());
        let local_meter_suppressed = Arc::new(AtomicBool::new(false));
        let room_generation = Arc::new(AtomicU64::new(2));
        let switch_coordinator = Arc::new(Mutex::new(ChannelSwitchCoordinator::new()));

        let gen_active = switch_coordinator
            .lock()
            .expect("coord lock")
            .begin("ch-b", "room-b", true);

        {
            let mut s = shared.lock().expect("shared lock");
            s.state = VoiceConnectionState::Connected;
            s.active_join = Some(sample_join("room-b"));
            s.upsert_participant(ParticipantState {
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                is_muted: false,
                is_speaking: false,
                is_deafened: false,
                audio_level: 0.0,
            });
        }

        let track_bob = FakeRemoteTrack::new();
        let (_tx_bob, rx_bob) = mpsc::unbounded_channel();
        let dropped_bob = Arc::new(AtomicBool::new(false));
        assert!(remote_audio.subscribe_track(
            "TR_bob_new".to_string(),
            "bob".to_string(),
            Arc::clone(&track_bob) as Arc<dyn RemoteAudioTrackControl>,
            spawn_fake_pump(rx_bob, Arc::clone(&dropped_bob)),
        ));

        let (events_tx, events_rx) = mpsc::unbounded_channel();
        let loop_task = tokio::spawn(run_room_event_loop(
            events_rx,
            RoomEventLoopContext {
                room: None,
                shared: Arc::clone(&shared),
                session_active: Arc::clone(&session_active),
                platform_audio: Arc::clone(&platform_audio),
                remote_audio: Arc::clone(&remote_audio),
                local_meter: Arc::clone(&local_meter),
                local_input_monitor_meter: Arc::clone(&local_input_monitor_meter),
                local_meter_suppressed: Arc::clone(&local_meter_suppressed),
                expected_room_gen: 1, // stale room generation (active is 2)
                room_generation: Arc::clone(&room_generation),
                switch_coordinator: Arc::clone(&switch_coordinator),
                video_stage: Arc::new(LiveKitVideoStageRuntime::new()),
                stream_split: Arc::new(AtomicBool::new(false)),
                stream_audio_sids: Arc::new(Mutex::new(HashSet::new())),
                audio_mix: Arc::new(Mutex::new(AudioMixRuntime::new())),
            },
        ));

        events_tx
            .send(RoomEvent::Disconnected {
                reason: livekit::DisconnectReason::ClientInitiated,
            })
            .expect("send stale disconnected");
        loop_task.await.expect("stale loop exits cleanly");

        // Active room state must remain completely untouched.
        assert!(session_active.load(Ordering::Acquire));
        assert!(!local_meter_suppressed.load(Ordering::Acquire));
        assert_eq!(remote_audio.active_track_count(), 1);
        assert!(track_bob.is_enabled());
        assert!(!dropped_bob.load(Ordering::Acquire));
        {
            let s = shared.lock().expect("shared lock");
            assert_eq!(s.state, VoiceConnectionState::Connected);
            assert_eq!(
                s.active_join.as_ref().map(|j| j.room_name.as_str()),
                Some("room-b")
            );
            assert_eq!(s.participants.len(), 1);
        }
        assert!(
            switch_coordinator
                .lock()
                .expect("coord lock")
                .is_current(gen_active),
            "stale Disconnected must not invalidate active switch coordinator"
        );
        // Active room monitor meter must also remain untouched by stale disconnect.
        let _ = local_input_monitor_meter.observe_level(0.75, 100);
        assert!(local_input_monitor_meter.fresh_level(120) > 0.0);

        let _ = remote_audio.clear_all(true);
    }

    #[test]
    fn muted_and_deafened_gate_zeroes_pcm_while_monitor_stays_live() {
        let mut adapter = LiveKitVoiceAdapter::new(LiveKitAdapterConfig::default());
        {
            let mut s = adapter.shared.lock().expect("shared lock");
            s.state = VoiceConnectionState::Connected;
            s.active_join = Some(sample_join("room-mon"));
            s.options.muted = true;
            s.transmitting = false;
            s.server_speakers.insert("alice".to_string(), (true, 0.9));
            s.upsert_participant(ParticipantState {
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                is_muted: true,
                is_speaking: false,
                is_deafened: false,
                audio_level: 0.0,
            });
        }

        // Before any local PCM is observed, monitor must be 0.0 / -60.0 and
        // must never fall back to server ActiveSpeakersChanged.
        assert_eq!(adapter.local_input_monitor_level(), 0.0);
        assert_eq!(adapter.local_input_monitor_dbfs(), crate::METER_FLOOR_DBFS);

        let mut frame = vec![12_000_i16; 960];
        assert!(!adapter.gate_capture_frame_in_place(&mut frame, 20.0));
        assert!(
            frame.iter().all(|&s| s == 0),
            "muted gate must zero outgoing PCM completely"
        );
        assert_eq!(adapter.local_audio_level(), 0.0);
        let alice = adapter
            .participants()
            .into_iter()
            .find(|p| p.identity == "alice")
            .expect("alice present");
        assert_eq!(alice.audio_level, 0.0);
        assert!(!alice.is_speaking);
        assert!(adapter.local_input_monitor_level() > 0.0);
        assert!(adapter.local_input_monitor_dbfs() > crate::METER_FLOOR_DBFS);

        // sync_local_meter_suppression must NOT reset the pre-mute monitor meter.
        adapter.sync_local_meter_suppression();
        assert!(adapter.local_input_monitor_level() > 0.0);
        assert!(adapter.local_meter_suppressed.load(Ordering::Acquire));

        // Deafened keeps monitor live on new PCM while zeroing output & speaking.
        assert!(adapter.set_deafened(true).is_ok());
        let mut deaf_frame = vec![16_000_i16; 960];
        assert!(!adapter.gate_capture_frame_in_place(&mut deaf_frame, 20.0));
        assert!(deaf_frame.iter().all(|&s| s == 0));
        assert_eq!(adapter.local_audio_level(), 0.0);
        let alice = adapter
            .participants()
            .into_iter()
            .find(|p| p.identity == "alice")
            .expect("alice present");
        assert_eq!(alice.audio_level, 0.0);
        assert!(!alice.is_speaking);
        assert!(adapter.local_input_monitor_level() > 0.0);
        assert!(adapter.local_input_monitor_dbfs() > crate::METER_FLOOR_DBFS);

        // Teardown via stop_local_audio_meter resets monitor to 0.0 / -60.0.
        adapter.stop_local_audio_meter();
        assert_eq!(adapter.local_input_monitor_level(), 0.0);
        assert_eq!(adapter.local_input_monitor_dbfs(), crate::METER_FLOOR_DBFS);
    }

    #[tokio::test]
    async fn active_room_disconnected_resets_local_input_monitor_meter() {
        let shared = Arc::new(Mutex::new(SharedRoomState::new(ReconnectPolicy::default())));
        let session_active = Arc::new(AtomicBool::new(true));
        let platform_audio = Arc::new(Mutex::new(None));
        let remote_audio = Arc::new(RemoteAudioRegistry::new());
        let local_meter = Arc::new(AtomicAudioMeter::new());
        let local_input_monitor_meter = Arc::new(AtomicAudioMeter::new());
        let local_meter_suppressed = Arc::new(AtomicBool::new(false));
        let room_generation = Arc::new(AtomicU64::new(3));
        let switch_coordinator = Arc::new(Mutex::new(ChannelSwitchCoordinator::new()));

        local_input_monitor_meter.observe_level(0.8, 100);
        assert!(local_input_monitor_meter.fresh_level(120) > 0.0);

        let (events_tx, events_rx) = mpsc::unbounded_channel();
        let loop_task = tokio::spawn(run_room_event_loop(
            events_rx,
            RoomEventLoopContext {
                room: None,
                shared,
                session_active,
                platform_audio,
                remote_audio,
                local_meter,
                local_input_monitor_meter: Arc::clone(&local_input_monitor_meter),
                local_meter_suppressed,
                expected_room_gen: 3,
                room_generation,
                switch_coordinator,
                video_stage: Arc::new(LiveKitVideoStageRuntime::new()),
                stream_split: Arc::new(AtomicBool::new(false)),
                stream_audio_sids: Arc::new(Mutex::new(HashSet::new())),
                audio_mix: Arc::new(Mutex::new(AudioMixRuntime::new())),
            },
        ));
        events_tx
            .send(RoomEvent::Disconnected {
                reason: livekit::DisconnectReason::ClientInitiated,
            })
            .expect("send disconnected");
        loop_task.await.expect("loop exits");

        assert_eq!(local_input_monitor_meter.fresh_level(120), 0.0);
        assert!(!local_input_monitor_meter.snapshot().has_pcm);
    }

    #[test]
    fn sync_local_participant_clears_speaking_when_silent_muted_deafened_or_loopback() {
        let mut state = SharedRoomState::new(ReconnectPolicy::default());
        state.state = VoiceConnectionState::Connected;
        state.active_join = Some(sample_join("room-a"));
        state.transmitting = true;
        state.input_gate_processed = true;
        state.upsert_participant(ParticipantState {
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            is_muted: false,
            is_speaking: true,
            is_deafened: false,
            audio_level: 0.72,
        });
        state.upsert_participant(ParticipantState {
            identity: "bob".to_string(),
            display_name: "Bob".to_string(),
            is_muted: false,
            is_speaking: true,
            is_deafened: false,
            audio_level: 0.55,
        });

        let assert_remote_untouched = |s: &SharedRoomState| {
            let bob = s
                .participants
                .iter()
                .find(|p| p.identity == "bob")
                .expect("bob present");
            assert!(bob.is_speaking);
            assert!((bob.audio_level - 0.55).abs() < f32::EPSILON);
        };

        // Silent (VAD gate closed) must immediately clear stale local speaking & level.
        state.sync_local_participant();
        let alice = state
            .participants
            .iter()
            .find(|p| p.identity == "alice")
            .expect("alice present");
        assert!(!alice.is_speaking);
        assert_eq!(alice.audio_level, 0.0);
        assert_remote_untouched(&state);

        // Open gate via consecutive frames above upper threshold.
        assert!(
            state.input_gate.evaluate_frame(0.8, 20.0)
                || state.input_gate.evaluate_frame(0.8, 20.0)
        );
        assert!(state.input_gate.is_gate_open());
        if let Some(alice_mut) = state
            .participants
            .iter_mut()
            .find(|p| p.identity == "alice")
        {
            alice_mut.audio_level = 0.65;
        }
        state.sync_local_participant();
        let alice = state
            .participants
            .iter()
            .find(|p| p.identity == "alice")
            .expect("alice present");
        assert!(alice.is_speaking);
        assert!((alice.audio_level - 0.65).abs() < f32::EPSILON);
        assert_remote_untouched(&state);

        // Muted clears local speaking and audio level.
        state.options.muted = true;
        state.sync_local_participant();
        let alice = state
            .participants
            .iter()
            .find(|p| p.identity == "alice")
            .expect("alice present");
        assert!(alice.is_muted);
        assert!(!alice.is_speaking);
        assert_eq!(alice.audio_level, 0.0);
        assert_remote_untouched(&state);

        // Deafened clears local speaking and audio level.
        state.options.muted = false;
        state.options.deafened = true;
        if let Some(alice_mut) = state
            .participants
            .iter_mut()
            .find(|p| p.identity == "alice")
        {
            alice_mut.is_speaking = true;
            alice_mut.audio_level = 0.5;
        }
        state.sync_local_participant();
        let alice = state
            .participants
            .iter()
            .find(|p| p.identity == "alice")
            .expect("alice present");
        assert!(alice.is_deafened);
        assert!(!alice.is_speaking);
        assert_eq!(alice.audio_level, 0.0);
        assert_remote_untouched(&state);

        // Loopback active clears local speaking and audio level even when unmuted/undeafened.
        state.options.deafened = false;
        state.loopback_active = true;
        if let Some(alice_mut) = state
            .participants
            .iter_mut()
            .find(|p| p.identity == "alice")
        {
            alice_mut.is_speaking = true;
            alice_mut.audio_level = 0.45;
        }
        state.sync_local_participant();
        let alice = state
            .participants
            .iter()
            .find(|p| p.identity == "alice")
            .expect("alice present");
        assert!(!alice.is_speaking);
        assert_eq!(alice.audio_level, 0.0);
        assert_remote_untouched(&state);
    }

    #[test]
    fn linux_pre_adm_env_observation_rejects_phone_and_respects_overrides() {
        assert!(!LinuxPreAdmEnvObservation::from_raw(None, None).non_phone_ready());
        assert!(
            LinuxPreAdmEnvObservation::from_raw(Some("game"), Some("{ media.role = Game }"))
                .non_phone_ready()
        );
        assert!(LinuxPreAdmEnvObservation::from_raw(
            Some("music"),
            Some(r#"{"media.role":"Music"}"#)
        )
        .non_phone_ready());
        assert!(
            !LinuxPreAdmEnvObservation::from_raw(Some("phone"), Some("{ media.role = Game }"))
                .non_phone_ready()
        );
        assert!(
            !LinuxPreAdmEnvObservation::from_raw(Some("game"), Some("{ media.role = phone }"))
                .non_phone_ready()
        );
        assert!(
            !LinuxPreAdmEnvObservation::from_raw(Some("game"), Some("{ media.role = PHONE }"))
                .non_phone_ready()
        );
        assert!(!LinuxPreAdmEnvObservation::from_raw(
            Some("game"),
            Some("{ node.latency = 256/48000 }")
        )
        .non_phone_ready());
        assert!(!LinuxPreAdmEnvObservation::from_raw(
            Some("game"),
            Some("{ media.role = game, media.role = phone }")
        )
        .non_phone_ready());
        assert!(!pipewire_props_has_non_phone_role(
            "{ mymedia.role = game }"
        ));
        assert!(!pipewire_props_has_non_phone_role("{ media.role = }"));
        assert!(pipewire_props_has_non_phone_role("media.role=game"));
    }

    #[test]
    fn livekit_adapter_audio_role_status_truthful_aec_and_pinning() {
        let mut adapter = LiveKitVoiceAdapter::default();
        assert_eq!(adapter.audio_role(), AudioRole::NonDuckingMedia);
        let initial = adapter.audio_role_status();
        assert_eq!(initial.audio_role, AudioRole::NonDuckingMedia);
        assert_eq!(initial.active_aec_mode, ActiveAecMode::None);
        assert!(!initial.windows_endpoint_pinned);
        assert!(initial.effective_echo_cancellation);

        // Simulate initialized PlatformAudio with desktop software AEC3.
        if let Ok(mut shared) = adapter.shared.lock() {
            shared.platform_audio_initialized = true;
            shared.hardware_aec_available = false;
            shared.refresh_active_aec_mode();
        }
        assert_eq!(
            adapter.audio_role_status().active_aec_mode,
            ActiveAecMode::SoftwareAec3
        );

        // Disabling AEC via hi_res_audio reports None (not SoftwareAec3).
        adapter
            .set_audio_quality(None, true, false)
            .expect("enable hi-res");
        let hi_res_status = adapter.audio_role_status();
        assert_eq!(hi_res_status.active_aec_mode, ActiveAecMode::None);
        assert!(!hi_res_status.effective_echo_cancellation);

        // MusicHiFi also forces None even when hi_res_audio is off.
        adapter
            .set_audio_quality(None, false, true)
            .expect("disable hi-res");
        if let Ok(mut shared) = adapter.shared.lock() {
            shared.options.audio_profile = AudioProfile::MusicHiFi;
            shared.refresh_active_aec_mode();
        }
        assert_eq!(
            adapter.audio_role_status().active_aec_mode,
            ActiveAecMode::None
        );

        // Switching back to Voice restores SoftwareAec3; SystemCallMode updates mechanism.
        if let Ok(mut shared) = adapter.shared.lock() {
            shared.options.audio_profile = AudioProfile::Voice;
            shared.refresh_active_aec_mode();
        }
        assert_eq!(
            adapter.audio_role_status().active_aec_mode,
            ActiveAecMode::SoftwareAec3
        );
        adapter
            .set_audio_role(AudioRole::SystemCallMode)
            .expect("set system call mode");
        assert_eq!(
            adapter.audio_role_status().applied_mechanism,
            "system_call_mode"
        );
    }

    #[test]
    fn webrtc_software_aec3_attenuates_delayed_far_end_echo() {
        use livekit::webrtc::native::apm::AudioProcessingModule;

        const SAMPLE_RATE_HZ: i32 = 48_000;
        const CHANNELS: i32 = 1;
        const FRAME_SAMPLES: usize = 480; // 10 ms at 48 kHz mono
        const DELAY_MS: i32 = 20;
        const DELAY_SAMPLES: usize = (SAMPLE_RATE_HZ as usize / 1000) * DELAY_MS as usize;
        const TOTAL_FRAMES: usize = 250; // 2.5 s total
        const MEASURE_START_FRAME: usize = 150; // Measure tail 1.0 s after convergence
        const ECHO_GAIN: f64 = 0.5;

        let mut apm = AudioProcessingModule::new(true, false, true, false);
        apm.set_stream_delay_ms(DELAY_MS)
            .expect("set_stream_delay_ms");

        let mut rng: u64 = 0x9e37_79b9_7f4a_7c15;
        let mut next_sample = || -> f64 {
            rng = rng.wrapping_mul(6364136223846793005).wrapping_add(1);
            let centered = ((rng >> 40) as f64) / ((1u64 << 24) as f64) * 2.0 - 1.0;
            centered * 12_000.0
        };

        let mut delay_line = vec![0_i16; DELAY_SAMPLES];
        let mut delay_pos = 0_usize;
        let mut in_energy = 0.0_f64;
        let mut out_energy = 0.0_f64;
        let mut lp_state = 0.0_f64;

        for frame_idx in 0..TOTAL_FRAMES {
            let mut far_frame = [0_i16; FRAME_SAMPLES];
            let mut near_frame = [0_i16; FRAME_SAMPLES];
            let mut raw_echo_frame = [0_i16; FRAME_SAMPLES];

            for i in 0..FRAME_SAMPLES {
                // Smooth speech-band pseudo-noise far-end reference.
                lp_state = 0.72 * lp_state + 0.28 * next_sample();
                let far = lp_state.round().clamp(i16::MIN as f64, i16::MAX as f64) as i16;
                far_frame[i] = far;

                let delayed_far = delay_line[delay_pos] as f64;
                delay_line[delay_pos] = far;
                delay_pos = (delay_pos + 1) % DELAY_SAMPLES;

                // Brief synthetic near-end double-talk early on, then echo-only tail for ERLE.
                let near_speech = if (30..50).contains(&frame_idx) {
                    let t = (frame_idx * FRAME_SAMPLES + i) as f64 / SAMPLE_RATE_HZ as f64;
                    1_800.0 * (2.0 * std::f64::consts::PI * 330.0 * t).sin()
                } else {
                    0.0
                };
                let mic = (ECHO_GAIN * delayed_far + near_speech)
                    .round()
                    .clamp(i16::MIN as f64, i16::MAX as f64) as i16;
                near_frame[i] = mic;
                raw_echo_frame[i] = mic;
            }

            apm.process_reverse_stream(&mut far_frame, SAMPLE_RATE_HZ, CHANNELS)
                .expect("process_reverse_stream");
            apm.process_stream(&mut near_frame, SAMPLE_RATE_HZ, CHANNELS)
                .expect("process_stream");

            if frame_idx >= MEASURE_START_FRAME {
                in_energy += raw_echo_frame
                    .iter()
                    .map(|&s| (s as f64) * (s as f64))
                    .sum::<f64>();
                out_energy += near_frame
                    .iter()
                    .map(|&s| (s as f64) * (s as f64))
                    .sum::<f64>();
            }
        }

        let erle_db = 10.0 * (in_energy / out_energy.max(1.0)).log10();
        eprintln!("[mumbo-voice] AEC3 synthetic 48kHz mono ERLE = {erle_db:.2} dB");
        assert!(
            in_energy > 0.0,
            "synthetic far-end echo input energy must be positive"
        );
        assert!(
            erle_db >= 10.0,
            "expected software AEC3 ERLE >= 10.0 dB after convergence, got {erle_db:.2} dB"
        );
    }

    #[test]
    fn livekit_stream_room_validation_redaction_and_split_screen_share_fail_closed() {
        let mut adapter = LiveKitVoiceAdapter::new(LiveKitAdapterConfig::default());
        assert_eq!(adapter.stream_room_generation(), 0);
        assert_eq!(
            adapter.stream_room_status().state,
            VoiceConnectionState::Disconnected
        );
        assert!(!adapter.stream_room_status().stream_split);

        // Disconnecting an idle stream room bumps generation without opening PlatformAudio.
        adapter
            .disconnect_stream_room()
            .expect("idle disconnect_stream_room is idempotent");
        assert!(adapter.stream_room_generation() >= 1);
        assert!(clone_platform_audio(&adapter.platform_audio).is_none());

        // Invalid URL fails closed without exposing token/query string or touching primary room.
        let bad = StreamRoomJoinParams {
            url: "https://node-b.example.com:7880?access_token=eyJhbGciOiJIUzI1NiJ9.bad.sig"
                .to_string(),
            token: "eyJhbGciOiJIUzI1NiJ9.secret.sig".to_string(),
            channel_id: "ch-1".to_string(),
            room_name: "mumbo-live-ch-1".to_string(),
            stream_node_id: Some("node-b".to_string()),
            stream_node_region: Some("eu-west".to_string()),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            role: Some("publisher".to_string()),
        };
        let err = adapter
            .connect_stream_room(bad)
            .expect_err("non-ws stream room URL rejected");
        assert!(!err.to_string().contains("eyJhbGci"));
        assert!(!err.to_string().contains("secret"));
        assert_eq!(adapter.state(), VoiceConnectionState::Disconnected);
        assert!(clone_platform_audio(&adapter.platform_audio).is_none());
        let status = adapter.stream_room_status();
        assert!(matches!(status.state, VoiceConnectionState::Failed { .. }));
        assert_eq!(status.stream_node_id, None);
        let last_err = status.last_error.expect("sanitized last_error");
        assert!(!last_err.contains("eyJhbGci"));
        assert!(!last_err.contains("secret"));
        assert!(!last_err.contains("bad"));
        assert!(!last_err.contains("access_token="));
        assert!(!last_err.contains("node-b.example.com"));

        // Invalid parameters when stream_room is already Connected must leave it intact.
        {
            let mut inner = adapter.stream_room.inner.lock().unwrap();
            inner.state = VoiceConnectionState::Connected;
            inner.active_url = Some("wss://node-b.example.com:7880".to_string());
            inner.active_room_name = Some("mumbo-live-ch-1".to_string());
            inner.active_node_id = Some("node-b".to_string());
            inner.active_node_region = Some("eu-west".to_string());
            inner.last_error = None;
        }
        let bad_rejoin = StreamRoomJoinParams {
            url: "http://node-z.example.com:7880?token=eyJhbGciOiJIUzI1NiJ9.z.sig".to_string(),
            token: "eyJhbGciOiJIUzI1NiJ9.ztok.sig".to_string(),
            channel_id: "ch-1".to_string(),
            room_name: "mumbo-live-ch-1".to_string(),
            stream_node_id: Some("node-z".to_string()),
            stream_node_region: None,
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            role: Some("publisher".to_string()),
        };
        let rejoin_err = adapter
            .connect_stream_room(bad_rejoin)
            .expect_err("invalid rejoin URL rejected");
        assert!(!rejoin_err.to_string().contains("eyJhbGci"));
        assert!(!rejoin_err.to_string().contains("ztok"));
        let intact = adapter.stream_room_status();
        assert_eq!(intact.state, VoiceConnectionState::Connected);
        assert_eq!(intact.stream_node_id.as_deref(), Some("node-b"));
        assert_eq!(intact.room_name.as_deref(), Some("mumbo-live-ch-1"));
        assert_eq!(intact.last_error, None);
        adapter.stream_room.clear_inner();
        adapter.stream_room.set_failed("stream room failed");

        // Split mode screen-share publish fails closed when stream_room is not connected.
        {
            let mut shared = adapter.shared.lock().unwrap();
            shared.options.allow_screen_share = true;
            shared.stream_split = true;
            shared.state = VoiceConnectionState::Connected;
        }
        adapter.stream_split.store(true, Ordering::Release);
        let ss_err = adapter
            .set_screen_share_enabled(true, ScreenSharePublishConfig::default())
            .expect_err("split screen share must fail closed without stream room");
        assert!(ss_err.to_string().contains("without connected stream room"));
        let snap = adapter.live_tracks_snapshot();
        assert!(snap.stream_split);
        assert_eq!(snap.stream_room_state, "failed");
        assert!(clone_platform_audio(&adapter.platform_audio).is_none());

        // Preserve #739 audio_role_status and #690 noise_suppression_status behavior.
        assert_eq!(adapter.audio_role(), AudioRole::NonDuckingMedia);
        assert_eq!(
            adapter.noise_suppression_status().active_backend,
            live_capture::NoiseSuppressionBackend::None
        );
    }

    #[tokio::test]
    async fn livekit_stream_room_event_loop_fences_stale_generation_disconnect() {
        let shared = Arc::new(Mutex::new(SharedRoomState::new(ReconnectPolicy::default())));
        let session_active = Arc::new(AtomicBool::new(true));
        let platform_audio = Arc::new(Mutex::new(None));
        let remote_audio = Arc::new(RemoteAudioRegistry::new());
        remote_audio.reset_for_session(false);
        let video_stage = Arc::new(LiveKitVideoStageRuntime::new());
        let stream_generation = Arc::new(AtomicU64::new(2)); // Node C active
        let audio_sids = Arc::new(Mutex::new(HashSet::from(["sa-node-c".to_string()])));
        let inner = Arc::new(Mutex::new(StreamRoomStateInner {
            state: VoiceConnectionState::Connected,
            active_url: Some("wss://node-c.example.com:7880".to_string()),
            active_room_name: Some("mumbo-live-ch-2".to_string()),
            active_node_id: Some("node-c".to_string()),
            active_node_region: Some("ap-east".to_string()),
            last_error: None,
        }));

        let (events_tx, events_rx) = mpsc::unbounded_channel();
        let task = tokio::spawn(run_stream_room_event_loop(
            events_rx,
            StreamRoomEventLoopContext {
                shared: Arc::clone(&shared),
                session_active: Arc::clone(&session_active),
                platform_audio: Arc::clone(&platform_audio),
                remote_audio: Arc::clone(&remote_audio),
                video_stage: Arc::clone(&video_stage),
                expected_stream_gen: 1, // stale Node B loop
                stream_generation: Arc::clone(&stream_generation),
                audio_sids: Arc::clone(&audio_sids),
                inner: Arc::clone(&inner),
            },
        ));
        events_tx
            .send(RoomEvent::Disconnected {
                reason: livekit::DisconnectReason::ClientInitiated,
            })
            .expect("send stale stream disconnected");
        task.await.expect("stale stream loop exits cleanly");

        // Fresh Node C metadata and primary session remain untouched.
        let state = inner.lock().unwrap();
        assert_eq!(state.state, VoiceConnectionState::Connected);
        assert_eq!(state.active_node_id.as_deref(), Some("node-c"));
        assert_eq!(state.active_room_name.as_deref(), Some("mumbo-live-ch-2"));
        assert!(session_active.load(Ordering::Acquire));
        assert!(audio_sids.lock().unwrap().contains("sa-node-c"));
    }

    #[tokio::test]
    async fn livekit_split_primary_disconnect_preserves_stream_room_audio_tracks() {
        let remote_audio = Arc::new(RemoteAudioRegistry::new());
        remote_audio.reset_for_session(false);
        let mic_ctrl = FakeRemoteTrack::new();
        let stream_ctrl = FakeRemoteTrack::new();
        let (tx_mic, rx_mic) = mpsc::unbounded_channel();
        let (tx_stream, rx_stream) = mpsc::unbounded_channel();
        let dropped_mic = Arc::new(AtomicBool::new(false));
        let dropped_stream = Arc::new(AtomicBool::new(false));

        assert!(remote_audio.subscribe_track(
            "mic-alice".to_string(),
            "alice".to_string(),
            mic_ctrl,
            spawn_fake_pump(rx_mic, Arc::clone(&dropped_mic)),
        ));
        assert!(remote_audio.subscribe_track(
            "screen-alice".to_string(),
            "alice".to_string(),
            stream_ctrl,
            spawn_fake_pump(rx_stream, Arc::clone(&dropped_stream)),
        ));

        let excluded = HashSet::from(["screen-alice".to_string()]);
        let removed = remote_audio.remove_participant_tracks_except("alice", Some(&excluded));
        assert_eq!(removed, 1);
        assert_eq!(remote_audio.active_track_count(), 1);
        drop(tx_mic);
        drop(tx_stream);
        let _ = remote_audio.clear_all(true);
    }

    #[tokio::test]
    async fn livekit_warm_switch_audio_retention_and_deafen_carryover() {
        let remote_audio = Arc::new(RemoteAudioRegistry::new());
        remote_audio.reset_for_session(false);
        let mic_ctrl = FakeRemoteTrack::new();
        let stream_ctrl = FakeRemoteTrack::new();
        let (tx_mic, rx_mic) = mpsc::unbounded_channel();
        let (tx_stream, rx_stream) = mpsc::unbounded_channel();
        let dropped_mic = Arc::new(AtomicBool::new(false));
        let dropped_stream = Arc::new(AtomicBool::new(false));

        assert!(remote_audio.subscribe_track(
            "mic-bob".to_string(),
            "bob".to_string(),
            Arc::clone(&mic_ctrl) as Arc<dyn RemoteAudioTrackControl>,
            spawn_fake_pump(rx_mic, Arc::clone(&dropped_mic)),
        ));
        assert!(remote_audio.subscribe_track(
            "screen-bob".to_string(),
            "bob".to_string(),
            Arc::clone(&stream_ctrl) as Arc<dyn RemoteAudioTrackControl>,
            spawn_fake_pump(rx_stream, Arc::clone(&dropped_stream)),
        ));

        let excluded = HashSet::from(["screen-bob".to_string()]);
        let removed = remote_audio.clear_all_except(false, Some(&excluded));
        assert_eq!(removed, 1);
        assert_eq!(remote_audio.active_track_count(), 1);
        assert!(stream_ctrl.is_enabled());

        // Committing the switched room with deafened == true keeps the retained
        // stream_room track while immediately disabling playout.
        remote_audio.reset_for_session_except(true, Some(&excluded));
        assert_eq!(remote_audio.active_track_count(), 1);
        assert!(!stream_ctrl.is_enabled());

        drop(tx_mic);
        drop(tx_stream);
        let _ = remote_audio.clear_all(true);
    }

    #[tokio::test]
    async fn livekit_mix_track_deafen_gating_no_speaking_attribution_and_mixer_filter() {
        let mut adapter = LiveKitVoiceAdapter::new(LiveKitAdapterConfig::default());
        adapter.remote_audio.reset_for_session(false);

        let mix_ctrl = FakeRemoteTrack::new();
        let (tx_mix, rx_mix) = mpsc::unbounded_channel();
        let dropped_mix = Arc::new(AtomicBool::new(false));
        assert!(adapter.remote_audio.subscribe_track(
            "TR_mix_alice".to_string(),
            MIX_TRACK_INTERNAL_PARTICIPANT_KEY.to_string(),
            Arc::clone(&mix_ctrl) as Arc<dyn RemoteAudioTrackControl>,
            spawn_fake_pump(rx_mix, Arc::clone(&dropped_mix)),
        ));
        assert!(mix_ctrl.is_enabled());

        // Populate connected room with alice (local), bob (remote, no raw track),
        // and a stray mumbo-mixer entry to prove participants() always filters mixer out.
        {
            let mut s = adapter.shared.lock().expect("shared lock");
            s.state = VoiceConnectionState::Connected;
            s.active_join = Some(sample_join("mumbo-general"));
            s.upsert_participant(ParticipantState {
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                is_muted: false,
                is_speaking: false,
                is_deafened: false,
                audio_level: 0.0,
            });
            s.upsert_participant(ParticipantState {
                identity: "bob".to_string(),
                display_name: "Bob".to_string(),
                is_muted: false,
                is_speaking: false,
                is_deafened: false,
                audio_level: 0.0,
            });
            s.upsert_participant(ParticipantState {
                identity: "mumbo-mixer".to_string(),
                display_name: "Mixer".to_string(),
                is_muted: false,
                is_speaking: true,
                is_deafened: false,
                audio_level: 0.9,
            });
        }

        // Send loud PCM through the mix track: must never attribute speaking to bob or alice.
        tx_mix.send(20_000_i16).expect("send mix pcm");
        tokio::task::yield_now().await;
        let roster = adapter.participants();
        assert_eq!(roster.len(), 2, "mumbo-mixer must be hidden");
        assert!(roster.iter().all(|p| p.identity != "mumbo-mixer"));
        let bob = roster.iter().find(|p| p.identity == "bob").unwrap();
        assert!(!bob.is_speaking);
        assert_eq!(bob.audio_level, 0.0);

        // SFU ActiveSpeakersChanged sets bob speaking even with zero raw tracks subscribed.
        {
            let mut s = adapter.shared.lock().expect("shared lock");
            s.server_speakers.insert("bob".to_string(), (true, 0.68));
        }
        let roster = adapter.participants();
        let bob = roster.iter().find(|p| p.identity == "bob").unwrap();
        assert!(bob.is_speaking);
        assert!((bob.audio_level - 0.68).abs() < 1e-6);

        // Deafen gating disables the mix track immediately and re-enables on undeafen.
        adapter.set_deafened(true).expect("deafen");
        assert!(!mix_ctrl.is_enabled());
        adapter.set_deafened(false).expect("undeafen");
        assert!(mix_ctrl.is_enabled());

        drop(tx_mix);
        let _ = adapter.remote_audio.clear_all(true);
    }

    #[test]
    fn livekit_non_mixer_track_subscribed_gate_blocks_unsplit_mic_in_mixed_mode() {
        let mut splits = std::collections::BTreeSet::new();
        splits.insert("bob".to_string());
        let mixed_router = AudioMixSubscriptionRouter::new(
            DownlinkAudioMode::Mixed,
            "alice",
            DEFAULT_MIXER_IDENTITY,
            "mumbo-mix:alice",
            splits.clone(),
        );
        let direct_router = AudioMixSubscriptionRouter::new(
            DownlinkAudioMode::Direct,
            "alice",
            DEFAULT_MIXER_IDENTITY,
            "mumbo-mix:alice",
            splits,
        );

        let unsplit_mic = RemoteAudioPublication {
            participant_identity: "carol".to_string(),
            track_name: "microphone".to_string(),
            source: RemoteAudioTrackSource::Microphone,
            is_muted: false,
        };
        let split_mic = RemoteAudioPublication {
            participant_identity: "bob".to_string(),
            track_name: "microphone".to_string(),
            source: RemoteAudioTrackSource::Microphone,
            is_muted: false,
        };
        let screen_audio = RemoteAudioPublication {
            participant_identity: "carol".to_string(),
            track_name: "screen_audio".to_string(),
            source: RemoteAudioTrackSource::ScreenShareAudio,
            is_muted: false,
        };
        let whip_audio = RemoteAudioPublication {
            participant_identity: "obs-ingress".to_string(),
            track_name: "ingress".to_string(),
            source: RemoteAudioTrackSource::UnknownWhip,
            is_muted: false,
        };

        // Mixed mode rejects unsplit human mic (preventing double audio under races)
        // while allowing split human mic, screen-share audio, and WHIP audio.
        assert!(!should_accept_remote_audio_subscription(
            &mixed_router,
            &unsplit_mic
        ));
        assert!(should_accept_remote_audio_subscription(
            &mixed_router,
            &split_mic
        ));
        assert!(should_accept_remote_audio_subscription(
            &mixed_router,
            &screen_audio
        ));
        assert!(should_accept_remote_audio_subscription(
            &mixed_router,
            &whip_audio
        ));

        // Direct mode accepts all non-mixer audio identically to pre-mix behavior.
        assert!(should_accept_remote_audio_subscription(
            &direct_router,
            &unsplit_mic
        ));
        assert!(should_accept_remote_audio_subscription(
            &direct_router,
            &split_mic
        ));
        assert!(should_accept_remote_audio_subscription(
            &direct_router,
            &screen_audio
        ));
        assert!(should_accept_remote_audio_subscription(
            &direct_router,
            &whip_audio
        ));
    }
}
