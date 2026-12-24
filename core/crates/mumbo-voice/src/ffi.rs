//! C ABI bindings for `mumbo-voice` consumed by desktop clients (e.g. WinUI 3
//! via P/Invoke in `MumboVoiceNative`).
//!
//! All functions check for null pointers and never unwind across the FFI
//! boundary.

use std::ffi::{c_char, CStr, CString};
use std::ptr;
use std::sync::Mutex;

use serde::{Deserialize, Serialize};

use crate::{
    AudioQoSStats, ParticipantState, VadConfig, VoiceConnectionState, VoiceJoinParams,
    VoiceMediaOptions,
};

#[cfg(not(feature = "livekit"))]
use crate::{MockVoiceTransport, VoiceTransport};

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

static VERSION_CSTR: &str = concat!(env!("CARGO_PKG_VERSION"), "\0");

#[derive(Debug, Deserialize)]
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
    options: Option<VoiceMediaOptions>,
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
    vad_config: VadConfig,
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
    transport: Box<dyn VoiceTransport>,
    transmitting: bool,
    ptt_active: bool,
    vad_config: VadConfig,
    active_room: Option<String>,
    active_channel_id: Option<String>,
    active_identity: Option<String>,
    last_error: Option<String>,
}

impl VoiceSession {
    #[cfg(not(feature = "livekit"))]
    fn new() -> Self {
        Self {
            backend: "mock",
            transport: Box::new(MockVoiceTransport::new()),
            transmitting: false,
            ptt_active: false,
            vad_config: VadConfig::default(),
            active_room: None,
            active_channel_id: None,
            active_identity: None,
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
            last_error: None,
        }
    }

    fn snapshot(&self) -> FfiStateSnapshot {
        let options = self.transport.media_options();
        #[cfg(feature = "livekit")]
        let transmitting = self.transport.is_transmitting();
        #[cfg(not(feature = "livekit"))]
        let transmitting = self.transmitting;

        FfiStateSnapshot {
            backend: self.backend,
            version: env!("CARGO_PKG_VERSION"),
            state: self.transport.state(),
            muted: options.muted,
            deafened: options.deafened,
            transmitting,
            ptt_active: self.ptt_active,
            vad_config: self.vad_config,
            room_name: self.active_room.clone(),
            channel_id: self.active_channel_id.clone(),
            identity: self.active_identity.clone(),
            participants: self.transport.participants(),
            qos: self.transport.qos_stats(),
            last_error: self.last_error.clone(),
        }
    }
}

/// Opaque handle owning a `mumbo-voice` transport session.
pub struct MumboVoiceHandle {
    session: Mutex<VoiceSession>,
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
        let handle = Box::new(MumboVoiceHandle {
            session: Mutex::new(VoiceSession::new(rt_handle)),
            _runtime: runtime,
        });
        Box::into_raw(handle)
    }

    #[cfg(not(feature = "livekit"))]
    {
        let handle = Box::new(MumboVoiceHandle {
            session: Mutex::new(VoiceSession::new()),
        });
        Box::into_raw(handle)
    }
}

/// Destroys a handle created by [`mumbo_voice_create`]. Safe to call with NULL.
///
/// # Safety
///
/// `handle` must be either NULL or a pointer previously returned by
/// [`mumbo_voice_create`] that has not yet been destroyed.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_destroy(handle: *mut MumboVoiceHandle) {
    if handle.is_null() {
        return;
    }
    // SAFETY: Caller guarantees `handle` came from `Box::into_raw` and is freed once.
    drop(unsafe { Box::from_raw(handle) });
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

    let req: FfiConnectRequest = match serde_json::from_str(raw) {
        Ok(req) => req,
        Err(err) => {
            session.last_error = Some(err.to_string());
            return MUMBO_VOICE_ERR_JSON;
        }
    };

    let room_name = req.room_name.clone();
    let channel_id = req.channel_id.clone();
    let identity = req.identity.clone();
    let params = VoiceJoinParams {
        url: req.url,
        token: req.token,
        channel_id: req.channel_id,
        room_name: req.room_name,
        identity: req.identity,
        display_name: req.display_name,
    };
    let options = req.options.unwrap_or_default();

    match session.transport.connect(params, options) {
        Ok(()) => {
            session.active_room = Some(room_name);
            session.active_channel_id = Some(channel_id);
            session.active_identity = Some(identity);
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
}

/// Disconnects the voice session. Returns `0` on success.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_disconnect(handle: *mut MumboVoiceHandle) -> i32 {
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
            session.transmitting = false;
            session.ptt_active = false;
            session.active_room = None;
            session.active_channel_id = None;
            session.active_identity = None;
            session.last_error = None;
            MUMBO_VOICE_OK
        }
        Err(err) => {
            session.last_error = Some(err.to_string());
            MUMBO_VOICE_ERR_TRANSPORT
        }
    }
}

/// Sets the local microphone mute state. Returns `0` on success.
///
/// # Safety
///
/// `handle` must be NULL or a valid handle from [`mumbo_voice_create`].
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_set_muted(handle: *mut MumboVoiceHandle, muted: bool) -> i32 {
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
        session.transmitting = transmitting && !options.muted && !options.deafened;
        session.last_error = None;
        MUMBO_VOICE_OK
    }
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
            let effective = active && !options.muted && !options.deafened;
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
}

/// Frees a string returned by [`mumbo_voice_state_json`]. Safe to call with NULL.
///
/// # Safety
///
/// `ptr` must be either NULL or a pointer previously returned by
/// [`mumbo_voice_state_json`] that has not yet been freed.
#[no_mangle]
pub unsafe extern "C" fn mumbo_voice_free_string(ptr: *mut c_char) {
    if ptr.is_null() {
        return;
    }
    // SAFETY: Caller guarantees `ptr` came from `CString::into_raw` and is freed once.
    drop(unsafe { CString::from_raw(ptr) });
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
            assert!(mumbo_voice_state_json(ptr::null_mut()).is_null());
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
    fn ffi_full_roundtrip_connect_media_transmit_and_disconnect() {
        let handle = mumbo_voice_create();
        assert!(!handle.is_null());

        unsafe {
            assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_ERR_TRANSPORT);
            assert_eq!(
                mumbo_voice_set_muted(handle, true),
                MUMBO_VOICE_ERR_TRANSPORT
            );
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
            assert_eq!(state["room_name"], "mumbo-general");
            assert_eq!(state["identity"], "alice");
            assert_eq!(state["version"], env!("CARGO_PKG_VERSION"));
            assert_eq!(state["backend"], "mock");

            // Muting clears transmitting.
            assert_eq!(mumbo_voice_set_muted(handle, true), MUMBO_VOICE_OK);
            let state = read_and_free(mumbo_voice_state_json(handle));
            assert_eq!(state["muted"], true);
            assert_eq!(state["transmitting"], false);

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
            assert!(state["room_name"].is_null());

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

            assert_eq!(mumbo_voice_disconnect(handle), MUMBO_VOICE_ERR_TRANSPORT);
            assert_eq!(
                mumbo_voice_set_muted(handle, true),
                MUMBO_VOICE_ERR_TRANSPORT
            );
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
}
