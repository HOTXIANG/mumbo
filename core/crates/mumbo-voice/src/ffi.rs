//! C ABI bindings for `mumbo-voice` consumed by desktop clients (e.g. WinUI 3
//! via P/Invoke in `MumboVoiceNative`).
//!
//! All functions check for null pointers and never unwind across the FFI
//! boundary.

use std::collections::BTreeMap;
use std::ffi::{c_char, CStr, CString};
use std::ptr;
use std::sync::{Arc, Mutex};

use serde::{Deserialize, Serialize};

use crate::audio_mix::{
    validate_speaker_preferences, AudioMixEvent, AudioMixSessionConfig, SpeakerMixPreference,
    TokenAudioMixConfig,
};
use crate::channel_switch::{
    is_same_server_origin, sanitize_switch_error, ChannelSwitchCoordinator,
};
use crate::{
    sanitize_stream_room_error, zeroize_string, ActiveAecMode, AudioProfile, AudioQoSStats,
    AudioRole, E2eeConfig, E2eeKeyInputMode, E2eeKeyStatus, LoopbackMode, LoopbackTelemetry,
    ParticipantState, ScreenSharePublishConfig, ServerLoopbackParams, StreamRoomJoinParams,
    VadConfig, VideoStageError, VoiceConnectionState, VoiceJoinParams, VoiceMediaOptions,
};

#[cfg(not(feature = "livekit"))]
use crate::{
    stream_room_state_label, ChannelSwitchAck, ChannelSwitchInbox, ChannelSwitchValidator,
    E2eeSessionController, LoopbackController, MockVoiceTransport, VideoStageController,
    VoiceTransport,
};

#[cfg(feature = "livekit")]
use crate::{
    livekit_adapter::{LiveKitAdapterConfig, LiveKitVoiceAdapter},
    VoiceTransport,
};

/// Return code indicating success.
pub const MUMBO_VOICE_OK: i32 = 0;
/// Return code indicating a null handle or required pointer argument.
pub const MUMBO_VOICE_ERR_NULL: i32 = -1;
/// Return code indicating invalid UTF-8 input.
pub const MUMBO_VOICE_ERR_UTF8: i32 = -2;
/// Return code indicating malformed JSON input.
pub const MUMBO_VOICE_ERR_JSON: i32 = -3;
/// Return code indicating a transport or connection-state error.
pub const MUMBO_VOICE_ERR_TRANSPORT: i32 = -4;
/// Return code indicating an internal mutex poisoning failure.
pub const MUMBO_VOICE_ERR_INTERNAL: i32 = -5;
/// Return code indicating an invalid argument (e.g., unsupported E2EE input mode).
pub const MUMBO_VOICE_ERR_INVALID_ARG: i32 = -6;
/// Return code indicating an inbound `mumbo.channel.switch` RPC was rejected.
pub const MUMBO_VOICE_ERR_RPC_REJECTED: i32 = -7;
/// Return code indicating no new decoded video frame is available to copy.
pub const MUMBO_VOICE_NO_FRAME: i32 = 1;
/// Return code indicating a concurrency or buffer-size limit was exceeded.
pub const MUMBO_VOICE_ERR_LIMIT: i32 = -8;
/// Return code indicating the caller's destination buffer is smaller than `height * stride`.
pub const MUMBO_VOICE_ERR_BUFFER_TOO_SMALL: i32 = -9;

fn map_video_stage_error(err: VideoStageError) -> i32 {
    match err {
        VideoStageError::LimitExceeded(_) => MUMBO_VOICE_ERR_LIMIT,
        VideoStageError::BufferTooSmall { .. } => MUMBO_VOICE_ERR_BUFFER_TOO_SMALL,
        VideoStageError::NoFrame => MUMBO_VOICE_NO_FRAME,
        VideoStageError::InvalidArg(_) => MUMBO_VOICE_ERR_INVALID_ARG,
        VideoStageError::Json(_) => MUMBO_VOICE_ERR_JSON,
        VideoStageError::Transport(_) => MUMBO_VOICE_ERR_TRANSPORT,
    }
}

static VERSION_CSTR: &str = concat!(env!("CARGO_PKG_VERSION"), "\0");

#[derive(Deserialize)]
struct FfiConnectRequest {
    url: String,
    token: String,
    #[serde(default)]
    channel_id: String,
    room_name: String,
    #[serde(default)]
    identity: String,
    #[serde(default)]
    display_name: String,
    #[serde(default)]
    voice_node_id: Option<String>,
    #[serde(default)]
    voice_node_region: Option<String>,
    #[serde(default)]
    stream_node_id: Option<String>,
    #[serde(default)]
    stream_node_region: Option<String>,
    #[serde(default)]
    stream_split: bool,
    #[serde(default)]
    live_room_name: Option<String>,
    #[serde(default)]
    options: Option<VoiceMediaOptions>,
    #[serde(default)]
    audio_mix: Option<TokenAudioMixConfig>,
    #[serde(default)]
    audio_mix_speakers: BTreeMap<String, SpeakerMixPreference>,
}

#[derive(Deserialize)]
struct FfiStreamConnectRequest {
    url: String,
    token: String,
    #[serde(default)]
    channel_id: String,
    room_name: String,
    #[serde(default)]
    stream_node_id: Option<String>,
    #[serde(default)]
    stream_node_region: Option<String>,
    #[serde(default)]
    identity: String,
    #[serde(default)]
    display_name: String,
    #[serde(default)]
    role: Option<String>,
}

impl FfiConnectRequest {
    // Cold joins and warm switches must resolve the same channel policy.
    fn take_media_options(&mut self, transport: &impl VoiceTransport) -> VoiceMediaOptions {
        self.options.take().unwrap_or_else(|| {
            let current = transport.media_options();
            VoiceMediaOptions {
                muted: current.muted || current.deafened,
                deafened: current.deafened,
                auto_reconnect: current.auto_reconnect,
                force_relay: current.force_relay,
                audio_profile: current.audio_profile,
                target_bitrate_bps: current.target_bitrate_bps,
                hi_res_audio: current.hi_res_audio,
                auto_gain_control: current.auto_gain_control,
                audio_role: current.audio_role,
                ..VoiceMediaOptions::default()
            }
        })
    }
}

#[derive(Debug, Serialize)]
struct FfiStateSnapshot {
    backend: &'static str,
    version: &'static str,
    state: VoiceConnectionState,
    muted: bool,
    deafened: bool,
    transmitting: bool,
    ptt_active: bool,
    local_audio_level: f32,
    local_input_monitor_level: f32,
    local_input_monitor_dbfs: f32,
    local_mic_preview_active: bool,
    local_mic_preview_level: f32,
    loopback_mode: LoopbackMode,
    loopback_gain: f32,
    loopback_uplink_paused: bool,
    loopback_audio_level: f32,
    loopback_telemetry: Option<LoopbackTelemetry>,
    vad_config: VadConfig,
    audio_profile: AudioProfile,
    auto_reconnect: bool,
    force_relay: bool,
    target_bitrate_bps: u64,
    hi_res_audio: bool,
    auto_gain_control: bool,
    audio_role: AudioRole,
    active_aec_mode: ActiveAecMode,
    e2ee: E2eeKeyStatus,
    room_name: Option<String>,
    channel_id: Option<String>,
    identity: Option<String>,
    participants: Vec<ParticipantState>,
    qos: Option<AudioQoSStats>,
    last_error: Option<String>,
}

struct VoiceSession {
    backend: &'static str,
    #[cfg(feature = "livekit")]
    transport: LiveKitVoiceAdapter,
    #[cfg(not(feature = "livekit"))]
    transport: MockVoiceTransport,
    transmitting: bool,
    ptt_active: bool,
    vad_config: VadConfig,
    active_room: Option<String>,
    active_channel_id: Option<String>,
    active_identity: Option<String>,
    #[cfg(not(feature = "livekit"))]
    active_url: Option<String>,
    #[cfg(not(feature = "livekit"))]
    e2ee: E2eeSessionController,
    #[cfg(not(feature = "livekit"))]
    channel_switch_validator: ChannelSwitchValidator,
    #[cfg(not(feature = "livekit"))]
    channel_switch_inbox: ChannelSwitchInbox,
    #[cfg(not(feature = "livekit"))]
    loopback: LoopbackController,
    #[cfg(not(feature = "livekit"))]
    video_stage: VideoStageController,
    bvc: crate::bvc_voiceprint::BvcFfiController,
    last_error: Option<String>,
}

impl Drop for VoiceSession {
    fn drop(&mut self) {
        #[cfg(not(feature = "livekit"))]
        {
            self.video_stage.reset_session();
            self.loopback.stop();
            self.e2ee.clear_and_zeroize();
            self.channel_switch_inbox.clear();
        }
    }
}

impl VoiceSession {
    #[cfg(not(feature = "livekit"))]
    fn new() -> Self {
        Self {
            backend: "mock",
            transport: MockVoiceTransport::new(),
            transmitting: false,
            ptt_active: false,
            vad_config: VadConfig::default(),
            active_room: None,
            active_channel_id: None,
            active_identity: None,
            active_url: None,
            e2ee: E2eeSessionController::new(),
            channel_switch_validator: ChannelSwitchValidator::default(),
            channel_switch_inbox: ChannelSwitchInbox::default(),
            loopback: LoopbackController::new(),
            video_stage: VideoStageController::new(),
            bvc: crate::bvc_voiceprint::BvcFfiController::new(),
            last_error: None,
        }
    }

    #[cfg(feature = "livekit")]
    fn new(runtime_handle: tokio::runtime::Handle) -> Self {
        Self {
            backend: "livekit",
            transport: LiveKitVoiceAdapter::with_runtime_handle(
                LiveKitAdapterConfig::default(),
                runtime_handle,
            ),
            transmitting: false,
            ptt_active: false,
            vad_config: VadConfig::default(),
            active_room: None,
            active_channel_id: None,
            active_identity: None,
            bvc: crate::bvc_voiceprint::BvcFfiController::new(),
            last_error: None,
        }
    }

    fn snapshot(&self) -> FfiStateSnapshot {
        let options = self.transport.media_options();
        let state = self.transport.state();
        let participants = self.transport.participants();
        #[cfg(feature = "livekit")]
        let transmitting = self.transport.is_transmitting();
        #[cfg(not(feature = "livekit"))]
        let transmitting = self.transmitting;
        #[cfg(feature = "livekit")]
        let e2ee = self.transport.e2ee_status();
        #[cfg(not(feature = "livekit"))]
        let e2ee = self.e2ee.status();
        #[cfg(feature = "livekit")]
        let local_audio_level = self.transport.local_audio_level();
        #[cfg(not(feature = "livekit"))]
        let local_audio_level = crate::compute_local_audio_level(
            &participants,
            self.active_identity.as_deref(),
            transmitting,
            options.muted,
            options.deafened,
            matches!(state, VoiceConnectionState::Connected),
        );
        #[cfg(feature = "livekit")]
        let loopback = self.transport.loopback_state();
        #[cfg(not(feature = "livekit"))]
        let loopback = self.loopback.snapshot(options.deafened);
        let local_input_monitor_level = self.transport.local_input_monitor_level();
        let local_input_monitor_dbfs = crate::local_meter_dbfs(local_input_monitor_level);
        let role_status = self.transport.audio_role_status();

        FfiStateSnapshot {
            backend: self.backend,
            version: env!("CARGO_PKG_VERSION"),
            state,
            muted: options.muted,
            deafened: options.deafened,
            transmitting,
            ptt_active: self.ptt_active,
            local_audio_level,
            local_input_monitor_level,
            local_input_monitor_dbfs,
            local_mic_preview_active: self.transport.is_local_mic_preview_active(),
            local_mic_preview_level: self.transport.local_mic_preview_level(),
            loopback_mode: loopback.mode,
            loopback_gain: loopback.gain,
            loopback_uplink_paused: loopback.uplink_paused,
            loopback_audio_level: loopback.audio_level,
            loopback_telemetry: loopback.telemetry,
            vad_config: self.vad_config,
            audio_profile: options.audio_profile,
            auto_reconnect: options.auto_reconnect,
            force_relay: options.force_relay,
            target_bitrate_bps: crate::AudioPublishParams::from_media_options(&options)
                .max_bitrate_bps,
            hi_res_audio: options.hi_res_audio,
            auto_gain_control: options.auto_gain_control,
            audio_role: role_status.audio_role,
            active_aec_mode: role_status.active_aec_mode,
            e2ee,
            room_name: self.active_room.clone(),
            channel_id: self.active_channel_id.clone(),
            identity: self.active_identity.clone(),
            participants,
            qos: self.transport.qos_stats(),
            last_error: self.last_error.clone(),
        }
    }
}

/// Opaque handle owning a `mumbo-voice` transport session.
pub struct MumboVoiceHandle {
    session: Mutex<VoiceSession>,
    // Leaf locks shared with the transport so switch begin/cancel/status stay
    // non-blocking even while an async LiveKit connect is in flight.
    switch_coordinator: Arc<Mutex<ChannelSwitchCoordinator>>,
    active_url: Mutex<Option<String>>,
    // Declared after `session` so `LiveKitVoiceAdapter::drop` runs while the
    // Tokio runtime is still alive.
    #[cfg(feature = "livekit")]
    _runtime: tokio::runtime::Runtime,
}

/// Returns a static NUL-terminated crate version string.
///
/// The returned pointer has `'static` lifetime and must NOT be passed to
/// [`mumbo_voice_free_string`].
#[no_mangle]
pub extern "C" fn mumbo_voice_version() -> *const c_char {
    VERSION_CSTR.as_ptr().cast::<c_char>()
}

/// Allocates a new [`MumboVoiceHandle`]. Caller owns the handle and must release
/// it with [`mumbo_voice_destroy`].
#[no_mangle]
pub extern "C" fn mumbo_voice_create() -> *mut MumboVoiceHandle {
    let result = std::panic::catch_unwind(|| {
        #[cfg(feature = "livekit")]
        {
            let Ok(runtime) = tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .worker_threads(2)
                .thread_name("mumbo-voice-ffi")
                .build()
            else {
                return ptr::null_mut();
            };
            let rt_handle = runtime.handle().clone();
            let session = VoiceSession::new(rt_handle);
            let switch_coordinator = session.transport.switch_coordinator();
            let handle = Box::new(MumboVoiceHandle {
                session: Mutex::new(session),
                switch_coordinator,
                active_url: Mutex::new(None),
                _runtime: runtime,
            });
            Box::into_raw(handle)
        }

        #[cfg(not(feature = "livekit"))]
        {
            let session = VoiceSession::new();
            let switch_coordinator = session.transport.switch_coordinator();
            let handle = Box::new(MumboVoiceHandle {
                session: Mutex::new(session),
                switch_coordinator,
                active_url: Mutex::new(None),
            });
            Box::into_raw(handle)
        }
    });
    result.unwrap_or(ptr::null_mut())
}

/// Destroys a handle created by [`mumbo_voice_create`]. Safe to call with NULL.
///
/// # Safety
///
/// `handle` must be either NULL or a pointer previously returned by
/// [`mumbo_voice_create`] that has not yet been destroyed.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_destroy(handle: *mut MumboVoiceHandle) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return;
        }
        // SAFETY: Caller guarantees `handle` came from `Box::into_raw` and is freed once.
        drop(unsafe { Box::from_raw(handle) });
    }));
}

/// Connects the voice session using a UTF-8 JSON payload describing
/// `VoiceJoinParams` (plus optional `options`). Returns `0` on success.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `token_json` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_connect(
    handle: *mut MumboVoiceHandle,
    token_json: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || token_json.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `token_json` is non-null and caller guarantees NUL-termination.
        let raw = match unsafe { CStr::from_ptr(token_json) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };

        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };

        let mut req: FfiConnectRequest = match serde_json::from_str(raw) {
            Ok(req) => req,
            Err(err) => {
                session.last_error = Some(err.to_string());
                return MUMBO_VOICE_ERR_JSON;
            }
        };

        if (req.audio_mix.is_some() || !req.audio_mix_speakers.is_empty())
            && validate_speaker_preferences(&req.audio_mix_speakers).is_err()
        {
            zeroize_string(&mut req.token);
            session.last_error = Some("invalid audio_mix_speakers preference".to_string());
            return MUMBO_VOICE_ERR_INVALID_ARG;
        }

        let options = req.take_media_options(&session.transport);
        let e2ee_cfg = match E2eeConfig::from_media_options(&options) {
            Ok(cfg) => cfg,
            Err(err) => {
                zeroize_string(&mut req.token);
                session.last_error = Some(err.to_string());
                return MUMBO_VOICE_ERR_TRANSPORT;
            }
        };
        #[cfg(not(feature = "livekit"))]
        if let Err(err) = session.e2ee.configure(e2ee_cfg) {
            zeroize_string(&mut req.token);
            session.last_error = Some(err.to_string());
            return MUMBO_VOICE_ERR_TRANSPORT;
        }
        #[cfg(feature = "livekit")]
        let _ = e2ee_cfg;

        let room_name = req.room_name.clone();
        let channel_id = req.channel_id.clone();
        let identity = req.identity.clone();
        let url = req.url.clone();
        let audio_mix_cfg = req.audio_mix.take();
        let audio_mix_speakers = std::mem::take(&mut req.audio_mix_speakers);
        let e2ee_active_for_mix = options.e2ee_enabled
            || options.e2ee_mode != "none"
            || options.e2ee_config.as_ref().is_some_and(|c| c.enabled);
        let mut params = VoiceJoinParams {
            url: req.url,
            token: req.token,
            channel_id: req.channel_id,
            room_name: req.room_name,
            identity: req.identity,
            display_name: req.display_name,
            voice_node_id: req.voice_node_id,
            voice_node_region: req.voice_node_region,
            stream_node_id: req.stream_node_id,
            stream_node_region: req.stream_node_region,
            stream_split: req.stream_split,
            live_room_name: req.live_room_name,
        };

        let already_active = matches!(
            session.transport.state(),
            VoiceConnectionState::Connecting
                | VoiceConnectionState::Connected
                | VoiceConnectionState::Reconnecting { .. }
        );
        let mut configured_audio_mix_before_connect = false;
        if !already_active {
            if let Some(token_config) = audio_mix_cfg {
                #[cfg(not(feature = "livekit"))]
                let has_e2ee_key = session.e2ee.status().has_key;
                #[cfg(feature = "livekit")]
                let has_e2ee_key = session.transport.e2ee_status().has_key;
                let mix_session_cfg = AudioMixSessionConfig {
                    token_config,
                    e2ee_active: e2ee_active_for_mix,
                    has_e2ee_key,
                    own_identity: if identity.is_empty() {
                        None
                    } else {
                        Some(identity.clone())
                    },
                    server_audio_mix_supported: None,
                    speakers: audio_mix_speakers,
                };
                if let Err(err) = session.transport.configure_audio_mix(mix_session_cfg) {
                    zeroize_string(&mut params.token);
                    session.last_error = Some(err.to_string());
                    return MUMBO_VOICE_ERR_INVALID_ARG;
                }
                configured_audio_mix_before_connect = true;
            }
        }

        #[cfg(not(feature = "livekit"))]
        {
            session.video_stage.reset_session();
            session.loopback.stop();
        }
        let connect_res = session.transport.connect(params.clone(), options);
        zeroize_string(&mut params.token);

        match connect_res {
            Ok(()) => {
                session.active_room = Some(room_name);
                session.active_channel_id = Some(channel_id);
                session.active_identity = Some(identity);
                #[cfg(not(feature = "livekit"))]
                {
                    session.video_stage.reset_session();
                    session.active_url = Some(url.clone());
                    session.channel_switch_validator.reset();
                    session.channel_switch_inbox.clear();
                }
                session.transmitting = false;
                session.ptt_active = false;
                session.last_error = None;
                drop(session);
                if let Ok(mut active_url) = unsafe { &*handle }.active_url.lock() {
                    *active_url = Some(url);
                }
                MUMBO_VOICE_OK
            }
            Err(err) => {
                if configured_audio_mix_before_connect {
                    session.transport.reset_audio_mix();
                }
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Disconnects the voice session. Returns `0` on success.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_disconnect(handle: *mut MumboVoiceHandle) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };

        match session.transport.disconnect() {
            Ok(()) => {
                #[cfg(not(feature = "livekit"))]
                session.loopback.stop();
                session.transmitting = false;
                session.ptt_active = false;
                session.active_room = None;
                session.active_channel_id = None;
                session.active_identity = None;
                #[cfg(not(feature = "livekit"))]
                {
                    session.video_stage.reset_session();
                    session.active_url = None;
                    session.e2ee.clear_and_zeroize();
                    session.channel_switch_validator.reset();
                    session.channel_switch_inbox.clear();
                }
                session.last_error = None;
                drop(session);
                if let Ok(mut active_url) = unsafe { &*handle }.active_url.lock() {
                    *active_url = None;
                }
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Sets the local microphone mute state. Returns `0` on success.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_muted(handle: *mut MumboVoiceHandle, muted: bool) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };

        match session.transport.set_muted(muted) {
            Ok(()) => {
                if muted {
                    session.transmitting = false;
                    session.ptt_active = false;
                }
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Sets the local output deafen state. Returns `0` on success.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_deafened(
    handle: *mut MumboVoiceHandle,
    deafened: bool,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };

        match session.transport.set_deafened(deafened) {
            Ok(()) => {
                if deafened {
                    session.transmitting = false;
                    session.ptt_active = false;
                }
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Updates connection options (`auto_reconnect` and diagnostic `force_relay`)
/// on `handle`. Takes effect on the next `mumbo_voice_connect` call.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_connection_options(
    handle: *mut MumboVoiceHandle,
    auto_reconnect: bool,
    force_relay: bool,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        match session
            .transport
            .set_connection_options(auto_reconnect, force_relay)
        {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Updates user-selectable audio quality settings (`target_bitrate_bps` in bps,
/// `hi_res_audio`, and speech-only post-VAD `post_vad_agc_enabled`).
/// Passing `0` for `target_bitrate_bps` resets to the channel preset default (`128_000` for voice).
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_audio_quality(
    handle: *mut MumboVoiceHandle,
    target_bitrate_bps: u32,
    hi_res_audio: bool,
    post_vad_agc_enabled: bool,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        let target = if target_bitrate_bps == 0 {
            None
        } else {
            Some(crate::clamp_bitrate_bps(u64::from(target_bitrate_bps)))
        };
        match session
            .transport
            .set_audio_quality(target, hi_res_audio, post_vad_agc_enabled)
        {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Sets whether the local client is actively transmitting audio (PTT / VAD).
/// Returns `0` on success.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_transmitting(
    handle: *mut MumboVoiceHandle,
    transmitting: bool,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };

        #[cfg(feature = "livekit")]
        {
            match session.transport.set_transmitting(transmitting) {
                Ok(()) => {
                    session.transmitting = session.transport.is_transmitting();
                    session.last_error = None;
                    MUMBO_VOICE_OK
                }
                Err(err) => {
                    session.last_error = Some(err.to_string());
                    MUMBO_VOICE_ERR_TRANSPORT
                }
            }
        }

        #[cfg(not(feature = "livekit"))]
        {
            if !matches!(session.transport.state(), VoiceConnectionState::Connected) {
                session.last_error = Some("voice transport is not connected".to_string());
                return MUMBO_VOICE_ERR_TRANSPORT;
            }

            let options = session.transport.media_options();
            session.transmitting = transmitting
                && !options.muted
                && !options.deafened
                && !session.loopback.is_uplink_paused();
            session.last_error = None;
            MUMBO_VOICE_OK
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Updates the dual-threshold VAD hysteresis configuration on `handle`.
/// Non-finite and out-of-range parameters are safely clamped.
/// Returns `0` on success.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_vad_config(
    handle: *mut MumboVoiceHandle,
    lower_threshold: f32,
    upper_threshold: f32,
    hold_duration_ms: f64,
    min_attack_frames: u32,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        let config = VadConfig::new(
            lower_threshold,
            upper_threshold,
            hold_duration_ms,
            min_attack_frames,
        );
        session.vad_config = config;
        #[cfg(feature = "livekit")]
        session.transport.set_vad_config(config);
        session.last_error = None;
        MUMBO_VOICE_OK
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Updates Push-to-Talk active state on `handle`, enforcing `deafened => muted`
/// and preventing transmission when disconnected or muted.
/// Returns `0` on success.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_ptt_active(
    handle: *mut MumboVoiceHandle,
    active: bool,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };

        #[cfg(feature = "livekit")]
        {
            match session.transport.set_ptt_active(active) {
                Ok(()) => {
                    let options = session.transport.media_options();
                    session.ptt_active = active && !options.muted && !options.deafened;
                    session.transmitting = session.transport.is_transmitting();
                    session.last_error = None;
                    MUMBO_VOICE_OK
                }
                Err(err) => {
                    session.last_error = Some(err.to_string());
                    MUMBO_VOICE_ERR_TRANSPORT
                }
            }
        }

        #[cfg(not(feature = "livekit"))]
        {
            if !matches!(session.transport.state(), VoiceConnectionState::Connected) {
                session.last_error = Some("voice transport is not connected".to_string());
                return MUMBO_VOICE_ERR_TRANSPORT;
            }
            let options = session.transport.media_options();
            let effective = active
                && !options.muted
                && !options.deafened
                && !session.loopback.is_uplink_paused();
            session.ptt_active = effective;
            session.transmitting = effective;
            session.last_error = None;
            MUMBO_VOICE_OK
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Returns a heap-allocated NUL-terminated JSON snapshot of the current session
/// state. Caller must free the returned pointer with [`mumbo_voice_free_string`].
/// Returns NULL if `handle` is NULL or serialization fails.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_state_json(handle: *mut MumboVoiceHandle) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };

        let json = match serde_json::to_string(&session.snapshot()) {
            Ok(j) => j,
            Err(_) => return ptr::null_mut(),
        };

        match CString::new(json) {
            Ok(cstr) => cstr.into_raw(),
            Err(_) => ptr::null_mut(),
        }
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Acquires a local-only microphone preview lease (zero room uplink).
/// Returns `0` on success, non-zero on error.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_start_local_mic_preview(handle: *mut MumboVoiceHandle) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        match session.transport.start_local_mic_preview() {
            Ok(_) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Releases a local-only microphone preview lease. Returns `0` on success.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_stop_local_mic_preview(handle: *mut MumboVoiceHandle) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        match session.transport.stop_local_mic_preview() {
            Ok(_) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Returns whether a local-only microphone preview lease is currently active.
/// Returns `false` if `handle` is NULL.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_is_local_mic_preview_active(
    handle: *mut MumboVoiceHandle,
) -> bool {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return false;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        match unsafe { &*handle }.session.lock() {
            Ok(session) => session.transport.is_local_mic_preview_active(),
            Err(_) => false,
        }
    }));
    result.unwrap_or(false)
}

/// Returns the latest normalized local-only microphone preview level in `[0.0, 1.0]`.
/// Returns `0.0` if `handle` is NULL or preview is inactive.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_local_mic_preview_level(handle: *mut MumboVoiceHandle) -> f32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return 0.0;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        match unsafe { &*handle }.session.lock() {
            Ok(session) => session.transport.local_mic_preview_level(),
            Err(_) => 0.0,
        }
    }));
    result.unwrap_or(0.0)
}

/// Returns the latest pre-mute normalized local input monitor level in `[0.0, 1.0]`.
/// Remains live while muted or deafened when pre-mute frames are observed, and
/// returns `0.0` if `handle` is NULL, disconnected, silent, stale, or lock poisoned.
///
/// Never affects uplink transmission, `set_local_pub_muted`, `is_speaking`, or
/// `local_audio_level`.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_local_input_monitor_level(
    handle: *mut MumboVoiceHandle,
) -> f32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return 0.0;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        match unsafe { &*handle }.session.lock() {
            Ok(session) => session.transport.local_input_monitor_level(),
            Err(_) => 0.0,
        }
    }));
    result.unwrap_or(0.0)
}

/// Returns the latest pre-mute local input monitor level in calibrated dBFS
/// (`[-60.0, 0.0]`). Returns `-60.0` if `handle` is NULL, disconnected, silent,
/// stale, or lock poisoned.
///
/// Never affects uplink transmission, `set_local_pub_muted`, `is_speaking`, or
/// `local_audio_level`.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_local_input_monitor_dbfs(
    handle: *mut MumboVoiceHandle,
) -> f32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return crate::METER_FLOOR_DBFS;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        match unsafe { &*handle }.session.lock() {
            Ok(session) => session.transport.local_input_monitor_dbfs(),
            Err(_) => crate::METER_FLOOR_DBFS,
        }
    }));
    result.unwrap_or(crate::METER_FLOOR_DBFS)
}

/// Feeds a host-observed pre-mute normalized input level into the local-only
/// input monitor meter. Non-finite (`NaN`/`Inf`) values sanitize to `0.0` and
/// finite values clamp to `[0.0, 1.0]`.
///
/// Returns `MUMBO_VOICE_ERR_INVALID_ARG` if `handle` is NULL.
/// Never leaves the local process and never affects uplink audio,
/// `set_local_pub_muted`, `is_speaking`, or `local_audio_level`.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_observe_local_input_monitor_level(
    handle: *mut MumboVoiceHandle,
    raw_level: f32,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_INVALID_ARG;
        }
        let sanitized = crate::sanitize_audio_level(raw_level);
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        session
            .transport
            .observe_local_input_monitor_level(sanitized);
        MUMBO_VOICE_OK
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Feeds a host-observed pre-mute PCM16 frame into the local-only input monitor
/// meter with zero heap allocation.
///
/// Rejects `sample_count > MAX_LOCAL_INPUT_MONITOR_PCM_SAMPLES` with
/// `MUMBO_VOICE_ERR_INVALID_ARG` to guard against runaway reads.
/// Never leaves the local process and never affects uplink audio,
/// `set_local_pub_muted`, `is_speaking`, or `local_audio_level`.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `samples_ptr` must be NULL or point to at least `sample_count` readable `i16` values.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_observe_local_input_monitor_pcm_i16(
    handle: *mut MumboVoiceHandle,
    samples_ptr: *const i16,
    sample_count: usize,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || samples_ptr.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        if sample_count > crate::MAX_LOCAL_INPUT_MONITOR_PCM_SAMPLES {
            return MUMBO_VOICE_ERR_INVALID_ARG;
        }
        let samples: &[i16] = if sample_count == 0 {
            &[]
        } else {
            // SAFETY: `samples_ptr` is non-null and caller guarantees `sample_count` readable elements.
            unsafe { std::slice::from_raw_parts(samples_ptr, sample_count) }
        };
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        session
            .transport
            .observe_local_input_monitor_pcm_i16(samples);
        MUMBO_VOICE_OK
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Returns a heap-allocated NUL-terminated JSON snapshot matching
/// `LiveTracksSnapshot`. Never contains JWTs, room join tokens, or WHIP
/// `stream_key` values. Caller must release the returned pointer with
/// [`mumbo_voice_free_string`].
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_live_tracks_json(
    handle: *mut MumboVoiceHandle,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };
        #[cfg(feature = "livekit")]
        let json = match serde_json::to_string(&session.transport.live_tracks_snapshot()) {
            Ok(s) => s,
            Err(_) => return ptr::null_mut(),
        };
        #[cfg(not(feature = "livekit"))]
        let json = {
            let deafened = session.transport.media_options().deafened;
            let stream_status = session.transport.stream_room_status();
            let mut snapshot = session.video_stage.snapshot(deafened);
            snapshot.stream_split = stream_status.stream_split;
            snapshot.stream_node_id = stream_status.stream_node_id;
            snapshot.stream_room_state = stream_room_state_label(&stream_status.state).to_string();
            match serde_json::to_string(&snapshot) {
                Ok(s) => s,
                Err(_) => return ptr::null_mut(),
            }
        };
        match CString::new(json) {
            Ok(cstr) => cstr.into_raw(),
            Err(_) => ptr::null_mut(),
        }
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Explicitly subscribes or unsubscribes a remote video track by `TrackSid`.
/// Enforces a maximum of 2 concurrently subscribed remote video tracks;
/// attempting a 3rd returns [`MUMBO_VOICE_ERR_LIMIT`].
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `track_sid` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_video_track_subscribed(
    handle: *mut MumboVoiceHandle,
    track_sid: *const c_char,
    subscribed: bool,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || track_sid.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `track_sid` is non-null and caller guarantees NUL-termination.
        let sid = match unsafe { CStr::from_ptr(track_sid) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        #[cfg(feature = "livekit")]
        let res = session
            .transport
            .set_video_track_subscribed(sid, subscribed);
        #[cfg(not(feature = "livekit"))]
        let res = session
            .video_stage
            .request_video_track_subscription(sid, subscribed)
            .map(|_| ());
        match res {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error =
                    Some(crate::video_stage::sanitize_stage_error(&err.to_string()));
                map_video_stage_error(err)
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Polls the latest decoded RGBA8888 (`[R, G, B, A]`) frame for a subscribed
/// remote video track into a caller-owned buffer.
///
/// Passing `dst_ptr == NULL` with `dst_len == 0` is allowed as a size probe
/// and returns [`MUMBO_VOICE_ERR_BUFFER_TOO_SMALL`] (with `out_width`,
/// `out_height`, and `out_stride` populated) when a frame is available.
/// Passing `dst_ptr == NULL` with `dst_len > 0` returns [`MUMBO_VOICE_ERR_NULL`].
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `track_sid` must be NULL or a valid NUL-terminated UTF-8 C string.
/// `dst_ptr` must be valid for writes of `dst_len` bytes when non-NULL.
/// Output pointers may be NULL; when non-NULL they must be valid for writes.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_poll_video_frame_rgba(
    handle: *mut MumboVoiceHandle,
    track_sid: *const c_char,
    dst_ptr: *mut u8,
    dst_len: usize,
    out_width: *mut u32,
    out_height: *mut u32,
    out_stride: *mut u32,
    out_timestamp_us: *mut i64,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || track_sid.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        if dst_ptr.is_null() && dst_len > 0 {
            return MUMBO_VOICE_ERR_NULL;
        }
        if dst_len > isize::MAX as usize {
            return MUMBO_VOICE_ERR_INVALID_ARG;
        }
        // SAFETY: `track_sid` is non-null and caller guarantees NUL-termination.
        let sid = match unsafe { CStr::from_ptr(track_sid) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };
        let dst = if dst_len == 0 {
            &mut []
        } else {
            // SAFETY: `dst_ptr` is non-null and valid for `dst_len` writable bytes.
            unsafe { std::slice::from_raw_parts_mut(dst_ptr, dst_len) }
        };
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        #[cfg_attr(feature = "livekit", allow(unused_mut))]
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        #[cfg(feature = "livekit")]
        let poll_res = session.transport.poll_video_frame_rgba(sid, dst);
        #[cfg(not(feature = "livekit"))]
        let poll_res = session.video_stage.poll_video_frame_rgba(sid, dst);
        match poll_res {
            Ok(meta) => {
                if !out_width.is_null() {
                    // SAFETY: Caller guarantees non-null `out_width` is writable.
                    unsafe { *out_width = meta.width };
                }
                if !out_height.is_null() {
                    // SAFETY: Caller guarantees non-null `out_height` is writable.
                    unsafe { *out_height = meta.height };
                }
                if !out_stride.is_null() {
                    // SAFETY: Caller guarantees non-null `out_stride` is writable.
                    unsafe { *out_stride = meta.stride };
                }
                if !out_timestamp_us.is_null() {
                    // SAFETY: Caller guarantees non-null `out_timestamp_us` is writable.
                    unsafe { *out_timestamp_us = meta.timestamp_us };
                }
                MUMBO_VOICE_OK
            }
            Err(VideoStageError::BufferTooSmall {
                width,
                height,
                stride,
            }) => {
                if !out_width.is_null() {
                    // SAFETY: Caller guarantees non-null `out_width` is writable.
                    unsafe { *out_width = width };
                }
                if !out_height.is_null() {
                    // SAFETY: Caller guarantees non-null `out_height` is writable.
                    unsafe { *out_height = height };
                }
                if !out_stride.is_null() {
                    // SAFETY: Caller guarantees non-null `out_stride` is writable.
                    unsafe { *out_stride = stride };
                }
                MUMBO_VOICE_ERR_BUFFER_TOO_SMALL
            }
            Err(err) => map_video_stage_error(err),
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Sets independent playback gain for a `screen_share_audio` / WHIP audio track
/// without altering remote microphone volume or global deafen state.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `track_sid` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_screen_audio_volume(
    handle: *mut MumboVoiceHandle,
    track_sid: *const c_char,
    volume: f32,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        let sid_opt = if track_sid.is_null() {
            None
        } else {
            // SAFETY: `track_sid` is non-null and caller guarantees NUL-termination.
            match unsafe { CStr::from_ptr(track_sid) }.to_str() {
                Ok(s) if s.trim().is_empty() => None,
                Ok(s) => Some(s),
                Err(_) => return MUMBO_VOICE_ERR_UTF8,
            }
        };
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        #[cfg(feature = "livekit")]
        let res = session
            .transport
            .set_screen_audio_volume(sid_opt, volume)
            .map(|_| ());
        #[cfg(not(feature = "livekit"))]
        let res = session
            .video_stage
            .set_screen_audio_volume(sid_opt, volume)
            .map(|_| ());
        match res {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error =
                    Some(crate::video_stage::sanitize_stage_error(&err.to_string()));
                map_video_stage_error(err)
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Enables or disables local screen-share video publishing (track 1).
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `preset_json` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_screen_share_enabled(
    handle: *mut MumboVoiceHandle,
    enabled: bool,
    preset_json: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        let raw_json = if preset_json.is_null() {
            None
        } else {
            // SAFETY: `preset_json` is non-null and caller guarantees NUL-termination.
            match unsafe { CStr::from_ptr(preset_json) }.to_str() {
                Ok(s) => Some(s),
                Err(_) => return MUMBO_VOICE_ERR_UTF8,
            }
        };
        let config = match ScreenSharePublishConfig::parse_json(raw_json) {
            Ok(cfg) => cfg,
            Err(err) => return map_video_stage_error(err),
        };
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        #[cfg(feature = "livekit")]
        let res = session.transport.set_screen_share_enabled(enabled, config);
        #[cfg(not(feature = "livekit"))]
        let res = {
            let preset = config.preset;
            if !enabled {
                session
                    .video_stage
                    .set_local_screen_share_state(false, preset, None, None);
                Ok(())
            } else if !session.transport.media_options().allow_screen_share {
                let msg = "screen share disabled by options.allow_screen_share".to_string();
                session.video_stage.set_local_screen_share_state(
                    false,
                    preset,
                    None,
                    Some(msg.clone()),
                );
                Err(VideoStageError::InvalidArg(msg))
            } else if session.transport.is_stream_split()
                && !matches!(
                    session.transport.stream_room_status().state,
                    VoiceConnectionState::Connected
                )
            {
                let msg = "cannot start screen share in split mode without connected stream room"
                    .to_string();
                session.video_stage.set_local_screen_share_state(
                    false,
                    preset,
                    None,
                    Some(msg.clone()),
                );
                Err(VideoStageError::Transport(msg))
            } else if !matches!(session.transport.state(), VoiceConnectionState::Connected) {
                let msg = "cannot start screen share while disconnected".to_string();
                session.video_stage.set_local_screen_share_state(
                    false,
                    preset,
                    None,
                    Some(msg.clone()),
                );
                Err(VideoStageError::Transport(msg))
            } else {
                let msg = "DesktopCapturer unavailable in mock build".to_string();
                session.video_stage.set_local_screen_share_state(
                    false,
                    preset,
                    None,
                    Some(msg.clone()),
                );
                Err(VideoStageError::Transport(msg))
            }
        };
        match res {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error =
                    Some(crate::video_stage::sanitize_stage_error(&err.to_string()));
                map_video_stage_error(err)
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Connects an independent secondary Live-Stream room using a UTF-8 JSON
/// payload matching `StreamRoomJoinParams` (`url`, `token`, `room_name`, plus
/// optional `channel_id`, `stream_node_id`, `stream_node_region`, `identity`,
/// `display_name`, `role`). Scrubs `token` on every exit path and preserves
/// the active primary voice session if connecting fails.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `token_json` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_connect_stream_room(
    handle: *mut MumboVoiceHandle,
    token_json: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || token_json.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `token_json` is non-null and caller guarantees NUL-termination.
        let raw = match unsafe { CStr::from_ptr(token_json) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        let mut req: FfiStreamConnectRequest = match serde_json::from_str(raw) {
            Ok(req) => req,
            Err(err) => {
                session.last_error = Some(sanitize_stream_room_error(&err.to_string()));
                return MUMBO_VOICE_ERR_JSON;
            }
        };
        let token = std::mem::take(&mut req.token);
        let params = StreamRoomJoinParams {
            url: req.url,
            token,
            channel_id: req.channel_id,
            room_name: req.room_name,
            stream_node_id: req.stream_node_id,
            stream_node_region: req.stream_node_region,
            identity: req.identity,
            display_name: req.display_name,
            role: req.role,
        };
        match session.transport.connect_stream_room(params) {
            Ok(()) => {
                #[cfg(not(feature = "livekit"))]
                {
                    let status = session.transport.stream_room_status();
                    session.video_stage.set_stream_room_metadata(
                        status.stream_split,
                        status.stream_node_id,
                        stream_room_state_label(&status.state).to_string(),
                    );
                }
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                let sanitized = sanitize_stream_room_error(&err.to_string());
                #[cfg(not(feature = "livekit"))]
                {
                    let status = session.transport.stream_room_status();
                    session.video_stage.set_stream_room_metadata(
                        status.stream_split,
                        status.stream_node_id,
                        stream_room_state_label(&status.state).to_string(),
                    );
                }
                session.last_error = Some(sanitized);
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Disconnects the secondary Live-Stream room without disturbing the active
/// primary voice session. Idempotent when already disconnected.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_disconnect_stream_room(handle: *mut MumboVoiceHandle) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        match session.transport.disconnect_stream_room() {
            Ok(()) => {
                #[cfg(not(feature = "livekit"))]
                {
                    let status = session.transport.stream_room_status();
                    session.video_stage.set_stream_room_metadata(
                        status.stream_split,
                        status.stream_node_id,
                        stream_room_state_label(&status.state).to_string(),
                    );
                }
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(sanitize_stream_room_error(&err.to_string()));
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Returns a heap-allocated NUL-terminated strictly redacted JSON snapshot
/// matching `StreamRoomStatusSnapshot`. Never contains JWTs, stream keys, or
/// URL query strings.
/// Caller must free the returned pointer with [`mumbo_voice_free_string`].
/// Returns NULL if `handle` is NULL or serialization fails.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_stream_room_status_json(
    handle: *mut MumboVoiceHandle,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };
        let mut status = session.transport.stream_room_status();
        status.last_error = status.last_error.map(|e| sanitize_stream_room_error(&e));
        let Ok(json) = serde_json::to_string(&status) else {
            return ptr::null_mut();
        };
        CString::new(json)
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Frees a string returned by [`mumbo_voice_state_json`], [`mumbo_voice_qos_json`],
/// [`mumbo_voice_noise_suppression_status_json`],
/// [`mumbo_voice_audio_role_status_json`],
/// [`mumbo_voice_list_audio_devices_json`], [`mumbo_voice_poll_channel_switch_json`],
/// [`mumbo_voice_switch_status_json`], [`mumbo_voice_live_tracks_json`],
/// [`mumbo_voice_stream_room_status_json`],
/// [`mumbo_voice_audio_mix_poll_actions_json`],
/// [`mumbo_voice_audio_mix_status_json`], or
/// `out_ack_json` from [`mumbo_voice_handle_channel_switch_rpc`]. Safe to call with NULL.
///
/// # Safety
///
/// `ptr` must be either NULL or a pointer previously returned by one of the
/// allocating `mumbo_voice_*` functions that has not yet been freed.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_free_string(ptr: *mut c_char) {
    let _ = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if ptr.is_null() {
            return;
        }
        // SAFETY: Caller guarantees `ptr` came from `CString::into_raw` and is freed once.
        drop(unsafe { CString::from_raw(ptr) });
    }));
}

/// Installs E2EE key material for either the shared slot (`participant_id` NULL or empty)
/// or a specific participant. `input_mode`: `0` = passphrase (`PBKDF2`), `1` = raw bytes (`HKDF`).
/// Key bytes are copied and immediately zeroized on error or clear.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `participant_id` must be NULL or a valid NUL-terminated UTF-8 string.
/// `key_ptr` must be valid for reads of `key_len` bytes when non-NULL.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_e2ee_key(
    handle: *mut MumboVoiceHandle,
    participant_id: *const c_char,
    key_index: i32,
    key_ptr: *const u8,
    key_len: usize,
    input_mode: i32,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || key_ptr.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        if key_len == 0 {
            return MUMBO_VOICE_ERR_INVALID_ARG;
        }
        let parsed_mode = match E2eeKeyInputMode::from_abi_code(input_mode) {
            Ok(mode) => mode,
            Err(_) => return MUMBO_VOICE_ERR_INVALID_ARG,
        };
        let pid = if participant_id.is_null() {
            None
        } else {
            // SAFETY: non-null C string guaranteed by caller.
            match unsafe { CStr::from_ptr(participant_id) }.to_str() {
                Ok(s) => Some(s),
                Err(_) => return MUMBO_VOICE_ERR_UTF8,
            }
        };
        // SAFETY: `key_ptr` is non-null and valid for `key_len` bytes.
        let key_bytes = unsafe { std::slice::from_raw_parts(key_ptr, key_len) }.to_vec();

        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };

        #[cfg(feature = "livekit")]
        let res = session
            .transport
            .set_e2ee_key(pid, key_index, key_bytes, parsed_mode);
        #[cfg(not(feature = "livekit"))]
        let res = session.e2ee.set_key(pid, key_index, key_bytes, parsed_mode);

        match res {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Rotates E2EE key material. Pass `key_index < 0` to auto-advance `(current + 1) % key_ring_size`.
/// `input_mode`: `0` = passphrase (`PBKDF2`), `1` = raw bytes (`HKDF`).
///
/// # Safety
///
/// Same pointer validity requirements as [`mumbo_voice_set_e2ee_key`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_rotate_e2ee_key(
    handle: *mut MumboVoiceHandle,
    participant_id: *const c_char,
    key_index: i32,
    key_ptr: *const u8,
    key_len: usize,
    input_mode: i32,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || key_ptr.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        if key_len == 0 {
            return MUMBO_VOICE_ERR_INVALID_ARG;
        }
        let parsed_mode = match E2eeKeyInputMode::from_abi_code(input_mode) {
            Ok(mode) => mode,
            Err(_) => return MUMBO_VOICE_ERR_INVALID_ARG,
        };
        let pid = if participant_id.is_null() {
            None
        } else {
            // SAFETY: non-null C string guaranteed by caller.
            match unsafe { CStr::from_ptr(participant_id) }.to_str() {
                Ok(s) => Some(s),
                Err(_) => return MUMBO_VOICE_ERR_UTF8,
            }
        };
        let target_index = if key_index < 0 { None } else { Some(key_index) };
        // SAFETY: `key_ptr` is non-null and valid for `key_len` bytes.
        let key_bytes = unsafe { std::slice::from_raw_parts(key_ptr, key_len) }.to_vec();

        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };

        #[cfg(feature = "livekit")]
        let res = session
            .transport
            .rotate_e2ee_key(pid, target_index, key_bytes, parsed_mode);
        #[cfg(not(feature = "livekit"))]
        let res = session
            .e2ee
            .rotate_key(pid, target_index, key_bytes, parsed_mode);

        match res {
            Ok(_) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Advances the SFrame ratchet for the shared slot or `participant_id`.
/// Pass `key_index < 0` to ratchet the currently active key index.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `participant_id` must be NULL or a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_ratchet_e2ee_key(
    handle: *mut MumboVoiceHandle,
    participant_id: *const c_char,
    key_index: i32,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        let pid = if participant_id.is_null() {
            None
        } else {
            // SAFETY: non-null C string guaranteed by caller.
            match unsafe { CStr::from_ptr(participant_id) }.to_str() {
                Ok(s) => Some(s),
                Err(_) => return MUMBO_VOICE_ERR_UTF8,
            }
        };
        let target_index = if key_index < 0 { None } else { Some(key_index) };

        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };

        #[cfg(feature = "livekit")]
        let res = session.transport.ratchet_e2ee_key(pid, target_index);
        #[cfg(not(feature = "livekit"))]
        let res = session.e2ee.record_ratchet(pid, target_index);

        match res {
            Ok(_) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Clears and volatile-zeroizes all held E2EE key material on `handle`.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_clear_e2ee_keys(handle: *mut MumboVoiceHandle) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        #[cfg(feature = "livekit")]
        session.transport.clear_e2ee_keys();
        #[cfg(not(feature = "livekit"))]
        session.e2ee.clear_and_zeroize();
        session.last_error = None;
        MUMBO_VOICE_OK
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Returns a heap-allocated NUL-terminated JSON snapshot of available audio
/// input/output devices and currently selected device IDs (`AudioDeviceList`).
/// Caller must release the returned pointer with [`mumbo_voice_free_string`].
/// Returns NULL if `handle` is NULL or serialization fails.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_list_audio_devices_json(
    handle: *mut MumboVoiceHandle,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };
        let devices = session.transport.list_audio_devices();
        let Ok(json) = serde_json::to_string(&devices) else {
            return ptr::null_mut();
        };
        CString::new(json)
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Selects the preferred audio input (microphone) device by UTF-8 device ID.
/// Passing NULL or an empty string resets to the system default device.
/// Returns `0` on success, `MUMBO_VOICE_ERR_NULL` if `handle` is NULL,
/// `MUMBO_VOICE_ERR_UTF8` on invalid UTF-8, or `MUMBO_VOICE_ERR_TRANSPORT` on error.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `device_id` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_input_device(
    handle: *mut MumboVoiceHandle,
    device_id: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        let parsed_id = if device_id.is_null() {
            None
        } else {
            // SAFETY: `device_id` is non-null and caller guarantees NUL-termination.
            match unsafe { CStr::from_ptr(device_id) }.to_str() {
                Ok(s) => Some(s),
                Err(_) => return MUMBO_VOICE_ERR_UTF8,
            }
        };
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        match session.transport.set_input_device(parsed_id) {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Selects the preferred audio output (speaker/headset) device by UTF-8 device ID.
/// Passing NULL or an empty string resets to the system default device.
/// Returns `0` on success, `MUMBO_VOICE_ERR_NULL` if `handle` is NULL,
/// `MUMBO_VOICE_ERR_UTF8` on invalid UTF-8, or `MUMBO_VOICE_ERR_TRANSPORT` on error.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `device_id` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_output_device(
    handle: *mut MumboVoiceHandle,
    device_id: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        let parsed_id = if device_id.is_null() {
            None
        } else {
            // SAFETY: `device_id` is non-null and caller guarantees NUL-termination.
            match unsafe { CStr::from_ptr(device_id) }.to_str() {
                Ok(s) => Some(s),
                Err(_) => return MUMBO_VOICE_ERR_UTF8,
            }
        };
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        match session.transport.set_output_device(parsed_id) {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Returns a heap-allocated JSON snapshot of the latest [`AudioQoSStats`],
/// or NULL if `handle` is NULL or no QoS sample is available.
/// Caller must release with [`mumbo_voice_free_string`].
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_qos_json(handle: *mut MumboVoiceHandle) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };
        let Some(qos) = session.transport.qos_stats() else {
            return ptr::null_mut();
        };
        let Ok(json) = serde_json::to_string(&qos) else {
            return ptr::null_mut();
        };
        CString::new(json)
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Turns microphone noise suppression on or off, now and for later sessions on
/// this handle. Returns `0` on success.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_noise_suppression(
    handle: *mut MumboVoiceHandle,
    enabled: bool,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        session.transport.set_noise_suppression_enabled(enabled);
        MUMBO_VOICE_OK
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Returns a heap-allocated JSON object describing which noise suppressor is
/// processing microphone audio right now:
/// `{ active_backend, bypass_reason, rtf_ema, frames_processed, sample_rate_hz }`.
/// `active_backend` is `rnnoise`, `webrtc` or `none`.
/// Caller must free the returned pointer with [`mumbo_voice_free_string`].
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_noise_suppression_status_json(
    handle: *mut MumboVoiceHandle,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };
        let Ok(json) = serde_json::to_string(&session.transport.noise_suppression_status()) else {
            return ptr::null_mut();
        };
        CString::new(json)
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Sets the desktop audio session role (`"non_ducking_media"` or
/// `"system_call_mode"`) on `handle`. Returns `MUMBO_VOICE_OK` (0) on success,
/// `MUMBO_VOICE_ERR_NULL` (-1) on NULL handle or `role_name`,
/// `MUMBO_VOICE_ERR_UTF8` (-2) on invalid UTF-8,
/// `MUMBO_VOICE_ERR_INVALID_ARG` (-6) on unsupported role names, or
/// `MUMBO_VOICE_ERR_TRANSPORT` / `MUMBO_VOICE_ERR_INTERNAL` on failure.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `role_name` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_audio_role(
    handle: *mut MumboVoiceHandle,
    role_name: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || role_name.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `role_name` is non-null and caller guarantees NUL-termination.
        let raw = match unsafe { CStr::from_ptr(role_name) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        let role = match AudioRole::parse(raw) {
            Ok(r) => r,
            Err(err) => {
                session.last_error = Some(err.to_string());
                return MUMBO_VOICE_ERR_INVALID_ARG;
            }
        };
        match session.transport.set_audio_role(role) {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Returns a heap-allocated NUL-terminated strictly redacted JSON snapshot of
/// `AudioRoleStatus` containing only enum, boolean, and static mechanism fields
/// (never full environment variables, OS user paths, device IDs, or tokens).
/// Caller must free the returned pointer with [`mumbo_voice_free_string`].
/// Returns NULL if `handle` is NULL or serialization fails.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_audio_role_status_json(
    handle: *mut MumboVoiceHandle,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };
        let Ok(json) = serde_json::to_string(&session.transport.audio_role_status()) else {
            return ptr::null_mut();
        };
        CString::new(json)
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Validates an inbound `mumbo.channel.switch` RPC payload using `#219`'s
/// `ChannelSwitchValidator`, enqueuing accepted commands for
/// [`mumbo_voice_poll_channel_switch_json`].
/// When `out_ack_json` is non-NULL, writes a heap-allocated redacted `ChannelSwitchAck`
/// JSON string (caller must free via [`mumbo_voice_free_string`]).
///
/// # Safety
///
/// All non-NULL string pointers must be valid NUL-terminated UTF-8 C strings.
/// `out_ack_json` may be NULL or point to writable `char *` storage.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_handle_channel_switch_rpc(
    handle: *mut MumboVoiceHandle,
    caller_identity: *const c_char,
    rpc_request_id: *const c_char,
    payload_json: *const c_char,
    now_unix_ms: i64,
    out_ack_json: *mut *mut c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if !out_ack_json.is_null() {
            // SAFETY: caller guarantees writable storage when non-null.
            unsafe { *out_ack_json = ptr::null_mut() };
        }
        if handle.is_null()
            || caller_identity.is_null()
            || rpc_request_id.is_null()
            || payload_json.is_null()
        {
            return MUMBO_VOICE_ERR_NULL;
        }
        let caller = match unsafe { CStr::from_ptr(caller_identity) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };
        let req_id = match unsafe { CStr::from_ptr(rpc_request_id) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };
        let payload = match unsafe { CStr::from_ptr(payload_json) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };

        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };

        #[cfg(feature = "livekit")]
        let outcome =
            session
                .transport
                .handle_channel_switch_rpc(caller, req_id, payload, now_unix_ms);

        #[cfg(not(feature = "livekit"))]
        let outcome: Result<String, (u32, String, Option<String>)> = {
            let Some(active_room) = session.active_room.clone() else {
                let ack = ChannelSwitchAck {
                    accepted: false,
                    request_id: req_id.to_string(),
                    target_channel_id: None,
                    target_room_name: None,
                    error_code: Some("not_connected".to_string()),
                    message: Some("Channel switch RPC received while disconnected".to_string()),
                };
                if !out_ack_json.is_null() {
                    if let Ok(json) = serde_json::to_string(&ack) {
                        if let Ok(cstr) = CString::new(json) {
                            unsafe { *out_ack_json = cstr.into_raw() };
                        }
                    }
                }
                return MUMBO_VOICE_ERR_TRANSPORT;
            };
            let local_id = session.active_identity.clone();
            let active_url = session.active_url.clone();
            let remote_ids: std::collections::HashSet<String> = session
                .transport
                .participants()
                .into_iter()
                .map(|p| p.identity)
                .filter(|id| local_id.as_deref() != Some(id.as_str()))
                .collect();
            match session.channel_switch_validator.validate_rpc(
                payload,
                caller,
                req_id,
                &active_room,
                active_url.as_deref(),
                local_id.as_deref(),
                &remote_ids,
                now_unix_ms,
            ) {
                Ok(cmd) => {
                    let ack = ChannelSwitchAck::accepted(&cmd);
                    session.channel_switch_inbox.push(cmd);
                    Ok(serde_json::to_string(&ack).unwrap_or_default())
                }
                Err(err) => {
                    let ack = ChannelSwitchAck::rejected(req_id, &err);
                    Err((
                        crate::channel_switch_rpc_error_code(&err),
                        err.to_string(),
                        serde_json::to_string(&ack).ok(),
                    ))
                }
            }
        };

        match outcome {
            Ok(ack_json) => {
                if !out_ack_json.is_null() {
                    if let Ok(cstr) = CString::new(ack_json) {
                        unsafe { *out_ack_json = cstr.into_raw() };
                    }
                }
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            #[cfg(feature = "livekit")]
            Err(rpc_err) => {
                if !out_ack_json.is_null() {
                    if let Some(data) = rpc_err.data {
                        if let Ok(cstr) = CString::new(data) {
                            unsafe { *out_ack_json = cstr.into_raw() };
                        }
                    }
                }
                session.last_error = Some(rpc_err.message);
                MUMBO_VOICE_ERR_RPC_REJECTED
            }
            #[cfg(not(feature = "livekit"))]
            Err((_code, message, ack_opt)) => {
                if !out_ack_json.is_null() {
                    if let Some(ack_json) = ack_opt {
                        if let Ok(cstr) = CString::new(ack_json) {
                            unsafe { *out_ack_json = cstr.into_raw() };
                        }
                    }
                }
                session.last_error = Some(message);
                MUMBO_VOICE_ERR_RPC_REJECTED
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Pops and returns the next validated inbound `mumbo.channel.switch` command as
/// heap-allocated UTF-8 JSON, zeroizing the internal copy immediately.
/// Returns NULL if `handle` is NULL or no validated command is pending.
/// Caller must release with [`mumbo_voice_free_string`].
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_poll_channel_switch_json(
    handle: *mut MumboVoiceHandle,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };
        #[cfg(feature = "livekit")]
        let cmd_opt = session.transport.poll_channel_switch();
        #[cfg(not(feature = "livekit"))]
        let cmd_opt = session.channel_switch_inbox.pop();

        let Some(mut cmd) = cmd_opt else {
            return ptr::null_mut();
        };
        let serialized = serde_json::to_string(&cmd);
        zeroize_string(&mut cmd.token);
        match serialized {
            Ok(json) => CString::new(json)
                .map(CString::into_raw)
                .unwrap_or(ptr::null_mut()),
            Err(_) => ptr::null_mut(),
        }
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Starts or supersedes a client-initiated warm channel switch transition
/// (latest-wins). Returns the assigned monotonic `switch_generation` (`>= 1`),
/// or `0` on NULL handle, NULL/empty required strings, invalid UTF-8, or mutex
/// poison. Never accepts JWTs or E2EE keys.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// Non-null string pointers must be valid NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_switch_begin(
    handle: *mut MumboVoiceHandle,
    target_channel_id: *const c_char,
    target_room_name: *const c_char,
    target_server_url: *const c_char,
) -> u64 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || target_channel_id.is_null() || target_room_name.is_null() {
            return 0;
        }
        // SAFETY: Non-null pointers are guaranteed NUL-terminated by caller.
        let Ok(channel_id) = unsafe { CStr::from_ptr(target_channel_id) }.to_str() else {
            return 0;
        };
        let Ok(room_name) = unsafe { CStr::from_ptr(target_room_name) }.to_str() else {
            return 0;
        };
        if channel_id.trim().is_empty() || room_name.trim().is_empty() {
            return 0;
        }
        let server_url = if target_server_url.is_null() {
            None
        } else {
            match unsafe { CStr::from_ptr(target_server_url) }.to_str() {
                Ok(s) => Some(s),
                Err(_) => return 0,
            }
        };

        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let h = unsafe { &*handle };
        let same_server = {
            let Ok(active_url) = h.active_url.lock() else {
                return 0;
            };
            match (active_url.as_deref(), server_url) {
                (Some(cur), Some(target)) => is_same_server_origin(cur, target),
                _ => false,
            }
        };
        h.switch_coordinator
            .lock()
            .map(|mut coord| coord.begin(channel_id, room_name, same_server))
            .unwrap_or(0)
    }));
    result.unwrap_or(0)
}

/// Commits a generation-fenced channel switch using the same JSON schema as
/// [`mumbo_voice_connect`]. Zeroizes `token` on every exit path. Stale or
/// cancelled generations return [`MUMBO_VOICE_OK`] as a safe no-op without
/// touching the active room.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `token_json` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_switch_connect(
    handle: *mut MumboVoiceHandle,
    generation: u64,
    token_json: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || token_json.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `token_json` is non-null and caller guarantees NUL-termination.
        let raw = match unsafe { CStr::from_ptr(token_json) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };

        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let h = unsafe { &*handle };
        let mut session = match h.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };

        if !session.transport.is_switch_generation_current(generation) {
            return MUMBO_VOICE_OK;
        }

        let mut req: FfiConnectRequest = match serde_json::from_str(raw) {
            Ok(req) => req,
            Err(err) => {
                let msg = sanitize_switch_error(&err.to_string());
                session.transport.fail_warm_switch(generation, &msg);
                session.last_error = Some(msg);
                return MUMBO_VOICE_ERR_JSON;
            }
        };

        if (req.audio_mix.is_some() || !req.audio_mix_speakers.is_empty())
            && validate_speaker_preferences(&req.audio_mix_speakers).is_err()
        {
            zeroize_string(&mut req.token);
            let msg = "invalid audio_mix_speakers preference".to_string();
            session.transport.fail_warm_switch(generation, &msg);
            session.last_error = Some(msg);
            return MUMBO_VOICE_ERR_INVALID_ARG;
        }

        let options = req.take_media_options(&session.transport);

        let e2ee_cfg = match E2eeConfig::from_media_options(&options) {
            Ok(cfg) => cfg,
            Err(err) => {
                zeroize_string(&mut req.token);
                let msg = sanitize_switch_error(&err.to_string());
                session.transport.fail_warm_switch(generation, &msg);
                session.last_error = Some(msg);
                return MUMBO_VOICE_ERR_TRANSPORT;
            }
        };

        #[cfg(not(feature = "livekit"))]
        {
            let same_server = session
                .active_url
                .as_deref()
                .is_some_and(|cur| is_same_server_origin(cur, &req.url));
            let changing_room =
                session.active_room.as_deref() != Some(req.room_name.as_str()) || !same_server;
            let had_active_room = session.active_room.is_some();
            if had_active_room && changing_room {
                session.e2ee.clear_and_zeroize();
                if e2ee_cfg.enabled {
                    zeroize_string(&mut req.token);
                    let msg = "target room requires fresh E2EE key material".to_string();
                    session.transport.fail_warm_switch(generation, &msg);
                    session.last_error = Some(msg);
                    return MUMBO_VOICE_ERR_TRANSPORT;
                }
            } else if let Err(err) = session.e2ee.configure(e2ee_cfg) {
                zeroize_string(&mut req.token);
                let msg = sanitize_switch_error(&err.to_string());
                session.transport.fail_warm_switch(generation, &msg);
                session.last_error = Some(msg);
                return MUMBO_VOICE_ERR_TRANSPORT;
            }
            session.loopback.stop();
        }
        #[cfg(feature = "livekit")]
        let _ = e2ee_cfg;

        let room_name = req.room_name.clone();
        let channel_id = req.channel_id.clone();
        let identity = req.identity.clone();
        let url = req.url.clone();
        let audio_mix_cfg = req.audio_mix.take();
        let audio_mix_speakers = std::mem::take(&mut req.audio_mix_speakers);
        let e2ee_active_for_mix = options.e2ee_enabled
            || options.e2ee_mode != "none"
            || options.e2ee_config.as_ref().is_some_and(|c| c.enabled);
        let params = VoiceJoinParams {
            url: req.url,
            token: req.token,
            channel_id: req.channel_id,
            room_name: req.room_name,
            identity: req.identity,
            display_name: req.display_name,
            voice_node_id: req.voice_node_id,
            voice_node_region: req.voice_node_region,
            stream_node_id: req.stream_node_id,
            stream_node_region: req.stream_node_region,
            stream_split: req.stream_split,
            live_room_name: req.live_room_name,
        };

        match session
            .transport
            .switch_channel_warm(generation, params, options)
        {
            Ok(true) => {
                let same_server = session.transport.switch_status().same_server;
                session.active_room = Some(room_name);
                session.active_channel_id = Some(channel_id);
                session.active_identity = Some(identity.clone());
                #[cfg(not(feature = "livekit"))]
                {
                    session.active_url = Some(url.clone());
                    session.channel_switch_validator.reset();
                    session.channel_switch_inbox.clear();
                    if !same_server {
                        session.transmitting = false;
                        session.ptt_active = false;
                    }
                }
                #[cfg(feature = "livekit")]
                {
                    session.transmitting = session.transport.is_transmitting();
                    if !same_server {
                        session.ptt_active = false;
                    }
                }
                let mut audio_mix_err: Option<String> = None;
                if let Some(token_config) = audio_mix_cfg {
                    #[cfg(not(feature = "livekit"))]
                    let has_e2ee_key = session.e2ee.status().has_key;
                    #[cfg(feature = "livekit")]
                    let has_e2ee_key = session.transport.e2ee_status().has_key;
                    let mix_session_cfg = AudioMixSessionConfig {
                        token_config,
                        e2ee_active: e2ee_active_for_mix,
                        has_e2ee_key,
                        own_identity: if identity.is_empty() {
                            None
                        } else {
                            Some(identity)
                        },
                        server_audio_mix_supported: None,
                        speakers: audio_mix_speakers,
                    };
                    if let Err(err) = session.transport.configure_audio_mix(mix_session_cfg) {
                        audio_mix_err = Some(err.to_string());
                    }
                }
                if let Some(err_msg) = audio_mix_err {
                    session.last_error = Some(err_msg);
                    drop(session);
                    if let Ok(mut active_url) = h.active_url.lock() {
                        *active_url = Some(url);
                    }
                    return MUMBO_VOICE_ERR_TRANSPORT;
                }
                session.last_error = None;
                drop(session);
                if let Ok(mut active_url) = h.active_url.lock() {
                    *active_url = Some(url);
                }
                MUMBO_VOICE_OK
            }
            Ok(false) => MUMBO_VOICE_OK,
            Err(err) => {
                let msg = sanitize_switch_error(&err.to_string());
                session.last_error = Some(msg);
                if !matches!(session.transport.state(), VoiceConnectionState::Connected) {
                    session.transport.reset_audio_mix();
                    session.active_room = None;
                    session.active_channel_id = None;
                    session.active_identity = None;
                    session.transmitting = false;
                    session.ptt_active = false;
                    #[cfg(not(feature = "livekit"))]
                    {
                        session.active_url = None;
                    }
                    drop(session);
                    if let Ok(mut active_url) = h.active_url.lock() {
                        *active_url = None;
                    }
                }
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Cancels the active in-flight channel switch when `generation == 0` or matches
/// the active `switch_generation`. Stale generations return [`MUMBO_VOICE_OK`]
/// as a safe no-op.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_switch_cancel(
    handle: *mut MumboVoiceHandle,
    generation: u64,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let h = unsafe { &*handle };
        match h.switch_coordinator.lock() {
            Ok(mut coord) => {
                let _ = coord.cancel(generation);
                MUMBO_VOICE_OK
            }
            Err(_) => MUMBO_VOICE_ERR_INTERNAL,
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Returns a heap-allocated NUL-terminated strictly redacted JSON snapshot
/// matching [`crate::channel_switch::ChannelSwitchTransitionSnapshot`].
/// Caller must release with [`mumbo_voice_free_string`].
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_switch_status_json(
    handle: *mut MumboVoiceHandle,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let h = unsafe { &*handle };
        let snapshot = match h.switch_coordinator.lock() {
            Ok(coord) => coord.snapshot(),
            Err(_) => return ptr::null_mut(),
        };
        let json = match serde_json::to_string(&snapshot) {
            Ok(j) => j,
            Err(_) => return ptr::null_mut(),
        };
        CString::new(json)
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Enables or disables local SPSC ring-buffer audio loopback monitoring.
/// Works offline and online; pauses normal channel uplink while active.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_loopback_local(
    handle: *mut MumboVoiceHandle,
    enabled: bool,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        #[cfg(feature = "livekit")]
        {
            match session.transport.set_loopback_local(enabled) {
                Ok(()) => {
                    if enabled {
                        session.transmitting = false;
                        session.ptt_active = false;
                    }
                    session.last_error = None;
                    MUMBO_VOICE_OK
                }
                Err(err) => {
                    session.last_error = Some(err.to_string());
                    MUMBO_VOICE_ERR_TRANSPORT
                }
            }
        }
        #[cfg(not(feature = "livekit"))]
        {
            session.loopback.set_local(enabled);
            if enabled {
                session.transmitting = false;
                session.ptt_active = false;
            }
            session.last_error = None;
            MUMBO_VOICE_OK
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Starts dual-identity LiveKit SFU server audio loopback from a JSON payload
/// describing [`ServerLoopbackParams`]. Raw tokens and `room_name` are never
/// echoed in state JSON, stderr, or error messages.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `params_json` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_start_server_loopback(
    handle: *mut MumboVoiceHandle,
    params_json: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || params_json.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `params_json` is non-null and caller guarantees NUL-termination.
        let raw = match unsafe { CStr::from_ptr(params_json) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        // Never echo serde error details that might contain raw token text.
        let params: ServerLoopbackParams = match serde_json::from_str(raw) {
            Ok(p) => p,
            Err(_) => {
                session.last_error = Some("invalid loopback session parameters JSON".to_string());
                return MUMBO_VOICE_ERR_JSON;
            }
        };
        #[cfg(feature = "livekit")]
        let res = session.transport.start_server_loopback(params);
        #[cfg(not(feature = "livekit"))]
        let res = session.loopback.start_server(params);

        match res {
            Ok(()) => {
                session.transmitting = false;
                session.ptt_active = false;
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Stops any active local or server audio loopback monitoring session.
/// Idempotent and safe to call with NULL.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_stop_loopback(handle: *mut MumboVoiceHandle) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        #[cfg(feature = "livekit")]
        let res = session.transport.stop_loopback();
        #[cfg(not(feature = "livekit"))]
        let res: Result<(), crate::VoiceError> = {
            session.loopback.stop();
            Ok(())
        };
        match res {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Sets loopback monitoring playback gain in `[0.0, 1.0]`.
/// Out-of-range values are clamped; `NaN` falls back to `0.8`.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_loopback_gain(
    handle: *mut MumboVoiceHandle,
    gain: f32,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        #[cfg(feature = "livekit")]
        let _ = session.transport.set_loopback_gain(gain);
        #[cfg(not(feature = "livekit"))]
        let _ = session.loopback.set_gain(gain);
        session.last_error = None;
        MUMBO_VOICE_OK
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Starts a local 5-10 s BVC L2a voiceprint enrollment session.
///
/// Privacy guarantee: voiceprints stay strictly on-device (`0600` on Unix),
/// are never uploaded, and are never logged. No directory or file is created
/// until [`mumbo_voice_bvc_enrollment_finalize`] succeeds.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `model_id` and `store_dir` must be NULL or valid NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_bvc_enrollment_start(
    handle: *mut MumboVoiceHandle,
    model_id: *const c_char,
    store_dir: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        let model_opt = if model_id.is_null() {
            None
        } else {
            // SAFETY: `model_id` is non-null and caller guarantees NUL-termination.
            match unsafe { CStr::from_ptr(model_id) }.to_str() {
                Ok(s) => Some(s),
                Err(_) => return MUMBO_VOICE_ERR_UTF8,
            }
        };
        let store_dir_opt = if store_dir.is_null() {
            None
        } else {
            // SAFETY: `store_dir` is non-null and caller guarantees NUL-termination.
            match unsafe { CStr::from_ptr(store_dir) }.to_str() {
                Ok(s) => Some(s),
                Err(_) => return MUMBO_VOICE_ERR_UTF8,
            }
        };

        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        match session.bvc.enrollment_start(model_opt, store_dir_opt) {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(crate::bvc_voiceprint::VoiceprintError::InvalidModel(_))
            | Err(crate::bvc_voiceprint::VoiceprintError::InvalidFormat(_)) => {
                session.last_error = Some("invalid voiceprint enrollment argument".to_string());
                MUMBO_VOICE_ERR_INVALID_ARG
            }
            Err(_) => {
                session.last_error = Some("failed starting voiceprint enrollment".to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Appends mono 48 kHz PCM16 samples to the active BVC L2a enrollment session.
///
/// Raw PCM is strictly bounded in memory and volatile-zeroized on finalize,
/// cancel, delete, or handle destroy.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `pcm_ptr` must be NULL or point to at least `sample_count` readable `i16` values.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_bvc_enrollment_push_pcm16(
    handle: *mut MumboVoiceHandle,
    pcm_ptr: *const i16,
    sample_count: usize,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || pcm_ptr.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        if sample_count > crate::bvc_voiceprint::MAX_ENROLLMENT_PUSH_SAMPLES {
            return MUMBO_VOICE_ERR_INVALID_ARG;
        }
        let samples: &[i16] = if sample_count == 0 {
            &[]
        } else {
            // SAFETY: `pcm_ptr` is non-null and caller guarantees `sample_count` readable elements.
            unsafe { std::slice::from_raw_parts(pcm_ptr, sample_count) }
        };

        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        match session.bvc.enrollment_push_pcm16(samples) {
            Ok(_) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(_) => {
                session.last_error = Some("failed pushing voiceprint enrollment audio".to_string());
                MUMBO_VOICE_ERR_INVALID_ARG
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Finalizes the active BVC L2a enrollment session, extracts an L2-normalized
/// embedding locally, unconditionally zeroizes raw PCM, and persists atomically
/// with owner-only permissions (`0600` on Unix).
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_bvc_enrollment_finalize(
    handle: *mut MumboVoiceHandle,
    now_unix_ms: u64,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        match session.bvc.enrollment_finalize(now_unix_ms) {
            Ok(_) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(crate::bvc_voiceprint::VoiceprintError::InvalidDuration(_))
            | Err(crate::bvc_voiceprint::VoiceprintError::EnrollmentCancelled)
            | Err(crate::bvc_voiceprint::VoiceprintError::EnrollmentFinalized)
            | Err(crate::bvc_voiceprint::VoiceprintError::ZeroNorm) => {
                session.last_error = Some("voiceprint enrollment requirements not met".to_string());
                MUMBO_VOICE_ERR_INVALID_ARG
            }
            Err(_) => {
                session.last_error = Some("failed persisting local voiceprint".to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Cancels any active BVC L2a enrollment session and volatile-zeroizes all
/// buffered raw PCM immediately. Idempotent.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_bvc_enrollment_cancel(handle: *mut MumboVoiceHandle) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        session.bvc.enrollment_cancel();
        session.last_error = None;
        MUMBO_VOICE_OK
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Returns a heap-allocated NUL-terminated strictly redacted JSON object:
/// `{ enrolled, model_id, duration_ms, updated_at_ms }`.
/// Never contains embedding floats, raw file bytes, or private absolute paths.
/// Caller must free the returned pointer with [`mumbo_voice_free_string`].
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_bvc_voiceprint_status_json(
    handle: *mut MumboVoiceHandle,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };
        let status = session.bvc.voiceprint_status();
        let json = match serde_json::to_string(&status) {
            Ok(j) => j,
            Err(_) => return ptr::null_mut(),
        };
        CString::new(json)
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Cancels active enrollment, volatile-zeroizes in-memory embedding data, and
/// zero-overwrites + deletes the local persisted voiceprint file.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_bvc_voiceprint_delete(handle: *mut MumboVoiceHandle) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        match session.bvc.voiceprint_delete() {
            Ok(()) => {
                session.last_error = None;
                MUMBO_VOICE_OK
            }
            Err(_) => {
                session.last_error = Some("failed deleting local voiceprint".to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Updates sanitized BVC L2a cosine gate configuration from a UTF-8 JSON object
/// describing `VoiceprintGateConfig`.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `config_json` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_bvc_set_l2a_config(
    handle: *mut MumboVoiceHandle,
    config_json: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || config_json.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `config_json` is non-null and caller guarantees NUL-termination.
        let raw = match unsafe { CStr::from_ptr(config_json) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };
        if raw.len() > crate::bvc_voiceprint::MAX_L2A_CONFIG_JSON_BYTES {
            return MUMBO_VOICE_ERR_INVALID_ARG;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        let cfg: crate::bvc_voiceprint::VoiceprintGateConfig = match serde_json::from_str(raw) {
            Ok(c) => c,
            Err(_) => {
                session.last_error = Some("invalid BVC L2a config JSON".to_string());
                return MUMBO_VOICE_ERR_JSON;
            }
        };
        session.bvc.set_l2a_config(cfg);
        session.last_error = None;
        MUMBO_VOICE_OK
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Sets the requested voice enhancement tier (`off`, `fallback`, `standard`,
/// `studio_ai`, `voice_lock_bvc`, `voice_isolation_pro_tse`) and optional
/// `hi_res_bypass` flag.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `tier_name` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_bvc_set_tier(
    handle: *mut MumboVoiceHandle,
    tier_name: *const c_char,
    hi_res_bypass: bool,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || tier_name.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `tier_name` is non-null and caller guarantees NUL-termination.
        let raw = match unsafe { CStr::from_ptr(tier_name) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };
        let Some(tier) = crate::capture_pipeline::VoiceEnhancementTier::parse(raw) else {
            return MUMBO_VOICE_ERR_INVALID_ARG;
        };
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        session.bvc.set_tier(tier, hi_res_bypass);
        session.last_error = None;
        MUMBO_VOICE_OK
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Returns a heap-allocated NUL-terminated strictly redacted JSON object:
/// `{ requested_tier, active_tier, degraded, degrade_count, rtf_ema,
///    bypass_reason, fallback_reason, enrolled }`.
/// Never contains embedding floats, raw file bytes, or private absolute paths.
/// Caller must free the returned pointer with [`mumbo_voice_free_string`].
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_bvc_runtime_status_json(
    handle: *mut MumboVoiceHandle,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };
        let status = session.bvc.runtime_status();
        let json = match serde_json::to_string(&status) {
            Ok(j) => j,
            Err(_) => return ptr::null_mut(),
        };
        CString::new(json)
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

fn extract_optional_now_ms(raw: &str) -> Result<(Option<u64>, serde_json::Value), ()> {
    let mut val: serde_json::Value = serde_json::from_str(raw).map_err(|_| ())?;
    let obj = val.as_object_mut().ok_or(())?;
    let now_ms = match obj.remove("now_ms") {
        Some(serde_json::Value::Number(n)) => Some(n.as_u64().ok_or(())?),
        Some(serde_json::Value::Null) | None => None,
        Some(_) => return Err(()),
    };
    Ok((now_ms, val))
}

fn session_e2ee_flags(session: &VoiceSession) -> (bool, bool) {
    let is_active = matches!(
        session.transport.state(),
        VoiceConnectionState::Connecting
            | VoiceConnectionState::Connected
            | VoiceConnectionState::Reconnecting { .. }
    );
    let opts = session.transport.media_options();
    #[cfg(not(feature = "livekit"))]
    let (ctrl_enabled, has_key) = {
        let st = session.e2ee.status();
        (st.state != crate::E2eeRuntimeState::Disabled, st.has_key)
    };
    #[cfg(feature = "livekit")]
    let (ctrl_enabled, has_key) = {
        let st = session.transport.e2ee_status();
        (st.state != crate::E2eeRuntimeState::Disabled, st.has_key)
    };
    let e2ee_active = ctrl_enabled
        || (is_active
            && (opts.e2ee_enabled
                || opts.e2ee_mode != "none"
                || opts.e2ee_config.as_ref().is_some_and(|c| c.enabled)));
    (e2ee_active, has_key)
}

/// Configures server-side mixed downlink audio for the voice session from a
/// UTF-8 JSON payload containing `TokenAudioMixConfig` fields plus
/// `e2ee_active` and an optional initial `speakers` preference map
/// (`{ volume, muted, split }`) for persisted per-user hydration on join.
///
/// Never accepts or logs join tokens or secrets.
/// Returns [`MUMBO_VOICE_OK`] (0) on success, [`MUMBO_VOICE_ERR_NULL`] (-1)
/// if `handle` or `config_json` is NULL, [`MUMBO_VOICE_ERR_UTF8`] (-2) on
/// invalid UTF-8, [`MUMBO_VOICE_ERR_JSON`] (-3) on malformed JSON,
/// [`MUMBO_VOICE_ERR_INVALID_ARG`] (-6) on preference validation failure, or
/// [`MUMBO_VOICE_ERR_TRANSPORT`] / [`MUMBO_VOICE_ERR_INTERNAL`] on failure.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `config_json` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_audio_mix_configure_json(
    handle: *mut MumboVoiceHandle,
    config_json: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || config_json.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `config_json` is non-null and caller guarantees NUL-termination.
        let raw = match unsafe { CStr::from_ptr(config_json) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };
        let (now_ms, val) = match extract_optional_now_ms(raw) {
            Ok(pair) => pair,
            Err(()) => return MUMBO_VOICE_ERR_JSON,
        };
        let mut config: AudioMixSessionConfig = match serde_json::from_value(val) {
            Ok(cfg) => cfg,
            Err(_) => return MUMBO_VOICE_ERR_JSON,
        };
        if config.validate().is_err() {
            return MUMBO_VOICE_ERR_INVALID_ARG;
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        if config
            .own_identity
            .as_deref()
            .is_none_or(|id| id.is_empty())
        {
            if let Some(id) = session.active_identity.as_ref().filter(|id| !id.is_empty()) {
                config.own_identity = Some(id.clone());
            }
        }
        let (sess_e2ee, sess_has_key) = session_e2ee_flags(&session);
        config.e2ee_active |= sess_e2ee;
        config.has_e2ee_key |= sess_has_key;

        let res = match now_ms {
            Some(ts) => session
                .transport
                .push_audio_mix_event_at(AudioMixEvent::Configure { config }, ts),
            None => session.transport.configure_audio_mix(config),
        };
        match res {
            Ok(()) => MUMBO_VOICE_OK,
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Feeds an audio-mix coordinator event as UTF-8 JSON (`set_mode`,
/// `hydrate_speaker_preferences`, `remote_participant_joined`,
/// `remote_participant_left`, `request_split`, `request_refold`,
/// `set_speaker_volume`, `set_speaker_muted`, `preferences_acked`,
/// `mixer_presence`, `mix_track_published`, `mix_track_subscribed`,
/// `mix_track_unsubscribed`, `mix_track_unpublished`,
/// `direct_track_subscribed`, `direct_track_unsubscribed`, `tick`, or
/// `configure`).
///
/// An optional integer `now_ms` field overrides the monotonic clock for
/// deterministic callers; when omitted the session's monotonic clock is used.
/// Returns [`MUMBO_VOICE_OK`] (0) on success, [`MUMBO_VOICE_ERR_NULL`] (-1)
/// if `handle` or `event_json` is NULL, [`MUMBO_VOICE_ERR_UTF8`] (-2) on
/// invalid UTF-8, [`MUMBO_VOICE_ERR_JSON`] (-3) on malformed JSON,
/// [`MUMBO_VOICE_ERR_INVALID_ARG`] (-6) on invalid preference maps, or
/// [`MUMBO_VOICE_ERR_TRANSPORT`] / [`MUMBO_VOICE_ERR_INTERNAL`] on failure.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
/// `event_json` must be NULL or a valid NUL-terminated UTF-8 C string.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_audio_mix_event_json(
    handle: *mut MumboVoiceHandle,
    event_json: *const c_char,
) -> i32 {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() || event_json.is_null() {
            return MUMBO_VOICE_ERR_NULL;
        }
        // SAFETY: `event_json` is non-null and caller guarantees NUL-termination.
        let raw = match unsafe { CStr::from_ptr(event_json) }.to_str() {
            Ok(s) => s,
            Err(_) => return MUMBO_VOICE_ERR_UTF8,
        };
        let (now_ms, val) = match extract_optional_now_ms(raw) {
            Ok(pair) => pair,
            Err(()) => return MUMBO_VOICE_ERR_JSON,
        };
        let mut event: AudioMixEvent = match serde_json::from_value(val) {
            Ok(ev) => ev,
            Err(_) => return MUMBO_VOICE_ERR_JSON,
        };
        match &event {
            AudioMixEvent::Configure { config } if config.validate().is_err() => {
                return MUMBO_VOICE_ERR_INVALID_ARG;
            }
            AudioMixEvent::HydrateSpeakerPreferences { speakers }
                if validate_speaker_preferences(speakers).is_err() =>
            {
                return MUMBO_VOICE_ERR_INVALID_ARG;
            }
            _ => {}
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return MUMBO_VOICE_ERR_INTERNAL,
        };
        if let AudioMixEvent::Configure { ref mut config } = event {
            if config
                .own_identity
                .as_deref()
                .is_none_or(|id| id.is_empty())
            {
                if let Some(id) = session.active_identity.as_ref().filter(|id| !id.is_empty()) {
                    config.own_identity = Some(id.clone());
                }
            }
            let (sess_e2ee, sess_has_key) = session_e2ee_flags(&session);
            config.e2ee_active |= sess_e2ee;
            config.has_e2ee_key |= sess_has_key;
        }
        let res = match now_ms {
            Some(ts) => session.transport.push_audio_mix_event_at(event, ts),
            None => session.transport.push_audio_mix_event(event),
        };
        match res {
            Ok(()) => MUMBO_VOICE_OK,
            Err(err) => {
                session.last_error = Some(err.to_string());
                MUMBO_VOICE_ERR_TRANSPORT
            }
        }
    }));
    result.unwrap_or(MUMBO_VOICE_ERR_INTERNAL)
}

/// Drains all pending audio-mix actions queued by the coordinator and returns
/// them as a heap-allocated NUL-terminated JSON array (`"[]"` when empty).
/// Never contains tokens or join secrets.
/// Caller must release the returned pointer with [`mumbo_voice_free_string`].
/// Returns NULL if `handle` is NULL or serialization fails.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_audio_mix_poll_actions_json(
    handle: *mut MumboVoiceHandle,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let mut session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };
        let actions = session.transport.drain_audio_mix_actions();
        let Ok(json) = serde_json::to_string(&actions) else {
            return ptr::null_mut();
        };
        CString::new(json)
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

/// Returns a heap-allocated NUL-terminated strictly redacted JSON snapshot
/// matching `AudioMixStatus`:
/// `{ requested_mode, effective_mode, reason, split_identities,
///    pending_revision, applied_revision }`.
/// Never contains tokens, join secrets, or private URLs.
/// Caller must release the returned pointer with [`mumbo_voice_free_string`].
/// Returns NULL if `handle` is NULL or serialization fails.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_audio_mix_status_json(
    handle: *mut MumboVoiceHandle,
) -> *mut c_char {
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        if handle.is_null() {
            return ptr::null_mut();
        }
        // SAFETY: `handle` is non-null and valid for the duration of this call.
        let session = match unsafe { &*handle }.session.lock() {
            Ok(guard) => guard,
            Err(_) => return ptr::null_mut(),
        };
        let status = session.transport.audio_mix_status();
        let Ok(json) = serde_json::to_string(&status) else {
            return ptr::null_mut();
        };
        CString::new(json)
            .map(CString::into_raw)
            .unwrap_or(ptr::null_mut())
    }));
    result.unwrap_or(ptr::null_mut())
}

#[cfg(test)]
mod tests {
    use super::*;

    unsafe fn read_and_free(ptr: *mut c_char) -> serde_json::Value {
        assert!(!ptr.is_null(), "expected non-null state json");
        let text = unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .expect("valid utf-8")
            .to_owned();
        unsafe { mumbo_voice_free_string(ptr) };
        serde_json::from_str(&text).expect("valid json")
    }

    #[test]
    fn ffi_null_pointer_safety() {
        unsafe {
            assert_eq!(
                mumbo_voice_connect(ptr::null_mut(), ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_disconnect(ptr::null_mut()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_set_muted(ptr::null_mut(), true),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_set_deafened(ptr::null_mut(), true),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_set_transmitting(ptr::null_mut(), true),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_set_vad_config(ptr::null_mut(), 0.1, 0.3, 250.0, 2),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_set_ptt_active(ptr::null_mut(), true),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_set_loopback_local(ptr::null_mut(), true),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_start_server_loopback(ptr::null_mut(), ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_stop_loopback(ptr::null_mut()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_set_loopback_gain(ptr::null_mut(), 0.5),
                MUMBO_VOICE_ERR_NULL
            );
            assert!(mumbo_voice_state_json(ptr::null_mut()).is_null());
            assert!(mumbo_voice_qos_json(ptr::null_mut()).is_null());
            assert!(mumbo_voice_list_audio_devices_json(ptr::null_mut()).is_null());
            assert_eq!(
                mumbo_voice_set_input_device(ptr::null_mut(), ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_set_output_device(ptr::null_mut(), ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            assert!(mumbo_voice_poll_channel_switch_json(ptr::null_mut()).is_null());
            assert_eq!(
                mumbo_voice_set_e2ee_key(ptr::null_mut(), ptr::null(), 0, ptr::null(), 0, 0),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_rotate_e2ee_key(ptr::null_mut(), ptr::null(), 0, ptr::null(), 0, 0),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_ratchet_e2ee_key(ptr::null_mut(), ptr::null(), 0),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_clear_e2ee_keys(ptr::null_mut()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_handle_channel_switch_rpc(
                    ptr::null_mut(),
                    ptr::null(),
                    ptr::null(),
                    ptr::null(),
                    0,
                    ptr::null_mut()
                ),
                MUMBO_VOICE_ERR_NULL
            );
            mumbo_voice_free_string(ptr::null_mut());
            mumbo_voice_destroy(ptr::null_mut());
        }
    }

    #[test]
    fn ffi_version_returns_static_crate_version() {
        let ptr = mumbo_voice_version();
        assert!(!ptr.is_null());
        let version = unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .expect("valid utf-8");
        assert_eq!(version, env!("CARGO_PKG_VERSION"));
    }

    #[test]
    fn ffi_rejects_invalid_json_and_null_token() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());
        unsafe {
            assert_eq!(
                mumbo_voice_connect(handle, ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );

            let bad = CString::new("{not valid json").unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, bad.as_ptr()),
                MUMBO_VOICE_ERR_JSON
            );

            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["state"], "Disconnected");
            assert!(state["last_error"].as_str().is_some());

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_audio_device_enumeration_switching_and_validation() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());

        unsafe {
            let devices = read_and_free(mumbo_voice_list_audio_devices_json(handle));
            let input_id = devices["inputs"][0]["id"]
                .as_str()
                .expect("default mock input")
                .to_owned();
            let output_id = devices["outputs"][0]["id"]
                .as_str()
                .expect("default mock output")
                .to_owned();
            assert!(devices["selected_input_id"].is_null());
            assert!(devices["selected_output_id"].is_null());

            // Invalid UTF-8 fails closed without poisoning session state.
            let bad_utf8: [u8; 3] = [0xFF, 0xFE, 0x00];
            assert_eq!(
                mumbo_voice_set_input_device(handle, bad_utf8.as_ptr().cast::<c_char>()),
                MUMBO_VOICE_ERR_UTF8
            );
            assert_eq!(
                mumbo_voice_set_output_device(handle, bad_utf8.as_ptr().cast::<c_char>()),
                MUMBO_VOICE_ERR_UTF8
            );

            // Missing device returns MUMBO_VOICE_ERR_TRANSPORT and sets last_error.
            let missing = CString::new("nonexistent-device").unwrap();
            assert_eq!(
                mumbo_voice_set_input_device(handle, missing.as_ptr()),
                MUMBO_VOICE_ERR_TRANSPORT
            );
            assert_eq!(
                mumbo_voice_set_output_device(handle, missing.as_ptr()),
                MUMBO_VOICE_ERR_TRANSPORT
            );
            let err_state = read_and_free(mumbo_voice_state_json(handle));
            assert!(err_state["last_error"].as_str().is_some());

            // Select valid mock input/output devices.
            let in_cstr = CString::new(input_id.as_str()).unwrap();
            let out_cstr = CString::new(output_id.as_str()).unwrap();
            assert_eq!(
                mumbo_voice_set_input_device(handle, in_cstr.as_ptr()),
                MUMBO_VOICE_OK
            );
            assert_eq!(
                mumbo_voice_set_output_device(handle, out_cstr.as_ptr()),
                MUMBO_VOICE_OK
            );
            let updated = read_and_free(mumbo_voice_list_audio_devices_json(handle));
            assert_eq!(updated["selected_input_id"], input_id);
            assert_eq!(updated["selected_output_id"], output_id);

            // NULL and empty string reset to OS default.
            assert_eq!(
                mumbo_voice_set_input_device(handle, ptr::null()),
                MUMBO_VOICE_OK
            );
            let empty = CString::new("").unwrap();
            assert_eq!(
                mumbo_voice_set_output_device(handle, empty.as_ptr()),
                MUMBO_VOICE_OK
            );
            let reset = read_and_free(mumbo_voice_list_audio_devices_json(handle));
            assert!(reset["selected_input_id"].is_null());
            assert!(reset["selected_output_id"].is_null());

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_prejoin_mute_and_deafen_carry_over_on_connect() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());

        unsafe {
            assert_eq!(mumbo_voice_set_deafened(handle, true), MUMBO_VOICE_OK);
            let prejoin = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(prejoin["state"], "Disconnected");
            assert_eq!(prejoin["deafened"], true);
            assert_eq!(prejoin["muted"], true);
            assert_eq!(prejoin["transmitting"], false);

            let payload = CString::new(
                serde_json::json!({
                    "url": "wss://livekit.example.com",
                    "token": "test-jwt",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "display_name": "Alice"
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, payload.as_ptr()),
                MUMBO_VOICE_OK
            );

            let connected = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(connected["state"], "Connected");
            assert_eq!(connected["deafened"], true);
            assert_eq!(connected["muted"], true);
            assert_eq!(connected["transmitting"], false);
            assert_eq!(connected["participants"][0]["is_deafened"], true);
            assert_eq!(connected["participants"][0]["is_muted"], true);

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_full_roundtrip_connect_media_transmit_and_disconnect() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());

        unsafe {
            assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_ERR_TRANSPORT);
            assert_eq!(mumbo_voice_set_muted(handle, true), MUMBO_VOICE_OK);
            assert_eq!(mumbo_voice_set_muted(handle, false), MUMBO_VOICE_OK);
            assert_eq!(
                mumbo_voice_set_transmitting(handle, true),
                MUMBO_VOICE_ERR_TRANSPORT
            );

            let payload = CString::new(
                serde_json::json!({
                    "url": "wss://livekit.example.com",
                    "token": "test-jwt",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "display_name": "Alice"
                })
                .to_string(),
            )
            .unwrap();

            assert_eq!(
                mumbo_voice_connect(handle, payload.as_ptr()),
                MUMBO_VOICE_OK
            );

            assert_eq!(mumbo_voice_set_transmitting(handle, true), MUMBO_VOICE_OK);
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["state"], "Connected");
            assert_eq!(state["transmitting"], true);
            assert_eq!(state["muted"], false);
            assert_eq!(state["deafened"], false);
            assert_eq!(state["local_audio_level"], 0.0);
            assert!(state["participants"][0]["audio_level"].is_number());
            assert_eq!(state["room_name"], "mumbo-general");
            assert_eq!(state["identity"], "alice");
            assert_eq!(state["version"], env!("CARGO_PKG_VERSION"));
            assert_eq!(state["backend"], "mock");

            // Muting clears transmitting.
            assert_eq!(mumbo_voice_set_muted(handle, true), MUMBO_VOICE_OK);
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["muted"], true);
            assert_eq!(state["transmitting"], false);
            assert_eq!(state["local_audio_level"], 0.0);

            // Deafening implies muted.
            assert_eq!(mumbo_voice_set_muted(handle, false), MUMBO_VOICE_OK);
            assert_eq!(mumbo_voice_set_deafened(handle, true), MUMBO_VOICE_OK);
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["deafened"], true);
            assert_eq!(state["muted"], true);

            // PTT cannot transmit while deafened.
            assert_eq!(mumbo_voice_set_ptt_active(handle, true), MUMBO_VOICE_OK);
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["ptt_active"], false);
            assert_eq!(state["transmitting"], false);

            // Undeafen + unmute enables PTT toggle.
            assert_eq!(mumbo_voice_set_deafened(handle, false), MUMBO_VOICE_OK);
            assert_eq!(mumbo_voice_set_muted(handle, false), MUMBO_VOICE_OK);
            assert_eq!(mumbo_voice_set_ptt_active(handle, true), MUMBO_VOICE_OK);
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["ptt_active"], true);
            assert_eq!(state["transmitting"], true);

            assert_eq!(mumbo_voice_set_ptt_active(handle, false), MUMBO_VOICE_OK);
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["ptt_active"], false);
            assert_eq!(state["transmitting"], false);

            // VAD config clamps non-finite/inverted values safely.
            assert_eq!(
                mumbo_voice_set_vad_config(handle, 0.8, 0.2, -50.0, 0),
                MUMBO_VOICE_OK
            );
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert!((state["vad_config"]["lower_threshold"].as_f64().unwrap() - 0.8).abs() < 1e-5);
            assert!((state["vad_config"]["upper_threshold"].as_f64().unwrap() - 0.8).abs() < 1e-5);
            assert_eq!(state["vad_config"]["hold_duration_ms"], 0.0);
            assert_eq!(state["vad_config"]["min_attack_frames"], 1);

            assert_eq!(
                mumbo_voice_set_vad_config(handle, f32::NAN, f32::INFINITY, f64::NAN, 3),
                MUMBO_VOICE_OK
            );
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["vad_config"]["lower_threshold"], 0.0);
            assert_eq!(state["vad_config"]["upper_threshold"], 1.0);
            assert_eq!(state["vad_config"]["hold_duration_ms"], 0.0);
            assert_eq!(state["vad_config"]["min_attack_frames"], 3);

            // Disconnect resets active room and transmitting.
            assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_OK);
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["state"], "Disconnected");
            assert_eq!(state["transmitting"], false);
            assert_eq!(state["ptt_active"], false);
            assert_eq!(state["local_audio_level"], 0.0);
            assert!(state["room_name"].is_null());

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_set_transmitting_rapid_vad_toggle_and_disconnected_guards() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());

        unsafe {
            // Disconnected set_transmitting fails cleanly without panicking.
            assert_eq!(
                mumbo_voice_set_transmitting(handle, true),
                MUMBO_VOICE_ERR_TRANSPORT
            );
            assert_eq!(
                mumbo_voice_set_transmitting(handle, false),
                MUMBO_VOICE_ERR_TRANSPORT
            );
            assert_eq!(
                mumbo_voice_set_transmitting(ptr::null_mut(), true),
                MUMBO_VOICE_ERR_NULL
            );

            let payload = CString::new(
                serde_json::json!({
                    "url": "wss://livekit.example.com",
                    "token": "test-jwt",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "display_name": "Alice"
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, payload.as_ptr()),
                MUMBO_VOICE_OK
            );

            // Rapidly toggle transmitting and VAD thresholds while connected.
            for i in 0..20u32 {
                let tx = i % 2 == 0;
                assert_eq!(mumbo_voice_set_transmitting(handle, tx), MUMBO_VOICE_OK);
                assert_eq!(
                    mumbo_voice_set_vad_config(
                        handle,
                        if i % 3 == 0 { 0.08 } else { 0.12 },
                        if i % 3 == 0 { 0.25 } else { 0.35 },
                        350.0,
                        2,
                    ),
                    MUMBO_VOICE_OK
                );
                let state = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(state["transmitting"], tx);
                assert_eq!(state["local_audio_level"], 0.0);
            }

            // While muted, set_transmitting(true) succeeds but keeps transmitting=false.
            assert_eq!(mumbo_voice_set_muted(handle, true), MUMBO_VOICE_OK);
            assert_eq!(mumbo_voice_set_transmitting(handle, true), MUMBO_VOICE_OK);
            let muted_state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(muted_state["muted"], true);
            assert_eq!(muted_state["transmitting"], false);

            // While deafened, set_transmitting(true) stays false and enforces muted=true.
            assert_eq!(mumbo_voice_set_deafened(handle, true), MUMBO_VOICE_OK);
            assert_eq!(mumbo_voice_set_transmitting(handle, true), MUMBO_VOICE_OK);
            let deafened_state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(deafened_state["deafened"], true);
            assert_eq!(deafened_state["muted"], true);
            assert_eq!(deafened_state["transmitting"], false);

            assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_OK);
            assert_eq!(
                mumbo_voice_set_transmitting(handle, true),
                MUMBO_VOICE_ERR_TRANSPORT
            );

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_mute_deafen_transmit_cycles_keep_session_unpoisoned() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());

        unsafe {
            let payload = CString::new(
                serde_json::json!({
                    "url": "wss://livekit.example.com",
                    "token": "test-jwt",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "display_name": "Alice"
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, payload.as_ptr()),
                MUMBO_VOICE_OK
            );

            for _ in 0..15 {
                assert_eq!(mumbo_voice_set_transmitting(handle, true), MUMBO_VOICE_OK);
                assert_eq!(mumbo_voice_set_muted(handle, true), MUMBO_VOICE_OK);
                let muted = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(muted["muted"], true);
                assert_eq!(muted["transmitting"], false);

                assert_eq!(mumbo_voice_set_muted(handle, false), MUMBO_VOICE_OK);
                let unmuted = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(unmuted["muted"], false);
                assert_eq!(unmuted["transmitting"], false);

                assert_eq!(mumbo_voice_set_transmitting(handle, true), MUMBO_VOICE_OK);
                assert_eq!(mumbo_voice_set_deafened(handle, true), MUMBO_VOICE_OK);
                let deafened = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(deafened["deafened"], true);
                assert_eq!(deafened["muted"], true);
                assert_eq!(deafened["transmitting"], false);

                assert_eq!(mumbo_voice_set_deafened(handle, false), MUMBO_VOICE_OK);
                assert_eq!(mumbo_voice_set_muted(handle, false), MUMBO_VOICE_OK);
                let undeafened = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(undeafened["deafened"], false);
                assert_eq!(undeafened["muted"], false);
                assert_eq!(undeafened["transmitting"], false);
            }

            assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_OK);
            let final_state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(final_state["state"], "Disconnected");

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_e2ee_lifecycle_qos_and_channel_switch_rpc_redaction() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());

        unsafe {
            // Invalid e2ee_mode fails closed on connect.
            let bad_e2ee = CString::new(
                serde_json::json!({
                    "url": "wss://livekit.example.com",
                    "token": "secret-jwt-should-not-leak",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "display_name": "Alice",
                    "options": {
                        "muted": false,
                        "deafened": false,
                        "echo_cancellation": true,
                        "noise_suppression": true,
                        "auto_gain_control": true,
                        "e2ee_enabled": true,
                        "e2ee_mode": "invalid_mode",
                        "allow_screen_share": false,
                        "allow_video": false
                    }
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, bad_e2ee.as_ptr()),
                MUMBO_VOICE_ERR_TRANSPORT
            );
            let err_state = read_and_free(mumbo_voice_state_json(handle));
            let err_text = serde_json::to_string(&err_state).unwrap();
            assert!(!err_text.contains("secret-jwt-should-not-leak"));

            // Connect with sframe_ratchet (HKDF) and music_hifi profile.
            let connect_json = CString::new(
                serde_json::json!({
                    "url": "wss://livekit.example.com",
                    "token": "join-jwt-never-expose",
                    "channel_id": "music",
                    "room_name": "mumbo-music",
                    "identity": "alice",
                    "display_name": "Alice",
                    "options": {
                        "muted": false,
                        "deafened": false,
                        "echo_cancellation": false,
                        "noise_suppression": false,
                        "auto_gain_control": false,
                        "e2ee_enabled": true,
                        "e2ee_mode": "sframe_ratchet",
                        "audio_profile": "music_hifi",
                        "allow_screen_share": false,
                        "allow_video": false
                    }
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, connect_json.as_ptr()),
                MUMBO_VOICE_OK
            );

            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["audio_profile"], "music_hifi");
            assert_eq!(state["e2ee"]["state"], "key_mismatch");
            assert_eq!(state["e2ee"]["key_derivation"], "hkdf");
            assert_eq!(state["e2ee"]["ratchet_salt"], "LKFrameEncryptionKey");
            assert_eq!(state["e2ee"]["ratchet_window_size"], 16);
            assert!(!serde_json::to_string(&state)
                .unwrap()
                .contains("join-jwt-never-expose"));

            // Reject invalid input_mode code.
            let raw_key = [0xAB_u8; 32];
            assert_eq!(
                mumbo_voice_set_e2ee_key(
                    handle,
                    ptr::null(),
                    0,
                    raw_key.as_ptr(),
                    raw_key.len(),
                    9
                ),
                MUMBO_VOICE_ERR_INVALID_ARG
            );
            // Reject PBKDF2 passphrase mode when session expects HKDF.
            assert_eq!(
                mumbo_voice_set_e2ee_key(
                    handle,
                    ptr::null(),
                    0,
                    raw_key.as_ptr(),
                    raw_key.len(),
                    0
                ),
                MUMBO_VOICE_ERR_TRANSPORT
            );
            // Install valid raw HKDF key.
            assert_eq!(
                mumbo_voice_set_e2ee_key(
                    handle,
                    ptr::null(),
                    1,
                    raw_key.as_ptr(),
                    raw_key.len(),
                    1
                ),
                MUMBO_VOICE_OK
            );
            // Rotate auto-advances index 1 -> 2, epoch 0 -> 1.
            let rotated_key = [0xCD_u8; 32];
            assert_eq!(
                mumbo_voice_rotate_e2ee_key(
                    handle,
                    ptr::null(),
                    -1,
                    rotated_key.as_ptr(),
                    rotated_key.len(),
                    1
                ),
                MUMBO_VOICE_OK
            );
            assert_eq!(
                mumbo_voice_ratchet_e2ee_key(handle, ptr::null(), -1),
                MUMBO_VOICE_OK
            );
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["e2ee"]["state"], "active");
            assert_eq!(state["e2ee"]["key_index"], 2);
            assert_eq!(state["e2ee"]["epoch"], 1);
            assert_eq!(state["e2ee"]["ratchet_count"], 1);
            assert_eq!(state["e2ee"]["has_key"], true);

            // QoS endpoint returns sanitized stats.
            let qos = read_and_free(mumbo_voice_qos_json(handle));
            assert!(qos.get("rtt_ms").is_some());
            assert!(qos.get("jitter_ms").is_some());
            assert!(qos.get("packet_loss_pct").is_some());
            assert!(qos.get("bitrate_kbps").is_some());
            assert!(qos.get("frames_lost").is_some());

            // Inbound mumbo.channel.switch RPC validation + replay rejection + polling.
            let rpc_uuid = CString::new("550e8400-e29b-41d4-a716-446655440000").unwrap();
            let switch_payload = CString::new(
                serde_json::json!({
                    "request_id": "sw-1",
                    "source_room": "mumbo-music",
                    "target_channel_id": "lobby",
                    "target_room_name": "mumbo-lobby",
                    "url": "wss://livekit.example.com",
                    "token": "switch-jwt-secret-value",
                    "issued_at": "2026-12-24T19:00:00Z",
                    "expires_at": "2026-12-24T19:00:45Z"
                })
                .to_string(),
            )
            .unwrap();
            let now_ms = 1_798_138_810_000_i64; // 2026-12-24T19:00:10Z

            // Untrusted caller rejected with redacted ack.
            let bad_caller = CString::new("eve").unwrap();
            let mut ack_ptr: *mut c_char = ptr::null_mut();
            assert_eq!(
                mumbo_voice_handle_channel_switch_rpc(
                    handle,
                    bad_caller.as_ptr(),
                    rpc_uuid.as_ptr(),
                    switch_payload.as_ptr(),
                    now_ms,
                    &mut ack_ptr
                ),
                MUMBO_VOICE_ERR_RPC_REJECTED
            );
            let rej_ack = read_and_free(ack_ptr);
            assert_eq!(rej_ack["accepted"], false);
            assert_eq!(rej_ack["error_code"], "untrusted_caller");
            assert!(!serde_json::to_string(&rej_ack)
                .unwrap()
                .contains("switch-jwt-secret-value"));

            // Valid server-originated RPC accepted and queued.
            let mut ack_ptr: *mut c_char = ptr::null_mut();
            assert_eq!(
                mumbo_voice_handle_channel_switch_rpc(
                    handle,
                    rpc_uuid.as_ptr(),
                    rpc_uuid.as_ptr(),
                    switch_payload.as_ptr(),
                    now_ms,
                    &mut ack_ptr
                ),
                MUMBO_VOICE_OK
            );
            let ok_ack = read_and_free(ack_ptr);
            assert_eq!(ok_ack["accepted"], true);
            assert_eq!(ok_ack["request_id"], "sw-1");
            assert!(!serde_json::to_string(&ok_ack)
                .unwrap()
                .contains("switch-jwt-secret-value"));

            // State snapshot must NEVER contain switch JWT.
            let state_after_rpc = read_and_free(mumbo_voice_state_json(handle));
            assert!(!serde_json::to_string(&state_after_rpc)
                .unwrap()
                .contains("switch-jwt-secret-value"));

            // Replay rejected.
            let mut ack_ptr: *mut c_char = ptr::null_mut();
            assert_eq!(
                mumbo_voice_handle_channel_switch_rpc(
                    handle,
                    rpc_uuid.as_ptr(),
                    rpc_uuid.as_ptr(),
                    switch_payload.as_ptr(),
                    now_ms,
                    &mut ack_ptr
                ),
                MUMBO_VOICE_ERR_RPC_REJECTED
            );
            let dup_ack = read_and_free(ack_ptr);
            assert_eq!(dup_ack["error_code"], "duplicate_request");

            // Poll consumes command once.
            let cmd = read_and_free(mumbo_voice_poll_channel_switch_json(handle));
            assert_eq!(cmd["request_id"], "sw-1");
            assert_eq!(cmd["target_room_name"], "mumbo-lobby");
            assert!(mumbo_voice_poll_channel_switch_json(handle).is_null());

            // Clear E2EE keys zeroizes state.
            assert_eq!(mumbo_voice_clear_e2ee_keys(handle), MUMBO_VOICE_OK);
            let cleared = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(cleared["e2ee"]["has_key"], false);
            assert_eq!(cleared["e2ee"]["state"], "key_mismatch");

            // Disconnect also zeroizes and clears QoS.
            assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_OK);
            assert!(mumbo_voice_qos_json(handle).is_null());

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(feature = "livekit")]
    #[test]
    fn ffi_livekit_cold_start_stays_disconnected_and_validates_endpoint() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());

        unsafe {
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["backend"], "livekit");
            assert_eq!(state["state"], "Disconnected");
            assert_eq!(state["transmitting"], false);
            assert_eq!(state["local_audio_level"], 0.0);

            assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_ERR_TRANSPORT);
            assert_eq!(mumbo_voice_set_muted(handle, true), MUMBO_VOICE_OK);
            let prejoin_muted = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(prejoin_muted["state"], "Disconnected");
            assert_eq!(prejoin_muted["muted"], true);
            assert_eq!(prejoin_muted["deafened"], false);
            assert_eq!(prejoin_muted["transmitting"], false);

            assert_eq!(mumbo_voice_set_deafened(handle, true), MUMBO_VOICE_OK);
            let prejoin_deaf = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(prejoin_deaf["state"], "Disconnected");
            assert_eq!(prejoin_deaf["muted"], true);
            assert_eq!(prejoin_deaf["deafened"], true);
            assert_eq!(prejoin_deaf["transmitting"], false);

            assert_eq!(
                mumbo_voice_set_transmitting(handle, true),
                MUMBO_VOICE_ERR_TRANSPORT
            );

            let invalid_payload = CString::new(
                serde_json::json!({
                    "url": "https://not-websocket.example.com",
                    "token": "test-jwt",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "display_name": "Alice"
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, invalid_payload.as_ptr()),
                MUMBO_VOICE_ERR_TRANSPORT
            );

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_loopback_lifecycle_gain_clamp_and_token_redaction() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());

        unsafe {
            // Default state exposes loopback_mode = "off" and gain = 0.8.
            let initial = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(initial["loopback_mode"], "off");
            assert!((initial["loopback_gain"].as_f64().unwrap() - 0.8).abs() < 1e-5);
            assert_eq!(initial["loopback_uplink_paused"], false);

            // Local loopback works offline.
            assert_eq!(mumbo_voice_set_loopback_local(handle, true), MUMBO_VOICE_OK);
            let local = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(local["loopback_mode"], "local");
            assert_eq!(local["loopback_uplink_paused"], true);

            // Gain clamping & NaN fallback.
            assert_eq!(mumbo_voice_set_loopback_gain(handle, -0.5), MUMBO_VOICE_OK);
            assert_eq!(
                read_and_free(mumbo_voice_state_json(handle))["loopback_gain"],
                0.0
            );
            assert_eq!(mumbo_voice_set_loopback_gain(handle, 1.9), MUMBO_VOICE_OK);
            assert_eq!(
                read_and_free(mumbo_voice_state_json(handle))["loopback_gain"],
                1.0
            );
            assert_eq!(
                mumbo_voice_set_loopback_gain(handle, f32::NAN),
                MUMBO_VOICE_OK
            );
            let nan_state = read_and_free(mumbo_voice_state_json(handle));
            assert!((nan_state["loopback_gain"].as_f64().unwrap() - 0.8).abs() < 1e-5);

            // Malformed JSON containing secret-looking text must never leak into state JSON.
            let bad_json =
                CString::new(r#"{"publisher_token":"TOP_SECRET_MALFORMED_TOKEN""#).unwrap();
            assert_eq!(
                mumbo_voice_start_server_loopback(handle, bad_json.as_ptr()),
                MUMBO_VOICE_ERR_JSON
            );
            let bad_state = read_and_free(mumbo_voice_state_json(handle)).to_string();
            assert!(!bad_state.contains("TOP_SECRET_MALFORMED_TOKEN"));

            // Server loopback start never leaks tokens or room_name in state JSON.
            let pub_tok = "FAKE_PUB_JWT_TOKEN_XYZ_9876";
            let sub_tok = "FAKE_SUB_JWT_TOKEN_ABC_1234";
            let room_name = "mumbo-loopback-secret-nonce";
            let params_json = CString::new(
                serde_json::json!({
                    "session_id": "lb-sess-1",
                    "room_name": room_name,
                    "url": "wss://livekit.example.com",
                    "publisher_token": pub_tok,
                    "subscriber_token": sub_tok,
                    "publisher_identity": "pub-alice",
                    "subscriber_identity": "sub-alice",
                    "audio_profile": "music_hifi"
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_start_server_loopback(handle, params_json.as_ptr()),
                MUMBO_VOICE_OK
            );
            let srv = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(srv["loopback_mode"], "server");
            assert_eq!(srv["loopback_uplink_paused"], true);
            assert_eq!(srv["loopback_telemetry"]["audio_profile"], "music_hifi");
            let srv_text = srv.to_string();
            assert!(!srv_text.contains(pub_tok));
            assert!(!srv_text.contains(sub_tok));
            assert!(!srv_text.contains(room_name));

            // Connect stops loopback and resumes normal uplink gating.
            let join_json = CString::new(
                serde_json::json!({
                    "url": "ws://127.0.0.1:7880",
                    "token": "join-tok",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "display_name": "Alice"
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, join_json.as_ptr()),
                MUMBO_VOICE_OK
            );
            let joined = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(joined["loopback_mode"], "off");
            assert_eq!(joined["loopback_uplink_paused"], false);

            // While loopback is active during a connected room, transmitting/PTT stay paused.
            assert_eq!(mumbo_voice_set_loopback_local(handle, true), MUMBO_VOICE_OK);
            assert_eq!(mumbo_voice_set_transmitting(handle, true), MUMBO_VOICE_OK);
            assert_eq!(mumbo_voice_set_ptt_active(handle, true), MUMBO_VOICE_OK);
            let paused = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(paused["transmitting"], false);
            assert_eq!(paused["ptt_active"], false);
            assert_eq!(paused["loopback_uplink_paused"], true);

            // Deafen zeroes loopback_audio_level cleanly.
            assert_eq!(mumbo_voice_set_deafened(handle, true), MUMBO_VOICE_OK);
            let deaf = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(deaf["deafened"], true);
            assert_eq!(deaf["loopback_audio_level"], 0.0);

            // Stop loopback is idempotent.
            assert_eq!(mumbo_voice_stop_loopback(handle), MUMBO_VOICE_OK);
            assert_eq!(mumbo_voice_stop_loopback(handle), MUMBO_VOICE_OK);
            assert_eq!(
                read_and_free(mumbo_voice_state_json(handle))["loopback_mode"],
                "off"
            );

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_connection_options_auto_reconnect_and_force_relay() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());

        unsafe {
            assert_eq!(
                mumbo_voice_set_connection_options(ptr::null_mut(), false, true),
                MUMBO_VOICE_ERR_NULL
            );

            let initial = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(initial["auto_reconnect"], true);
            assert_eq!(initial["force_relay"], false);

            assert_eq!(
                mumbo_voice_set_connection_options(handle, false, true),
                MUMBO_VOICE_OK
            );
            let updated = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(updated["auto_reconnect"], false);
            assert_eq!(updated["force_relay"], true);

            // Connecting without explicit `options` inherits configured connection options.
            let join_json = CString::new(
                serde_json::json!({
                    "url": "ws://127.0.0.1:7880",
                    "token": "join-tok",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "display_name": "Alice"
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, join_json.as_ptr()),
                MUMBO_VOICE_OK
            );
            let joined = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(joined["auto_reconnect"], false);
            assert_eq!(joined["force_relay"], true);

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_local_mic_preview_lease_and_connect_teardown() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());

        unsafe {
            assert_eq!(
                mumbo_voice_start_local_mic_preview(ptr::null_mut()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_stop_local_mic_preview(ptr::null_mut()),
                MUMBO_VOICE_ERR_NULL
            );
            assert!(!mumbo_voice_is_local_mic_preview_active(ptr::null_mut()));
            assert_eq!(mumbo_voice_local_mic_preview_level(ptr::null_mut()), 0.0);

            assert!(!mumbo_voice_is_local_mic_preview_active(handle));
            assert_eq!(mumbo_voice_local_mic_preview_level(handle), 0.0);

            let initial = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(initial["local_mic_preview_active"], false);
            assert_eq!(initial["local_mic_preview_level"], 0.0);

            // Ref-counted acquire/release.
            assert_eq!(mumbo_voice_start_local_mic_preview(handle), MUMBO_VOICE_OK);
            assert_eq!(mumbo_voice_start_local_mic_preview(handle), MUMBO_VOICE_OK);
            assert!(mumbo_voice_is_local_mic_preview_active(handle));
            let active = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(active["local_mic_preview_active"], true);

            assert_eq!(mumbo_voice_stop_local_mic_preview(handle), MUMBO_VOICE_OK);
            assert!(mumbo_voice_is_local_mic_preview_active(handle));
            assert_eq!(mumbo_voice_stop_local_mic_preview(handle), MUMBO_VOICE_OK);
            assert!(!mumbo_voice_is_local_mic_preview_active(handle));

            // Connect cleanly tears down an active local preview lease.
            assert_eq!(mumbo_voice_start_local_mic_preview(handle), MUMBO_VOICE_OK);
            assert!(mumbo_voice_is_local_mic_preview_active(handle));
            let join_json = CString::new(
                serde_json::json!({
                    "url": "ws://127.0.0.1:7880",
                    "token": "join-tok",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "display_name": "Alice"
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, join_json.as_ptr()),
                MUMBO_VOICE_OK
            );
            assert!(!mumbo_voice_is_local_mic_preview_active(handle));
            assert_eq!(mumbo_voice_local_mic_preview_level(handle), 0.0);

            mumbo_voice_destroy(handle);
        }
    }

    #[test]
    fn ffi_local_input_monitor_mute_safety_bounds_and_disconnect() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());
        unsafe {
            // NULL handle & argument safety.
            assert_eq!(mumbo_voice_local_input_monitor_level(ptr::null_mut()), 0.0);
            assert_eq!(
                mumbo_voice_local_input_monitor_dbfs(ptr::null_mut()),
                crate::METER_FLOOR_DBFS
            );
            assert_eq!(
                mumbo_voice_observe_local_input_monitor_level(ptr::null_mut(), 0.5),
                MUMBO_VOICE_ERR_INVALID_ARG
            );
            assert_eq!(
                mumbo_voice_observe_local_input_monitor_pcm_i16(ptr::null_mut(), ptr::null(), 0),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_observe_local_input_monitor_pcm_i16(handle, ptr::null(), 16),
                MUMBO_VOICE_ERR_NULL
            );
            let small_pcm = [10_000_i16; 4];
            assert_eq!(
                mumbo_voice_observe_local_input_monitor_pcm_i16(
                    handle,
                    small_pcm.as_ptr(),
                    crate::MAX_LOCAL_INPUT_MONITOR_PCM_SAMPLES + 1,
                ),
                MUMBO_VOICE_ERR_INVALID_ARG
            );

            // Disconnected state reports 0.0 / -60.0.
            let initial = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(initial["local_audio_level"], 0.0);
            assert_eq!(initial["local_input_monitor_level"], 0.0);
            assert_eq!(initial["local_input_monitor_dbfs"], crate::METER_FLOOR_DBFS);

            #[cfg(not(feature = "livekit"))]
            {
                // Connect muted.
                let join_json = CString::new(
                    serde_json::json!({
                        "url": "ws://127.0.0.1:7880",
                        "token": "join-tok",
                        "channel_id": "general",
                        "room_name": "mumbo-general",
                        "identity": "alice",
                        "display_name": "Alice",
                        "options": {
                            "muted": true,
                            "deafened": false,
                            "echo_cancellation": true,
                            "noise_suppression": true,
                            "auto_gain_control": true,
                            "e2ee_enabled": false,
                            "e2ee_mode": "off",
                            "allow_screen_share": false,
                            "allow_video": false
                        }
                    })
                    .to_string(),
                )
                .unwrap();
                assert_eq!(
                    mumbo_voice_connect(handle, join_json.as_ptr()),
                    MUMBO_VOICE_OK
                );

                // Feed PCM16 while muted: monitor moves, uplink local_audio_level stays 0.0.
                let pcm = vec![12_000_i16; 960];
                assert_eq!(
                    mumbo_voice_observe_local_input_monitor_pcm_i16(
                        handle,
                        pcm.as_ptr(),
                        pcm.len()
                    ),
                    MUMBO_VOICE_OK
                );
                let mon_level = mumbo_voice_local_input_monitor_level(handle);
                let mon_dbfs = mumbo_voice_local_input_monitor_dbfs(handle);
                assert!(mon_level > 0.0 && mon_level <= 1.0);
                assert!(
                    mon_dbfs > crate::METER_FLOOR_DBFS && mon_dbfs <= crate::METER_CEILING_DBFS
                );

                let muted_snap = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(muted_snap["muted"], true);
                assert_eq!(muted_snap["local_audio_level"], 0.0);
                assert!(
                    muted_snap["local_input_monitor_level"]
                        .as_f64()
                        .unwrap_or(0.0)
                        > 0.0
                );
                assert!(
                    muted_snap["local_input_monitor_dbfs"]
                        .as_f64()
                        .unwrap_or(-99.0)
                        > f64::from(crate::METER_FLOOR_DBFS)
                );
                assert_eq!(muted_snap["participants"][0]["audio_level"], 0.0);
                assert_eq!(muted_snap["participants"][0]["is_speaking"], false);

                // Non-finite and out-of-range raw levels sanitize safely without panic/NaN.
                for raw in [f32::NAN, f32::INFINITY, f32::NEG_INFINITY, -5.0, 5.0] {
                    assert_eq!(
                        mumbo_voice_observe_local_input_monitor_level(handle, raw),
                        MUMBO_VOICE_OK
                    );
                    let lvl = mumbo_voice_local_input_monitor_level(handle);
                    let db = mumbo_voice_local_input_monitor_dbfs(handle);
                    assert!(lvl.is_finite() && (0.0..=1.0).contains(&lvl));
                    assert!(
                        db.is_finite()
                            && (crate::METER_FLOOR_DBFS..=crate::METER_CEILING_DBFS).contains(&db)
                    );
                }

                // Disconnect resets monitor fields back to 0.0 / -60.0.
                assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_OK);
                assert_eq!(mumbo_voice_local_input_monitor_level(handle), 0.0);
                assert_eq!(
                    mumbo_voice_local_input_monitor_dbfs(handle),
                    crate::METER_FLOOR_DBFS
                );
                let disc_snap = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(disc_snap["local_input_monitor_level"], 0.0);
                assert_eq!(
                    disc_snap["local_input_monitor_dbfs"],
                    crate::METER_FLOOR_DBFS
                );
            }

            mumbo_voice_destroy(handle);
        }
    }

    #[test]
    fn ffi_set_audio_quality_roundtrip_and_connect_carryover() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());
        unsafe {
            assert_eq!(
                mumbo_voice_set_audio_quality(ptr::null_mut(), 256_000, true, false),
                MUMBO_VOICE_ERR_NULL
            );

            let initial = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(initial["target_bitrate_bps"], 128_000);
            assert_eq!(initial["hi_res_audio"], false);
            assert_eq!(initial["auto_gain_control"], true);

            assert_eq!(
                mumbo_voice_set_audio_quality(handle, 320_000, true, false),
                MUMBO_VOICE_OK
            );
            let updated = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(updated["target_bitrate_bps"], 320_000);
            assert_eq!(updated["hi_res_audio"], true);
            assert_eq!(updated["auto_gain_control"], false);

            // Connecting without explicit `options` preserves audio quality preferences.
            let join_json = CString::new(
                serde_json::json!({
                    "url": "ws://127.0.0.1:7880",
                    "token": "join-tok",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "display_name": "Alice"
                })
                .to_string(),
            )
            .unwrap();
            let mut request: FfiConnectRequest =
                serde_json::from_slice(join_json.as_bytes()).unwrap();
            let options = request.take_media_options(&(*handle).session.lock().unwrap().transport);
            assert_eq!(options.target_bitrate_bps, Some(320_000));
            assert!(options.hi_res_audio);
            assert!(!options.auto_gain_control);

            // Only the offline transport accepts synthetic tokens.
            #[cfg(not(feature = "livekit"))]
            {
                assert_eq!(
                    mumbo_voice_connect(handle, join_json.as_ptr()),
                    MUMBO_VOICE_OK
                );
                let connected = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(connected["target_bitrate_bps"], 320_000);
                assert_eq!(connected["hi_res_audio"], true);
                assert_eq!(connected["auto_gain_control"], false);
            }

            // Clamps out-of-range bitrate and resets on 0.
            assert_eq!(
                mumbo_voice_set_audio_quality(handle, 999_999, false, true),
                MUMBO_VOICE_OK
            );
            assert_eq!(
                read_and_free(mumbo_voice_state_json(handle))["target_bitrate_bps"],
                510_000
            );
            assert_eq!(
                mumbo_voice_set_audio_quality(handle, 0, false, true),
                MUMBO_VOICE_OK
            );
            assert_eq!(
                read_and_free(mumbo_voice_state_json(handle))["target_bitrate_bps"],
                128_000
            );

            mumbo_voice_destroy(handle);
        }
    }

    #[test]
    fn ffi_connect_deserializes_audio_profile_bitrate_and_hi_res_options() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());
        unsafe {
            let cases = [
                ("low_bandwidth", None, 64_000_u64, false, 12_000_u64),
                ("low_bandwidth", Some(128_000), 510_000, false, 12_000),
                ("voice", Some(48_000), 320_000, false, 48_000),
                ("voice", None, 1_000, false, 12_000),
                ("voice", None, 192_000, false, 192_000),
                ("music_hifi", Some(96_000), 256_000, true, 96_000),
                ("music_hifi", None, 999_999, true, 510_000),
                ("music_hifi", None, 256_000, true, 256_000),
            ];

            for (profile, preset_bps, requested_bps, hi_res, expected_bps) in cases {
                let preset = preset_bps.map(|bps| {
                    let mut preset = crate::AudioProfile::parse(profile).unwrap().preset();
                    preset.max_bitrate_bps = bps;
                    preset
                });
                let connect_json = CString::new(
                    serde_json::json!({
                        "url": "ws://127.0.0.1:7880",
                        "token": "join-tok-redacted",
                        "channel_id": "ch-audio",
                        "room_name": "mumbo-audio",
                        "identity": "alice",
                        "display_name": "Alice",
                        "options": {
                            "muted": false,
                            "deafened": false,
                            "echo_cancellation": true,
                            "noise_suppression": true,
                            "auto_gain_control": true,
                            "e2ee_enabled": false,
                            "e2ee_mode": "none",
                            "audio_profile": profile,
                            "audio_preset": preset,
                            "allow_screen_share": false,
                            "allow_video": false,
                            "auto_reconnect": true,
                            "force_relay": false,
                            "target_bitrate_bps": requested_bps,
                            "hi_res_audio": hi_res
                        }
                    })
                    .to_string(),
                )
                .unwrap();

                let mut request: FfiConnectRequest =
                    serde_json::from_slice(connect_json.as_bytes()).unwrap();
                let options =
                    request.take_media_options(&(*handle).session.lock().unwrap().transport);
                assert_eq!(options.audio_profile.as_str(), profile);
                assert_eq!(options.hi_res_audio, hi_res);
                let params = crate::AudioPublishParams::from_media_options(&options);
                assert_eq!(params.max_bitrate_bps, expected_bps);
                #[cfg(feature = "livekit")]
                assert_eq!(
                    crate::livekit_adapter::audio_publish_options_from_profile(&params)
                        .audio_encoding
                        .unwrap()
                        .max_bitrate,
                    expected_bps
                );

                #[cfg(not(feature = "livekit"))]
                {
                    assert_eq!(
                        mumbo_voice_connect(handle, connect_json.as_ptr()),
                        MUMBO_VOICE_OK
                    );
                    let state = read_and_free(mumbo_voice_state_json(handle));
                    assert_eq!(state["audio_profile"], profile);
                    assert_eq!(state["target_bitrate_bps"], expected_bps);
                    assert_eq!(state["hi_res_audio"], hi_res);
                    assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_OK);
                }
            }

            #[cfg(not(feature = "livekit"))]
            {
                // Reconnecting without explicit `options` carries over audio_profile.
                let carryover_json = CString::new(
                    serde_json::json!({
                        "url": "ws://127.0.0.1:7880",
                        "token": "join-tok-redacted",
                        "channel_id": "ch-audio-2",
                        "room_name": "mumbo-audio-2",
                        "identity": "alice",
                        "display_name": "Alice"
                    })
                    .to_string(),
                )
                .unwrap();
                assert_eq!(
                    mumbo_voice_connect(handle, carryover_json.as_ptr()),
                    MUMBO_VOICE_OK
                );
                let carried = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(carried["audio_profile"], "music_hifi");
                assert_eq!(carried["target_bitrate_bps"], 256_000);
                assert_eq!(carried["hi_res_audio"], true);

                // Warm channel switch without explicit `options` also carries over audio_profile.
                let ch_id = CString::new("ch-audio-3").unwrap();
                let room_name = CString::new("mumbo-audio-3").unwrap();
                let server_url = CString::new("ws://127.0.0.1:7880").unwrap();
                let gen = mumbo_voice_switch_begin(
                    handle,
                    ch_id.as_ptr(),
                    room_name.as_ptr(),
                    server_url.as_ptr(),
                );
                assert!(gen >= 1);
                let switch_json = CString::new(
                    serde_json::json!({
                        "url": "ws://127.0.0.1:7880",
                        "token": "join-tok-redacted",
                        "channel_id": "ch-audio-3",
                        "room_name": "mumbo-audio-3",
                        "identity": "alice",
                        "display_name": "Alice"
                    })
                    .to_string(),
                )
                .unwrap();
                assert_eq!(
                    mumbo_voice_switch_connect(handle, gen, switch_json.as_ptr()),
                    MUMBO_VOICE_OK
                );
                let switched = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(switched["audio_profile"], "music_hifi");
                assert_eq!(switched["target_bitrate_bps"], 256_000);
                assert_eq!(switched["hi_res_audio"], true);
            }

            mumbo_voice_destroy(handle);
        }
    }

    #[test]
    fn ffi_noise_suppression_null_safety_and_status() {
        unsafe {
            assert_eq!(
                mumbo_voice_set_noise_suppression(ptr::null_mut(), true),
                MUMBO_VOICE_ERR_NULL
            );
            assert!(mumbo_voice_noise_suppression_status_json(ptr::null_mut()).is_null());

            let handle = mumbo_voice_create();
            for (enabled, reason) in [(true, "not_capturing"), (false, "disabled")] {
                assert_eq!(
                    mumbo_voice_set_noise_suppression(handle, enabled),
                    MUMBO_VOICE_OK
                );
                let json = mumbo_voice_noise_suppression_status_json(handle);
                assert!(!json.is_null());
                let status: serde_json::Value =
                    serde_json::from_str(CStr::from_ptr(json).to_str().unwrap()).unwrap();
                mumbo_voice_free_string(json);
                assert_eq!(status["active_backend"], "none");
                assert_eq!(status["bypass_reason"], reason);
                assert_eq!(status["frames_processed"], 0);
                assert_eq!(status["sample_rate_hz"], 0);
            }
            mumbo_voice_destroy(handle);
        }
    }

    #[test]
    fn ffi_audio_role_roundtrip_validation_redaction_and_carryover() {
        unsafe {
            assert_eq!(
                mumbo_voice_set_audio_role(ptr::null_mut(), c"non_ducking_media".as_ptr()),
                MUMBO_VOICE_ERR_NULL
            );
            let handle = mumbo_voice_create();
            assert!(!handle.is_null());
            assert_eq!(
                mumbo_voice_set_audio_role(handle, ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            assert!(mumbo_voice_audio_role_status_json(ptr::null_mut()).is_null());

            // Default state JSON includes additive `audio_role` and `active_aec_mode`.
            let initial_state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(initial_state["audio_role"], "non_ducking_media");
            assert_eq!(initial_state["active_aec_mode"], "none");

            // Invalid role names are rejected cleanly.
            for bad in ["", "phone", "unknown_role"] {
                let c_bad = CString::new(bad).unwrap();
                assert_eq!(
                    mumbo_voice_set_audio_role(handle, c_bad.as_ptr()),
                    MUMBO_VOICE_ERR_INVALID_ARG
                );
            }

            // Valid round-trip updates both state JSON and audio_role_status_json.
            let sys_role = CString::new("system_call_mode").unwrap();
            assert_eq!(
                mumbo_voice_set_audio_role(handle, sys_role.as_ptr()),
                MUMBO_VOICE_OK
            );
            let status_ptr = mumbo_voice_audio_role_status_json(handle);
            assert!(!status_ptr.is_null());
            let raw_status = CStr::from_ptr(status_ptr).to_str().unwrap().to_string();
            mumbo_voice_free_string(status_ptr);
            let status: serde_json::Value = serde_json::from_str(&raw_status).unwrap();
            let obj = status.as_object().expect("status must be JSON object");
            assert_eq!(obj.len(), 6, "status schema must contain strictly 6 fields");
            assert_eq!(status["audio_role"], "system_call_mode");
            assert_eq!(status["applied_mechanism"], "system_call_mode");
            assert!(status["linux_pre_adm_env_applied"].is_boolean());
            assert!(status["windows_endpoint_pinned"].is_boolean());
            assert_eq!(status["active_aec_mode"], "none");
            assert!(status["effective_echo_cancellation"].is_boolean());

            // Redaction: status JSON must never leak env vars, paths, or tokens.
            for forbidden in ["HOME", "PATH", "/Users/", "/home/", "token", "secret"] {
                assert!(
                    !raw_status.contains(forbidden),
                    "status JSON leaked unexpected substring {forbidden}: {raw_status}"
                );
            }

            // FfiConnectRequest preserves `audio_role` when `options` is omitted.
            let join_json = serde_json::json!({
                "url": "ws://127.0.0.1:7880",
                "token": "join-tok-redacted",
                "channel_id": "general",
                "room_name": "mumbo-general",
                "identity": "alice",
                "display_name": "Alice"
            })
            .to_string();
            let mut request: FfiConnectRequest = serde_json::from_str(&join_json).unwrap();
            let carried = request.take_media_options(&(*handle).session.lock().unwrap().transport);
            assert_eq!(carried.audio_role, AudioRole::SystemCallMode);

            let state_after = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state_after["audio_role"], "system_call_mode");

            let non_ducking = CString::new("non_ducking_media").unwrap();
            assert_eq!(
                mumbo_voice_set_audio_role(handle, non_ducking.as_ptr()),
                MUMBO_VOICE_OK
            );
            assert_eq!(
                read_and_free(mumbo_voice_state_json(handle))["audio_role"],
                "non_ducking_media"
            );

            mumbo_voice_destroy(handle);
        }
    }

    #[test]
    fn ffi_bvc_voiceprint_null_safety_and_round_trip() {
        let dir = std::env::temp_dir().join(format!(
            "mumbo_ffi_bvc_roundtrip_sentinel_{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let dir_c = CString::new(dir.to_str().expect("utf8 dir")).unwrap();
        let model_c = CString::new("bvc.speaker.campplus.v1").unwrap();
        let bad_model_c = CString::new("unknown_model").unwrap();
        let tier_bvc_c = CString::new("voice_lock_bvc").unwrap();
        let tier_std_c = CString::new("standard").unwrap();
        let tier_bad_c = CString::new("invalid_tier").unwrap();
        let cfg_c = CString::new(
            serde_json::json!({
                "enabled": true,
                "model": "cam_plus_plus",
                "open_threshold": 0.65,
                "release_threshold": 0.45,
                "hold_duration_ms": 200,
                "smoothing_window_frames": 3,
                "floor_probability": 0.05
            })
            .to_string(),
        )
        .unwrap();
        let bad_cfg_c = CString::new("{not-valid-json").unwrap();

        unsafe {
            // NULL pointer safety across all 9 exports.
            assert_eq!(
                mumbo_voice_bvc_enrollment_start(ptr::null_mut(), ptr::null(), ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_bvc_enrollment_push_pcm16(ptr::null_mut(), ptr::null(), 0),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_bvc_enrollment_finalize(ptr::null_mut(), 0),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_bvc_enrollment_cancel(ptr::null_mut()),
                MUMBO_VOICE_ERR_NULL
            );
            assert!(mumbo_voice_bvc_voiceprint_status_json(ptr::null_mut()).is_null());
            assert_eq!(
                mumbo_voice_bvc_voiceprint_delete(ptr::null_mut()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_bvc_set_l2a_config(ptr::null_mut(), ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_bvc_set_tier(ptr::null_mut(), ptr::null(), false),
                MUMBO_VOICE_ERR_NULL
            );
            assert!(mumbo_voice_bvc_runtime_status_json(ptr::null_mut()).is_null());

            let handle = mumbo_voice_create();
            assert!(!handle.is_null());

            // Initial redacted status.
            let init_vp = read_and_free(mumbo_voice_bvc_voiceprint_status_json(handle));
            assert_eq!(init_vp["enrolled"], false);
            assert!(init_vp["model_id"].is_null());
            assert_eq!(init_vp["duration_ms"], 0);
            assert_eq!(init_vp["updated_at_ms"], 0);

            // Invalid args rejected cleanly.
            assert_eq!(
                mumbo_voice_bvc_enrollment_start(handle, bad_model_c.as_ptr(), dir_c.as_ptr()),
                MUMBO_VOICE_ERR_INVALID_ARG
            );
            assert_eq!(
                mumbo_voice_bvc_set_tier(handle, tier_bad_c.as_ptr(), false),
                MUMBO_VOICE_ERR_INVALID_ARG
            );
            assert_eq!(
                mumbo_voice_bvc_set_l2a_config(handle, bad_cfg_c.as_ptr()),
                MUMBO_VOICE_ERR_JSON
            );
            assert_eq!(
                mumbo_voice_bvc_enrollment_push_pcm16(handle, ptr::null(), 16),
                MUMBO_VOICE_ERR_NULL
            );

            // Start -> push -> cancel zeroes buffer and leaves unenrolled.
            assert_eq!(
                mumbo_voice_bvc_enrollment_start(handle, model_c.as_ptr(), dir_c.as_ptr()),
                MUMBO_VOICE_OK
            );
            let frame: Vec<i16> = (0..480)
                .map(|i| {
                    let t = i as f32 / 48_000.0;
                    ((2.0 * std::f32::consts::PI * 240.0 * t).sin() * 14_000.0) as i16
                })
                .collect();
            assert_eq!(
                mumbo_voice_bvc_enrollment_push_pcm16(handle, frame.as_ptr(), frame.len()),
                MUMBO_VOICE_OK
            );
            assert_eq!(mumbo_voice_bvc_enrollment_cancel(handle), MUMBO_VOICE_OK);
            assert_eq!(
                mumbo_voice_bvc_enrollment_finalize(handle, 1_766_000_000_000),
                MUMBO_VOICE_ERR_INVALID_ARG
            );

            // Full round-trip: start -> push 5s -> finalize -> status -> set_l2a_config -> set_tier -> runtime_status -> delete.
            assert_eq!(
                mumbo_voice_bvc_enrollment_start(handle, model_c.as_ptr(), dir_c.as_ptr()),
                MUMBO_VOICE_OK
            );
            // Push 500 x 10 ms frames = 5.0 s active speech.
            for _ in 0..500 {
                assert_eq!(
                    mumbo_voice_bvc_enrollment_push_pcm16(handle, frame.as_ptr(), frame.len()),
                    MUMBO_VOICE_OK
                );
            }
            assert_eq!(
                mumbo_voice_bvc_enrollment_finalize(handle, 1_766_000_123_456),
                MUMBO_VOICE_OK
            );

            let enrolled_vp = read_and_free(mumbo_voice_bvc_voiceprint_status_json(handle));
            let vp_text = enrolled_vp.to_string();
            assert_eq!(enrolled_vp["enrolled"], true);
            assert_eq!(enrolled_vp["model_id"], "bvc.speaker.campplus.v1");
            assert_eq!(enrolled_vp["duration_ms"], 5_000);
            assert_eq!(enrolled_vp["updated_at_ms"], 1_766_000_123_456u64);
            assert_eq!(enrolled_vp.as_object().unwrap().len(), 4);
            assert!(!vp_text.contains("mumbo_ffi_bvc_roundtrip_sentinel"));

            assert_eq!(
                mumbo_voice_bvc_set_l2a_config(handle, cfg_c.as_ptr()),
                MUMBO_VOICE_OK
            );
            assert_eq!(
                mumbo_voice_bvc_set_tier(handle, tier_bvc_c.as_ptr(), false),
                MUMBO_VOICE_OK
            );
            let rt = read_and_free(mumbo_voice_bvc_runtime_status_json(handle));
            let rt_text = rt.to_string();
            assert_eq!(rt["requested_tier"], "voice_lock_bvc");
            assert_eq!(rt["active_tier"], "voice_lock_bvc");
            assert_eq!(rt["degraded"], false);
            assert_eq!(rt["degrade_count"], 0);
            assert_eq!(rt["bypass_reason"], "none");
            assert_eq!(rt["enrolled"], true);
            assert_eq!(rt.as_object().unwrap().len(), 8);
            assert!(!rt_text.contains("mumbo_ffi_bvc_roundtrip_sentinel"));

            // Also verify `standard` alias and hi_res_bypass flag.
            assert_eq!(
                mumbo_voice_bvc_set_tier(handle, tier_std_c.as_ptr(), true),
                MUMBO_VOICE_OK
            );
            let rt_bypass = read_and_free(mumbo_voice_bvc_runtime_status_json(handle));
            assert_eq!(rt_bypass["requested_tier"], "fallback");
            assert_eq!(rt_bypass["bypass_reason"], "hi_res_mode");

            // Confirm state_json does not leak voiceprint path or raw bytes.
            let state_text = read_and_free(mumbo_voice_state_json(handle)).to_string();
            assert!(!state_text.contains("mumbo_ffi_bvc_roundtrip_sentinel"));
            assert!(!state_text.contains("voiceprint.bin"));
            assert!(!state_text.contains("MBVP"));

            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                let vp_file = dir.join("voiceprint.bin");
                assert!(vp_file.exists());
                let mode = std::fs::metadata(&vp_file)
                    .expect("vp meta")
                    .permissions()
                    .mode()
                    & 0o777;
                assert_eq!(mode, 0o600);
            }

            // Delete removes persisted file and zeroes in-memory status.
            assert_eq!(mumbo_voice_bvc_voiceprint_delete(handle), MUMBO_VOICE_OK);
            assert!(!dir.join("voiceprint.bin").exists());
            let after_del = read_and_free(mumbo_voice_bvc_voiceprint_status_json(handle));
            assert_eq!(after_del["enrolled"], false);
            assert!(after_del["model_id"].is_null());

            mumbo_voice_destroy(handle);
        }

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn ffi_switch_null_utf8_safety_and_redaction() {
        unsafe {
            assert_eq!(
                mumbo_voice_switch_begin(ptr::null_mut(), ptr::null(), ptr::null(), ptr::null()),
                0
            );
            assert_eq!(
                mumbo_voice_switch_connect(ptr::null_mut(), 1, ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_switch_cancel(ptr::null_mut(), 0),
                MUMBO_VOICE_ERR_NULL
            );
            assert!(mumbo_voice_switch_status_json(ptr::null_mut()).is_null());

            let handle = mumbo_voice_create();
            assert!(!handle.is_null());

            let ch = CString::new("ch-1").unwrap();
            let room = CString::new("room-1").unwrap();
            let empty = CString::new("   ").unwrap();
            let bad_utf8: [u8; 2] = [0xff, 0x00];

            assert_eq!(
                mumbo_voice_switch_begin(handle, ptr::null(), room.as_ptr(), ptr::null()),
                0
            );
            assert_eq!(
                mumbo_voice_switch_begin(handle, ch.as_ptr(), ptr::null(), ptr::null()),
                0
            );
            assert_eq!(
                mumbo_voice_switch_begin(handle, empty.as_ptr(), room.as_ptr(), ptr::null()),
                0
            );
            assert_eq!(
                mumbo_voice_switch_begin(handle, ch.as_ptr(), empty.as_ptr(), ptr::null()),
                0
            );
            assert_eq!(
                mumbo_voice_switch_begin(
                    handle,
                    bad_utf8.as_ptr().cast::<c_char>(),
                    room.as_ptr(),
                    ptr::null()
                ),
                0
            );
            assert_eq!(
                mumbo_voice_switch_begin(
                    handle,
                    ch.as_ptr(),
                    room.as_ptr(),
                    bad_utf8.as_ptr().cast::<c_char>()
                ),
                0
            );
            assert_eq!(
                mumbo_voice_switch_connect(handle, 1, ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_switch_connect(handle, 1, bad_utf8.as_ptr().cast::<c_char>()),
                MUMBO_VOICE_ERR_UTF8
            );

            // Initial status is idle with strictly redacted keys.
            let status = read_and_free(mumbo_voice_switch_status_json(handle));
            assert_eq!(status["phase"], "idle");
            assert_eq!(status["switch_generation"], 0);
            assert_eq!(status["warm_audio_retained"], false);

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_switch_rapid_supersede_stale_noop_and_e2ee_fail_closed() {
        let fake_jwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJhbGljZSIsInJvb20iOiJyb29tLWEifQ.c2lnbmF0dXJlMTIzNDU2";
        unsafe {
            let handle = mumbo_voice_create();
            assert!(!handle.is_null());

            // Connect initially into room-root.
            let init_json = CString::new(format!(
                r#"{{"url":"wss://voice.example.com/rtc","token":"{fake_jwt}","channel_id":"root","room_name":"room-root","identity":"alice","display_name":"Alice"}}"#
            ))
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, init_json.as_ptr()),
                MUMBO_VOICE_OK
            );

            // Rapid A -> B -> C switch requests (latest-wins).
            let ch_a = CString::new("ch-a").unwrap();
            let room_a = CString::new("room-a").unwrap();
            let ch_b = CString::new("ch-b").unwrap();
            let room_b = CString::new("room-b").unwrap();
            let ch_c = CString::new("ch-c").unwrap();
            let room_c = CString::new("room-c").unwrap();
            let same_url = CString::new("WSS://VOICE.EXAMPLE.COM:443/rtc?foo=bar").unwrap();

            let gen_a =
                mumbo_voice_switch_begin(handle, ch_a.as_ptr(), room_a.as_ptr(), same_url.as_ptr());
            let gen_b =
                mumbo_voice_switch_begin(handle, ch_b.as_ptr(), room_b.as_ptr(), same_url.as_ptr());
            let gen_c =
                mumbo_voice_switch_begin(handle, ch_c.as_ptr(), room_c.as_ptr(), same_url.as_ptr());
            assert!(gen_a >= 1 && gen_b > gen_a && gen_c > gen_b);

            // Stale switch_connect for A is a safe no-op returning OK without changing room.
            let a_json = CString::new(format!(
                r#"{{"url":"wss://voice.example.com","token":"{fake_jwt}","channel_id":"ch-a","room_name":"room-a","identity":"alice","display_name":"Alice"}}"#
            ))
            .unwrap();
            assert_eq!(
                mumbo_voice_switch_connect(handle, gen_a, a_json.as_ptr()),
                MUMBO_VOICE_OK
            );
            let state_after_stale = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state_after_stale["room_name"], "room-root");

            // Stale cancel for B is also a safe no-op.
            assert_eq!(mumbo_voice_switch_cancel(handle, gen_b), MUMBO_VOICE_OK);

            // Latest generation C commits cleanly as same-server warm switch.
            let c_json = CString::new(format!(
                r#"{{"url":"wss://voice.example.com:443/rtc","token":"{fake_jwt}","channel_id":"ch-c","room_name":"room-c","identity":"alice","display_name":"Alice"}}"#
            ))
            .unwrap();
            assert_eq!(
                mumbo_voice_switch_connect(handle, gen_c, c_json.as_ptr()),
                MUMBO_VOICE_OK
            );
            let state_c = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state_c["room_name"], "room-c");
            assert_eq!(state_c["channel_id"], "ch-c");

            let status_c = read_and_free(mumbo_voice_switch_status_json(handle));
            let status_c_text = status_c.to_string();
            assert_eq!(status_c["phase"], "ready");
            assert_eq!(status_c["switch_generation"], gen_c);
            assert_eq!(status_c["same_server"], true);
            assert_eq!(status_c["warm_audio_retained"], true);
            assert!(!status_c_text.contains(fake_jwt));
            assert!(!status_c_text.contains("token"));
            assert!(!status_c_text.contains("voice.example.com"));

            // Cancel(0) on an active switch transitions back to idle.
            let ch_d = CString::new("ch-d").unwrap();
            let room_d = CString::new("room-d").unwrap();
            let gen_d =
                mumbo_voice_switch_begin(handle, ch_d.as_ptr(), room_d.as_ptr(), same_url.as_ptr());
            assert!(gen_d > gen_c);
            assert_eq!(mumbo_voice_switch_cancel(handle, 0), MUMBO_VOICE_OK);
            let status_d = read_and_free(mumbo_voice_switch_status_json(handle));
            assert_eq!(status_d["phase"], "idle");

            // Switching to a different room with E2EE enabled fails closed and clears old keys.
            let key = b"super-secret-room-key-1234567890";
            assert_eq!(
                mumbo_voice_set_e2ee_key(handle, ptr::null(), 0, key.as_ptr(), key.len(), 0),
                MUMBO_VOICE_OK
            );
            let ch_e = CString::new("ch-e").unwrap();
            let room_e = CString::new("room-e").unwrap();
            let gen_e =
                mumbo_voice_switch_begin(handle, ch_e.as_ptr(), room_e.as_ptr(), same_url.as_ptr());
            let e_json = CString::new(format!(
                r#"{{"url":"wss://voice.example.com:443/rtc","token":"{fake_jwt}","channel_id":"ch-e","room_name":"room-e","identity":"alice","display_name":"Alice","options":{{"muted":false,"deafened":false,"echo_cancellation":true,"noise_suppression":true,"auto_gain_control":true,"e2ee_enabled":true,"e2ee_mode":"sframe_shared_key","allow_screen_share":false,"allow_video":false}}}}"#
            ))
            .unwrap();
            assert_eq!(
                mumbo_voice_switch_connect(handle, gen_e, e_json.as_ptr()),
                MUMBO_VOICE_ERR_TRANSPORT
            );
            let status_e = read_and_free(mumbo_voice_switch_status_json(handle));
            assert_eq!(status_e["phase"], "failed");
            assert_eq!(status_e["warm_audio_retained"], false);
            assert!(!status_e.to_string().contains(fake_jwt));
            assert!(!status_e.to_string().contains("super-secret-room-key"));

            // Disconnect invalidates any subsequent in-flight switch.
            let gen_f =
                mumbo_voice_switch_begin(handle, ch_d.as_ptr(), room_d.as_ptr(), same_url.as_ptr());
            assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_OK);
            let status_after_disc = read_and_free(mumbo_voice_switch_status_json(handle));
            assert_eq!(status_after_disc["phase"], "idle");
            assert!(gen_f > gen_e);

            mumbo_voice_destroy(handle);
        }
    }

    #[test]
    fn video_stage_ffi_null_safety_caps_retry_and_redaction() {
        unsafe {
            assert!(mumbo_voice_live_tracks_json(ptr::null_mut()).is_null());
            assert_eq!(
                mumbo_voice_set_video_track_subscribed(ptr::null_mut(), ptr::null(), true),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_poll_video_frame_rgba(
                    ptr::null_mut(),
                    ptr::null(),
                    ptr::null_mut(),
                    0,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                ),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_set_screen_audio_volume(ptr::null_mut(), ptr::null(), 0.5),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_set_screen_share_enabled(ptr::null_mut(), true, ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );

            let handle = mumbo_voice_create();
            assert!(!handle.is_null());

            // Verify exact default LiveTracksSnapshot JSON schema and zero secret fields.
            let initial_ptr = mumbo_voice_live_tracks_json(handle);
            assert!(!initial_ptr.is_null());
            let initial_str = CStr::from_ptr(initial_ptr).to_str().unwrap().to_owned();
            mumbo_voice_free_string(initial_ptr);
            assert!(!initial_str.contains("stream_key"));
            assert!(!initial_str.contains("token"));
            assert!(!initial_str.contains("eyJ"));
            let snap: serde_json::Value = serde_json::from_str(&initial_str).unwrap();
            assert_eq!(snap["max_concurrent_streams"], 2);
            assert_eq!(snap["subscribed_video_count"], 0);
            assert_eq!(snap["default_screen_audio_volume"], 1.0);
            assert_eq!(snap["local_screen_share"]["enabled"], false);
            assert_eq!(snap["local_screen_share"]["preset"], "720p30");
            assert_eq!(snap["local_screen_share"]["width"], 1280);
            assert_eq!(snap["local_screen_share"]["height"], 720);
            assert_eq!(snap["local_screen_share"]["fps"], 30);
            assert_eq!(snap["local_screen_share"]["max_bitrate_bps"], 2_500_000);
            assert!(snap["video_tracks"].is_array());
            assert!(snap["screen_audio_tracks"].is_array());

            // Screen share fails closed when allow_screen_share == false.
            let bad_preset = CString::new(r#"{"preset":"4k60"}"#).unwrap();
            assert_eq!(
                mumbo_voice_set_screen_share_enabled(handle, true, bad_preset.as_ptr()),
                MUMBO_VOICE_ERR_JSON
            );
            assert_eq!(
                mumbo_voice_set_screen_share_enabled(handle, true, ptr::null()),
                MUMBO_VOICE_ERR_INVALID_ARG
            );

            // Disabling screen share is idempotent and succeeds offline.
            let preset_1080 =
                CString::new(r#"{"preset":"1080p60","include_cursor":true}"#).unwrap();
            assert_eq!(
                mumbo_voice_set_screen_share_enabled(handle, false, preset_1080.as_ptr()),
                MUMBO_VOICE_OK
            );
            let after_preset_ptr = mumbo_voice_live_tracks_json(handle);
            let after_preset: serde_json::Value =
                serde_json::from_str(CStr::from_ptr(after_preset_ptr).to_str().unwrap()).unwrap();
            mumbo_voice_free_string(after_preset_ptr);
            assert_eq!(after_preset["local_screen_share"]["preset"], "1080p60");
            assert_eq!(after_preset["local_screen_share"]["width"], 1920);
            assert_eq!(after_preset["local_screen_share"]["height"], 1080);
            assert_eq!(after_preset["local_screen_share"]["fps"], 60);
            assert_eq!(
                after_preset["local_screen_share"]["max_bitrate_bps"],
                6_000_000
            );

            // Volume clamp: NaN -> 1.0, negative -> 0.0, >1.0 -> 1.0.
            assert_eq!(
                mumbo_voice_set_screen_audio_volume(handle, ptr::null(), f32::NAN),
                MUMBO_VOICE_OK
            );
            assert_eq!(
                mumbo_voice_set_screen_audio_volume(handle, ptr::null(), -2.0),
                MUMBO_VOICE_OK
            );
            let vol_ptr = mumbo_voice_live_tracks_json(handle);
            let vol_snap: serde_json::Value =
                serde_json::from_str(CStr::from_ptr(vol_ptr).to_str().unwrap()).unwrap();
            mumbo_voice_free_string(vol_ptr);
            assert_eq!(vol_snap["default_screen_audio_volume"], 0.0);

            assert_eq!(
                mumbo_voice_set_screen_audio_volume(handle, ptr::null(), 2.5),
                MUMBO_VOICE_OK
            );
            let vol_ptr2 = mumbo_voice_live_tracks_json(handle);
            let vol_snap2: serde_json::Value =
                serde_json::from_str(CStr::from_ptr(vol_ptr2).to_str().unwrap()).unwrap();
            mumbo_voice_free_string(vol_ptr2);
            assert_eq!(vol_snap2["default_screen_audio_volume"], 1.0);

            // Poll on missing track returns MUMBO_VOICE_NO_FRAME; non-null length with NULL dst returns ERR_NULL.
            let sid_missing = CString::new("TR_MISSING").unwrap();
            assert_eq!(
                mumbo_voice_poll_video_frame_rgba(
                    handle,
                    sid_missing.as_ptr(),
                    ptr::null_mut(),
                    16,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                ),
                MUMBO_VOICE_ERR_NULL
            );
            let mut oversized_probe_byte = 0u8;
            assert_eq!(
                mumbo_voice_poll_video_frame_rgba(
                    handle,
                    sid_missing.as_ptr(),
                    &mut oversized_probe_byte,
                    (isize::MAX as usize) + 1,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                ),
                MUMBO_VOICE_ERR_INVALID_ARG
            );
            assert_eq!(
                mumbo_voice_poll_video_frame_rgba(
                    handle,
                    sid_missing.as_ptr(),
                    ptr::null_mut(),
                    0,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                    ptr::null_mut(),
                ),
                MUMBO_VOICE_NO_FRAME
            );

            // In mock mode, inject 3 discovered video tracks to verify 2-stream cap + buffer retry contract.
            #[cfg(not(feature = "livekit"))]
            {
                let mut session = (&*handle).session.lock().unwrap();
                for sid in ["TR_V1", "TR_V2", "TR_V3"] {
                    session.video_stage.upsert_video_track(
                        sid.into(),
                        format!("user-{sid}"),
                        format!("User {sid}"),
                        crate::LiveVideoTrackSource::ScreenShare,
                        false,
                        false,
                        2,
                        2,
                        false,
                    );
                }
                drop(session);

                let v1 = CString::new("TR_V1").unwrap();
                let v2 = CString::new("TR_V2").unwrap();
                let v3 = CString::new("TR_V3").unwrap();
                assert_eq!(
                    mumbo_voice_set_video_track_subscribed(handle, v1.as_ptr(), true),
                    MUMBO_VOICE_OK
                );
                assert_eq!(
                    mumbo_voice_set_video_track_subscribed(handle, v2.as_ptr(), true),
                    MUMBO_VOICE_OK
                );
                assert_eq!(
                    mumbo_voice_set_video_track_subscribed(handle, v3.as_ptr(), true),
                    MUMBO_VOICE_ERR_LIMIT
                );

                // Stage a 2x2 RGBA frame on TR_V1.
                let pixels: [u8; 16] = [
                    255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 0, 255,
                ];
                (&*handle)
                    .session
                    .lock()
                    .unwrap()
                    .video_stage
                    .store_video_frame_rgba("TR_V1", 2, 2, 8, 123_456, &pixels)
                    .unwrap();

                let mut w = 0u32;
                let mut h = 0u32;
                let mut stride = 0u32;
                let mut ts = 0i64;
                // Size probe (dst_ptr = NULL, dst_len = 0) reports BUFFER_TOO_SMALL and populates dims.
                assert_eq!(
                    mumbo_voice_poll_video_frame_rgba(
                        handle,
                        v1.as_ptr(),
                        ptr::null_mut(),
                        0,
                        &mut w,
                        &mut h,
                        &mut stride,
                        &mut ts,
                    ),
                    MUMBO_VOICE_ERR_BUFFER_TOO_SMALL
                );
                assert_eq!((w, h, stride), (2, 2, 8));

                // Full copy succeeds with exact RGBA8888 bytes and timestamp.
                let mut dst = [0u8; 16];
                assert_eq!(
                    mumbo_voice_poll_video_frame_rgba(
                        handle,
                        v1.as_ptr(),
                        dst.as_mut_ptr(),
                        dst.len(),
                        &mut w,
                        &mut h,
                        &mut stride,
                        &mut ts,
                    ),
                    MUMBO_VOICE_OK
                );
                assert_eq!((w, h, stride, ts), (2, 2, 8, 123_456));
                assert_eq!(dst, pixels);

                // Second poll with no new frame returns MUMBO_VOICE_NO_FRAME.
                assert_eq!(
                    mumbo_voice_poll_video_frame_rgba(
                        handle,
                        v1.as_ptr(),
                        dst.as_mut_ptr(),
                        dst.len(),
                        ptr::null_mut(),
                        ptr::null_mut(),
                        ptr::null_mut(),
                        ptr::null_mut(),
                    ),
                    MUMBO_VOICE_NO_FRAME
                );

                // Connect with allow_screen_share == true: mock DesktopCapturer fails cleanly with ERR_TRANSPORT.
                let join = CString::new(
                    r#"{"url":"wss://voice.example.com/rtc","token":"eyJhbGciOiJIUzI1NiJ9.fake.sig","channel_id":"ch-1","room_name":"room-1","identity":"alice","display_name":"Alice","options":{"muted":false,"deafened":false,"echo_cancellation":true,"noise_suppression":true,"auto_gain_control":true,"e2ee_enabled":false,"e2ee_mode":"none","allow_screen_share":true,"allow_video":true}}"#,
                )
                .unwrap();
                assert_eq!(mumbo_voice_connect(handle, join.as_ptr()), MUMBO_VOICE_OK);
                assert_eq!(
                    mumbo_voice_set_screen_share_enabled(handle, true, preset_1080.as_ptr()),
                    MUMBO_VOICE_ERR_TRANSPORT
                );
                let err_snap_ptr = mumbo_voice_live_tracks_json(handle);
                let err_snap_str = CStr::from_ptr(err_snap_ptr).to_str().unwrap().to_owned();
                mumbo_voice_free_string(err_snap_ptr);
                assert!(!err_snap_str.contains("eyJhbGci"));
                assert!(!err_snap_str.contains("voice.example.com"));
            }

            mumbo_voice_destroy(handle);
        }
    }

    #[test]
    fn ffi_stream_room_null_safety_redaction_and_split_lifecycle() {
        unsafe {
            assert_eq!(
                mumbo_voice_connect_stream_room(ptr::null_mut(), ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_disconnect_stream_room(ptr::null_mut()),
                MUMBO_VOICE_ERR_NULL
            );
            assert!(mumbo_voice_stream_room_status_json(ptr::null_mut()).is_null());

            let handle = mumbo_voice_create();
            assert!(!handle.is_null());
            assert_eq!(
                mumbo_voice_connect_stream_room(handle, ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            let bad_utf8 = [0xff_u8, 0x00];
            assert_eq!(
                mumbo_voice_connect_stream_room(handle, bad_utf8.as_ptr().cast::<c_char>()),
                MUMBO_VOICE_ERR_UTF8
            );
            let bad_json =
                CString::new(r#"{"url":"wss://node-b?token=eyJhbGciOiJIUzI1NiJ9.bad.sig""#)
                    .unwrap();
            assert_eq!(
                mumbo_voice_connect_stream_room(handle, bad_json.as_ptr()),
                MUMBO_VOICE_ERR_JSON
            );
            let state_after_bad_json = read_and_free(mumbo_voice_state_json(handle));
            let err_str = state_after_bad_json["last_error"].as_str().unwrap_or("");
            assert!(!err_str.contains("eyJhbGci"));
            assert!(!err_str.contains("token="));

            // Invalid scheme rejected on both mock and livekit builds without leaking secrets.
            let bad_url = CString::new(
                r#"{"url":"https://node-b.example.com:7880?access_token=secret-q","token":"eyJhbGciOiJIUzI1NiJ9.tok.sig","room_name":"mumbo-live-1","stream_node_id":"node-b"}"#,
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect_stream_room(handle, bad_url.as_ptr()),
                MUMBO_VOICE_ERR_TRANSPORT
            );
            let failed_status_ptr = mumbo_voice_stream_room_status_json(handle);
            let failed_status_raw = CStr::from_ptr(failed_status_ptr)
                .to_str()
                .unwrap()
                .to_owned();
            mumbo_voice_free_string(failed_status_ptr);
            assert!(!failed_status_raw.contains("eyJhbGci"));
            assert!(!failed_status_raw.contains("secret-q"));
            assert!(!failed_status_raw.contains("node-b.example.com"));

            // Backward-compatible legacy FfiConnectRequest deserialization.
            let legacy: FfiConnectRequest = serde_json::from_str(
                r#"{"url":"wss://node-a.example.com:7880","token":"tok","room_name":"mumbo-1"}"#,
            )
            .unwrap();
            assert!(!legacy.stream_split);
            assert_eq!(legacy.voice_node_id, None);
            assert_eq!(legacy.stream_node_id, None);
            assert_eq!(legacy.live_room_name, None);

            #[cfg(not(feature = "livekit"))]
            {
                let primary_split = CString::new(
                    serde_json::json!({
                        "url": "wss://node-a.example.com:7880",
                        "token": "eyJhbGciOiJIUzI1NiJ9.primary.sig",
                        "channel_id": "ch-1",
                        "room_name": "mumbo-ch-1",
                        "identity": "alice",
                        "display_name": "Alice",
                        "voice_node_id": "node-a",
                        "voice_node_region": "us-east",
                        "stream_node_id": "node-b",
                        "stream_node_region": "eu-west",
                        "stream_split": true,
                        "live_room_name": "mumbo-live-ch-1",
                        "options": {
                            "muted": false,
                            "deafened": false,
                            "echo_cancellation": true,
                            "noise_suppression": true,
                            "auto_gain_control": true,
                            "e2ee_enabled": false,
                            "e2ee_mode": "none",
                            "allow_screen_share": true,
                            "allow_video": true
                        }
                    })
                    .to_string(),
                )
                .unwrap();
                assert_eq!(
                    mumbo_voice_connect(handle, primary_split.as_ptr()),
                    MUMBO_VOICE_OK
                );

                // In split mode, screen share fails closed before stream_room connects.
                assert_eq!(
                    mumbo_voice_set_screen_share_enabled(handle, true, ptr::null()),
                    MUMBO_VOICE_ERR_TRANSPORT
                );

                // Connect independent secondary stream room on Node B.
                let stream_join = CString::new(
                    serde_json::json!({
                        "url": "wss://node-b.example.com:7880?access_token=never-leak",
                        "token": "eyJhbGciOiJIUzI1NiJ9.streamb.sig",
                        "channel_id": "ch-1",
                        "room_name": "mumbo-live-ch-1",
                        "stream_node_id": "node-b",
                        "stream_node_region": "eu-west",
                        "identity": "alice",
                        "display_name": "Alice",
                        "role": "publisher"
                    })
                    .to_string(),
                )
                .unwrap();
                assert_eq!(
                    mumbo_voice_connect_stream_room(handle, stream_join.as_ptr()),
                    MUMBO_VOICE_OK
                );

                let status_ptr = mumbo_voice_stream_room_status_json(handle);
                let status_raw = CStr::from_ptr(status_ptr).to_str().unwrap().to_owned();
                mumbo_voice_free_string(status_ptr);
                assert!(!status_raw.contains("eyJhbGci"));
                assert!(!status_raw.contains("never-leak"));
                assert!(!status_raw.contains("streamb"));
                let status: serde_json::Value = serde_json::from_str(&status_raw).unwrap();
                assert_eq!(status["state"], "Connected");
                assert_eq!(status["stream_split"], true);
                assert_eq!(status["stream_node_id"], "node-b");
                assert_eq!(status["stream_node_region"], "eu-west");
                assert_eq!(status["room_name"], "mumbo-live-ch-1");
                assert!(status["last_error"].is_null());

                let tracks = read_and_free(mumbo_voice_live_tracks_json(handle));
                assert_eq!(tracks["stream_split"], true);
                assert_eq!(tracks["stream_node_id"], "node-b");
                assert_eq!(tracks["stream_room_state"], "connected");

                // Primary Node A session remains intact and audio_role/NS APIs keep working.
                let state = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(state["state"], "Connected");
                assert_eq!(state["room_name"], "mumbo-ch-1");
                assert_eq!(state["audio_role"], "non_ducking_media");
                let ns = read_and_free(mumbo_voice_noise_suppression_status_json(handle));
                assert!(ns["active_backend"].is_string());

                // Disconnecting secondary stream room leaves Node A connected.
                assert_eq!(mumbo_voice_disconnect_stream_room(handle), MUMBO_VOICE_OK);
                let state_after = read_and_free(mumbo_voice_state_json(handle));
                assert_eq!(state_after["state"], "Connected");
                let status_after = read_and_free(mumbo_voice_stream_room_status_json(handle));
                assert_eq!(status_after["state"], "Disconnected");
                assert!(status_after["stream_node_id"].is_null());
                assert!(status_after["room_name"].is_null());

                // Reconnect stream_room and verify cross-node warm switch tears it down.
                assert_eq!(
                    mumbo_voice_connect_stream_room(handle, stream_join.as_ptr()),
                    MUMBO_VOICE_OK
                );
                let target_ch = CString::new("ch-2").unwrap();
                let target_room = CString::new("mumbo-ch-2").unwrap();
                let target_url = CString::new("wss://node-c.example.com:7880").unwrap();
                let gen = mumbo_voice_switch_begin(
                    handle,
                    target_ch.as_ptr(),
                    target_room.as_ptr(),
                    target_url.as_ptr(),
                );
                assert!(gen >= 1);
                let switch_payload = CString::new(
                    serde_json::json!({
                        "url": "wss://node-c.example.com:7880",
                        "token": "eyJhbGciOiJIUzI1NiJ9.nodec.sig",
                        "channel_id": "ch-2",
                        "room_name": "mumbo-ch-2",
                        "identity": "alice",
                        "display_name": "Alice",
                        "voice_node_id": "node-c",
                        "stream_node_id": "node-b",
                        "stream_split": true,
                        "live_room_name": "mumbo-live-ch-1"
                    })
                    .to_string(),
                )
                .unwrap();
                assert_eq!(
                    mumbo_voice_switch_connect(handle, gen, switch_payload.as_ptr()),
                    MUMBO_VOICE_OK
                );
                let post_switch = read_and_free(mumbo_voice_stream_room_status_json(handle));
                assert_eq!(post_switch["state"], "Disconnected");
                assert!(post_switch["stream_node_id"].is_null());

                // Same-origin primary switch changing stream_node_id also tears down stream_room.
                assert_eq!(
                    mumbo_voice_connect_stream_room(handle, stream_join.as_ptr()),
                    MUMBO_VOICE_OK
                );
                let same_url = CString::new("wss://node-c.example.com:7880").unwrap();
                let gen2 = mumbo_voice_switch_begin(
                    handle,
                    target_ch.as_ptr(),
                    target_room.as_ptr(),
                    same_url.as_ptr(),
                );
                let same_origin_new_stream = CString::new(
                    serde_json::json!({
                        "url": "wss://node-c.example.com:7880",
                        "token": "eyJhbGciOiJIUzI1NiJ9.nodec2.sig",
                        "channel_id": "ch-2",
                        "room_name": "mumbo-ch-2",
                        "identity": "alice",
                        "display_name": "Alice",
                        "voice_node_id": "node-c",
                        "stream_node_id": "node-d",
                        "stream_split": true,
                        "live_room_name": "mumbo-live-ch-2"
                    })
                    .to_string(),
                )
                .unwrap();
                assert_eq!(
                    mumbo_voice_switch_connect(handle, gen2, same_origin_new_stream.as_ptr()),
                    MUMBO_VOICE_OK
                );
                let post_same_origin = read_and_free(mumbo_voice_stream_room_status_json(handle));
                assert_eq!(post_same_origin["state"], "Disconnected");
                assert!(post_same_origin["stream_node_id"].is_null());
            }

            mumbo_voice_destroy(handle);
        }
    }

    #[test]
    fn ffi_audio_mix_null_utf8_json_validation_and_round_trip() {
        unsafe {
            // Null handle checks.
            let dummy = CString::new("{}").unwrap();
            assert_eq!(
                mumbo_voice_audio_mix_configure_json(ptr::null_mut(), dummy.as_ptr()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_audio_mix_event_json(ptr::null_mut(), dummy.as_ptr()),
                MUMBO_VOICE_ERR_NULL
            );
            assert!(mumbo_voice_audio_mix_poll_actions_json(ptr::null_mut()).is_null());
            assert!(mumbo_voice_audio_mix_status_json(ptr::null_mut()).is_null());

            let handle = mumbo_voice_create();
            assert!(!handle.is_null());

            // Null string pointer checks.
            assert_eq!(
                mumbo_voice_audio_mix_configure_json(handle, ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );
            assert_eq!(
                mumbo_voice_audio_mix_event_json(handle, ptr::null()),
                MUMBO_VOICE_ERR_NULL
            );

            // Invalid UTF-8 checks.
            let invalid_utf8: [u8; 3] = [0xFF, 0xFE, 0x00];
            assert_eq!(
                mumbo_voice_audio_mix_configure_json(handle, invalid_utf8.as_ptr().cast()),
                MUMBO_VOICE_ERR_UTF8
            );
            assert_eq!(
                mumbo_voice_audio_mix_event_json(handle, invalid_utf8.as_ptr().cast()),
                MUMBO_VOICE_ERR_UTF8
            );

            // Malformed JSON checks.
            let bad_json = CString::new("{not valid json").unwrap();
            assert_eq!(
                mumbo_voice_audio_mix_configure_json(handle, bad_json.as_ptr()),
                MUMBO_VOICE_ERR_JSON
            );
            assert_eq!(
                mumbo_voice_audio_mix_event_json(handle, bad_json.as_ptr()),
                MUMBO_VOICE_ERR_JSON
            );
            let bad_event = CString::new(r#"{"type":"nonexistent_event"}"#).unwrap();
            assert_eq!(
                mumbo_voice_audio_mix_event_json(handle, bad_event.as_ptr()),
                MUMBO_VOICE_ERR_JSON
            );

            // Invalid preference bounds / reserved key return MUMBO_VOICE_ERR_INVALID_ARG.
            let bad_vol_cfg = CString::new(
                r#"{"mode":"mixed","speakers":{"bob":{"volume":3.5,"muted":false,"split":true}}}"#,
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_audio_mix_configure_json(handle, bad_vol_cfg.as_ptr()),
                MUMBO_VOICE_ERR_INVALID_ARG
            );
            let reserved_key_ev = CString::new(
                r#"{"type":"hydrate_speaker_preferences","speakers":{"mumbo-mixer":{"volume":1.0,"muted":false,"split":true}}}"#,
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_audio_mix_event_json(handle, reserved_key_ev.as_ptr()),
                MUMBO_VOICE_ERR_INVALID_ARG
            );

            // `mumbo_voice_connect` rejects invalid `audio_mix_speakers` before connecting,
            // and rolls back pre-configured audio-mix state if connect fails.
            let bad_connect_mix = CString::new(
                serde_json::json!({
                    "url": "ws://127.0.0.1:7880",
                    "token": "eyJhbGciOiJIUzI1NiJ9.reject.sig",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "audio_mix": {
                        "mode": "mixed",
                        "reason": "default",
                        "mixer_identity": "mumbo-mixer",
                        "mix_track_name": "mumbo-mix:alice",
                        "sample_rate_hz": 48000,
                        "channels": 2
                    },
                    "audio_mix_speakers": {
                        "bob": { "volume": -0.5, "muted": false, "split": true }
                    }
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, bad_connect_mix.as_ptr()),
                MUMBO_VOICE_ERR_INVALID_ARG
            );

            let failing_connect_with_mix = CString::new(
                serde_json::json!({
                    "url": "",
                    "token": "eyJhbGciOiJIUzI1NiJ9.fail.sig",
                    "channel_id": "general",
                    "room_name": "",
                    "identity": "alice",
                    "audio_mix": {
                        "mode": "mixed",
                        "reason": "default",
                        "mixer_identity": "mumbo-mixer",
                        "mix_track_name": "mumbo-mix:alice",
                        "sample_rate_hz": 48000,
                        "channels": 2
                    },
                    "audio_mix_speakers": {
                        "bob": { "volume": 1.2, "muted": false, "split": true }
                    }
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, failing_connect_with_mix.as_ptr()),
                MUMBO_VOICE_ERR_TRANSPORT
            );
            // Pre-configured audio-mix state must be rolled back on connect failure.
            let post_fail_actions = read_and_free(mumbo_voice_audio_mix_poll_actions_json(handle));
            assert_eq!(post_fail_actions, serde_json::json!([]));
            let post_fail_status = read_and_free(mumbo_voice_audio_mix_status_json(handle));
            assert_eq!(post_fail_status["effective_mode"], "direct");

            // Optional embedded `audio_mix` on `mumbo_voice_connect` (mock backend offline test).
            #[cfg(not(feature = "livekit"))]
            {
                let secret_token = "eyJhbGciOiJIUzI1NiJ9.super_secret_payload.sig";
                let connect_json = CString::new(
                    serde_json::json!({
                        "url": "ws://127.0.0.1:7880",
                        "token": secret_token,
                        "channel_id": "general",
                        "room_name": "mumbo-general",
                        "identity": "alice",
                        "display_name": "Alice",
                        "audio_mix": {
                            "mode": "mixed",
                            "reason": "default",
                            "mixer_identity": "mumbo-mixer",
                            "mix_track_name": "mumbo-mix:alice",
                            "sample_rate_hz": 48000,
                            "channels": 2
                        }
                    })
                    .to_string(),
                )
                .unwrap();
                assert_eq!(
                    mumbo_voice_connect(handle, connect_json.as_ptr()),
                    MUMBO_VOICE_OK
                );
            }

            // Re-configure explicitly with persisted initial speaker preferences.
            let cfg_json = CString::new(
                serde_json::json!({
                    "mode": "mixed",
                    "reason": "default",
                    "mixer_identity": "mumbo-mixer",
                    "mix_track_name": "mumbo-mix:alice",
                    "sample_rate_hz": 48000,
                    "channels": 2,
                    "e2ee_active": false,
                    "own_identity": "alice",
                    "now_ms": 100,
                    "speakers": {
                        "bob": { "volume": 1.5, "muted": false, "split": true }
                    }
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_audio_mix_configure_json(handle, cfg_json.as_ptr()),
                MUMBO_VOICE_OK
            );

            // Poll actions -> drains PushPreferences and second poll returns empty array.
            let polled = read_and_free(mumbo_voice_audio_mix_poll_actions_json(handle));
            let arr = polled.as_array().expect("actions json array");
            assert_eq!(arr.len(), 1);
            assert_eq!(arr[0]["type"], "push_preferences");
            assert_eq!(arr[0]["mode"], "mixed");
            assert_eq!(arr[0]["speakers"]["bob"]["split"], true);

            let empty_poll = read_and_free(mumbo_voice_audio_mix_poll_actions_json(handle));
            assert_eq!(empty_poll, serde_json::json!([]));

            // Feed remote_participant_joined + set_mode + preferences_acked + hydrate_speaker_preferences.
            let join_ev = CString::new(
                r#"{"type":"remote_participant_joined","identity":"carol","now_ms":120}"#,
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_audio_mix_event_json(handle, join_ev.as_ptr()),
                MUMBO_VOICE_OK
            );
            let split_ev =
                CString::new(r#"{"type":"request_split","identity":"carol","now_ms":150}"#)
                    .unwrap();
            assert_eq!(
                mumbo_voice_audio_mix_event_json(handle, split_ev.as_ptr()),
                MUMBO_VOICE_OK
            );
            let split_actions = read_and_free(mumbo_voice_audio_mix_poll_actions_json(handle));
            let rev = split_actions[0]["revision"].as_u64().expect("revision");
            assert_eq!(split_actions[0]["type"], "push_preferences");

            let ack_ev = CString::new(
                serde_json::json!({
                    "type": "preferences_acked",
                    "applied_revision": rev,
                    "now_ms": 200
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_audio_mix_event_json(handle, ack_ev.as_ptr()),
                MUMBO_VOICE_OK
            );
            let ack_actions = read_and_free(mumbo_voice_audio_mix_poll_actions_json(handle));
            assert_eq!(ack_actions[0]["type"], "subscribe_direct");
            assert_eq!(ack_actions[0]["identity"], "carol");

            let set_mode_direct =
                CString::new(r#"{"type":"set_mode","mode":"direct","now_ms":300}"#).unwrap();
            assert_eq!(
                mumbo_voice_audio_mix_event_json(handle, set_mode_direct.as_ptr()),
                MUMBO_VOICE_OK
            );
            let direct_actions = read_and_free(mumbo_voice_audio_mix_poll_actions_json(handle));
            assert!(direct_actions
                .as_array()
                .unwrap()
                .iter()
                .any(|a| a["type"] == "unsubscribe_mix"));
            assert!(direct_actions
                .as_array()
                .unwrap()
                .iter()
                .any(|a| a["type"] == "push_preferences" && a["mode"] == "direct"));

            let hydrate_ev = CString::new(
                r#"{"type":"hydrate_speaker_preferences","speakers":{"dave":{"volume":0.9,"muted":false,"split":true}},"now_ms":350}"#,
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_audio_mix_event_json(handle, hydrate_ev.as_ptr()),
                MUMBO_VOICE_OK
            );

            // Status snapshot round-trips and never contains tokens or secrets.
            let status_ptr = mumbo_voice_audio_mix_status_json(handle);
            assert!(!status_ptr.is_null());
            let raw_status = CStr::from_ptr(status_ptr).to_str().unwrap().to_owned();
            mumbo_voice_free_string(status_ptr);
            assert!(!raw_status.contains("eyJhbGci"));
            assert!(!raw_status.contains("super_secret_payload"));
            let status: serde_json::Value = serde_json::from_str(&raw_status).unwrap();
            assert_eq!(status["requested_mode"], "direct");
            assert_eq!(status["effective_mode"], "direct");
            assert_eq!(status["reason"], "client_override");

            mumbo_voice_destroy(handle);
        }
    }

    #[test]
    fn ffi_audio_mix_exports_are_declared_in_c_header() {
        let header = include_str!("../include/mumbo_voice.h");
        let required_exports = [
            "mumbo_voice_audio_mix_configure_json",
            "mumbo_voice_audio_mix_event_json",
            "mumbo_voice_audio_mix_poll_actions_json",
            "mumbo_voice_audio_mix_status_json",
        ];
        for symbol in required_exports {
            assert!(
                header.contains(symbol),
                "expected C header include/mumbo_voice.h to declare {symbol}"
            );
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_audio_mix_e2ee_disconnect_then_non_e2ee_mixed_does_not_stay_locked() {
        unsafe {
            let handle = mumbo_voice_create();
            assert!(!handle.is_null());

            // 1. Install E2EE key and connect to an E2EE room.
            let passphrase = b"correct-horse-battery-staple";
            assert_eq!(
                mumbo_voice_set_e2ee_key(
                    handle,
                    ptr::null(),
                    0,
                    passphrase.as_ptr(),
                    passphrase.len(),
                    0,
                ),
                MUMBO_VOICE_OK
            );
            let e2ee_connect = CString::new(
                serde_json::json!({
                    "url": "ws://127.0.0.1:7880",
                    "token": "eyJhbGciOiJIUzI1NiJ9.e2ee.sig",
                    "channel_id": "secret",
                    "room_name": "mumbo-secret",
                    "identity": "alice",
                    "options": {
                        "muted": false,
                        "deafened": false,
                        "echo_cancellation": true,
                        "noise_suppression": true,
                        "auto_gain_control": true,
                        "e2ee_enabled": true,
                        "e2ee_mode": "sframe_shared_key",
                        "allow_screen_share": false,
                        "allow_video": false
                    },
                    "audio_mix": {
                        "mode": "mixed",
                        "reason": "default",
                        "mixer_identity": "mumbo-mixer",
                        "mix_track_name": "mumbo-mix:alice",
                        "sample_rate_hz": 48000,
                        "channels": 2
                    }
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, e2ee_connect.as_ptr()),
                MUMBO_VOICE_OK
            );
            let e2ee_status = read_and_free(mumbo_voice_audio_mix_status_json(handle));
            assert_eq!(e2ee_status["effective_mode"], "direct");
            assert_eq!(e2ee_status["reason"], "e2ee");

            // 2. Disconnect clears per-room E2EE options and keys.
            assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_OK);

            // 3. Connect to a non-E2EE Mixed room via embedded `audio_mix` -> must stay Mixed.
            let plain_connect = CString::new(
                serde_json::json!({
                    "url": "ws://127.0.0.1:7880",
                    "token": "eyJhbGciOiJIUzI1NiJ9.plain.sig",
                    "channel_id": "general",
                    "room_name": "mumbo-general",
                    "identity": "alice",
                    "audio_mix": {
                        "mode": "mixed",
                        "reason": "default",
                        "mixer_identity": "mumbo-mixer",
                        "mix_track_name": "mumbo-mix:alice",
                        "sample_rate_hz": 48000,
                        "channels": 2
                    }
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, plain_connect.as_ptr()),
                MUMBO_VOICE_OK
            );
            let plain_status = read_and_free(mumbo_voice_audio_mix_status_json(handle));
            assert_eq!(plain_status["effective_mode"], "mixed");
            assert_eq!(plain_status["reason"], "default");

            mumbo_voice_destroy(handle);
        }
    }

    #[cfg(not(feature = "livekit"))]
    #[test]
    fn ffi_audio_mix_invalid_speakers_preserves_active_e2ee_and_loopback_state() {
        unsafe {
            let handle = mumbo_voice_create();
            assert!(!handle.is_null());

            let passphrase = b"active-session-e2ee-key";
            assert_eq!(
                mumbo_voice_set_e2ee_key(
                    handle,
                    ptr::null(),
                    0,
                    passphrase.as_ptr(),
                    passphrase.len(),
                    0,
                ),
                MUMBO_VOICE_OK
            );
            let connect_json = CString::new(
                serde_json::json!({
                    "url": "ws://127.0.0.1:7880",
                    "token": "eyJhbGciOiJIUzI1NiJ9.active.sig",
                    "channel_id": "secret",
                    "room_name": "mumbo-secret",
                    "identity": "alice",
                    "options": {
                        "muted": false,
                        "deafened": false,
                        "echo_cancellation": true,
                        "noise_suppression": true,
                        "auto_gain_control": true,
                        "e2ee_enabled": true,
                        "e2ee_mode": "sframe_shared_key",
                        "allow_screen_share": false,
                        "allow_video": false
                    }
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, connect_json.as_ptr()),
                MUMBO_VOICE_OK
            );
            assert_eq!(mumbo_voice_set_loopback_local(handle, true), MUMBO_VOICE_OK);

            // Invalid `audio_mix_speakers` on `mumbo_voice_connect` must return
            // MUMBO_VOICE_ERR_INVALID_ARG without clearing E2EE keys or stopping loopback.
            let bad_connect = CString::new(
                serde_json::json!({
                    "url": "ws://127.0.0.1:7880",
                    "token": "eyJhbGciOiJIUzI1NiJ9.bad.sig",
                    "channel_id": "other",
                    "room_name": "mumbo-other",
                    "identity": "alice",
                    "audio_mix_speakers": {
                        "bob": { "volume": 9.0, "muted": false, "split": true }
                    }
                })
                .to_string(),
            )
            .unwrap();
            assert_eq!(
                mumbo_voice_connect(handle, bad_connect.as_ptr()),
                MUMBO_VOICE_ERR_INVALID_ARG
            );
            let snap_after_connect = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(snap_after_connect["e2ee"]["has_key"], true);
            assert_eq!(snap_after_connect["loopback_mode"], "local");

            // Same guarantee on `mumbo_voice_switch_connect` (even when targeting a new room).
            let ch = CString::new("other").unwrap();
            let room = CString::new("mumbo-other").unwrap();
            let url = CString::new("ws://127.0.0.1:7880").unwrap();
            let gen = mumbo_voice_switch_begin(handle, ch.as_ptr(), room.as_ptr(), url.as_ptr());
            assert!(gen >= 1);
            assert_eq!(
                mumbo_voice_switch_connect(handle, gen, bad_connect.as_ptr()),
                MUMBO_VOICE_ERR_INVALID_ARG
            );
            let snap_after_switch = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(snap_after_switch["e2ee"]["has_key"], true);
            assert_eq!(snap_after_switch["loopback_mode"], "local");

            mumbo_voice_destroy(handle);
        }
    }
}
