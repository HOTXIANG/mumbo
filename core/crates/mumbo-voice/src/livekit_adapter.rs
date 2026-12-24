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
use std::time::Duration;

use livekit::prelude::{
    AudioProcessingOptions, LocalAudioTrack, LocalTrack, LocalTrackPublication, Participant,
    PerformRpcData, PlatformAudio, RemoteAudioTrack, RemoteTrack, Room, RoomEvent, RoomOptions,
    TrackKind, TrackPublishOptions, TrackSource,
};
use livekit::webrtc::audio_stream::native::{NativeAudioStream, NativeAudioStreamOptions};
use serde::{Deserialize, Serialize};
use tokio::runtime::{Handle, Runtime};
use tokio::sync::{mpsc, watch};
use tokio::task::JoinHandle;
use tokio_stream::Stream;

use crate::{
    AudioQoSStats, AudioTransmitGate, ParticipantState, ReconnectPolicy, VadConfig,
    VoiceConnectionState, VoiceError, VoiceJoinParams, VoiceMediaOptions, VoiceTransport,
};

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
            auto_subscribe: true,
            dynacast: false,
            fast_switch_rpc_method: "mumbo.channel.switch".to_string(),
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

#[derive(Debug)]
struct SharedRoomState {
    reconnect_policy: ReconnectPolicy,
    reconnect_attempt: u32,
    state: VoiceConnectionState,
    active_join: Option<VoiceJoinParams>,
    options: VoiceMediaOptions,
    participants: Vec<ParticipantState>,
    qos: Option<AudioQoSStats>,
    transmitting: bool,
    input_gate: AudioTransmitGate,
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
            qos: None,
            transmitting: false,
            input_gate: AudioTransmitGate::new(VadConfig::default()),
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
            if self.options.muted {
                local.is_speaking = false;
                local.audio_level = 0.0;
            }
        }
    }

    fn apply_reconnecting(&mut self, attempt: u32, jitter_sample: f64) -> Option<Duration> {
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

    fn clear_session(&mut self) {
        self.reconnect_attempt = 0;
        self.state = VoiceConnectionState::Disconnected;
        self.active_join = None;
        self.participants.clear();
        self.qos = None;
        self.transmitting = false;
        self.input_gate.reset_session();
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
    cancel_tx: watch::Sender<bool>,
    task: JoinHandle<()>,
}

impl RemoteAudioEntry {
    fn stop(self, disable_track: bool) {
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
    inner: Mutex<RemoteAudioRegistryInner>,
}

impl RemoteAudioRegistry {
    fn new() -> Self {
        Self {
            deafened: Arc::new(AtomicBool::new(false)),
            track_enable_mu: Mutex::new(()),
            frames_processed: Arc::new(AtomicU64::new(0)),
            inner: Mutex::new(RemoteAudioRegistryInner {
                active: false,
                entries: HashMap::new(),
            }),
        }
    }

    fn reset_for_session(&self, deafened: bool) {
        let stale = {
            let _gate = self.track_enable_mu.lock().ok();
            self.deafened.store(deafened, Ordering::Release);
            let Ok(mut inner) = self.inner.lock() else {
                return;
            };
            inner.active = true;
            inner
                .entries
                .drain()
                .map(|(_, entry)| entry)
                .collect::<Vec<_>>()
        };
        for entry in stale {
            entry.stop(true);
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
        F: FnOnce(watch::Receiver<bool>, Arc<AtomicBool>, Arc<AtomicU64>) -> JoinHandle<()>,
    {
        let is_active = self.inner.lock().map(|inner| inner.active).unwrap_or(false);
        if !is_active {
            return false;
        }

        // Apply initial deafen state before attaching/spawning the playback task.
        if let Ok(_gate) = self.track_enable_mu.lock() {
            track.set_enabled(!self.deafened.load(Ordering::Acquire));
        }

        let (cancel_tx, cancel_rx) = watch::channel(false);
        let task = spawn_task(
            cancel_rx,
            Arc::clone(&self.deafened),
            Arc::clone(&self.frames_processed),
        );

        let entry = RemoteAudioEntry {
            participant_identity,
            track: Arc::clone(&track),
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
                track.set_enabled(!self.deafened.load(Ordering::Acquire));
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
        let removed = {
            let Ok(mut inner) = self.inner.lock() else {
                return 0;
            };
            let sids: Vec<String> = inner
                .entries
                .iter()
                .filter(|(_, entry)| entry.participant_identity == participant_identity)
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
        let removed = {
            let Ok(mut inner) = self.inner.lock() else {
                return 0;
            };
            if deactivate {
                inner.active = false;
            }
            inner
                .entries
                .drain()
                .map(|(_, entry)| entry)
                .collect::<Vec<_>>()
        };
        let count = removed.len();
        for entry in removed {
            entry.stop(true);
        }
        count
    }

    fn set_deafened(&self, deafened: bool) {
        let Ok(_gate) = self.track_enable_mu.lock() else {
            return;
        };
        self.deafened.store(deafened, Ordering::Release);
        let tracks: Vec<Arc<dyn RemoteAudioTrackControl>> = self
            .inner
            .lock()
            .map(|inner| {
                inner
                    .entries
                    .values()
                    .map(|e| Arc::clone(&e.track))
                    .collect()
            })
            .unwrap_or_default();
        for track in tracks {
            track.set_enabled(!deafened);
        }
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
    platform_audio: Arc<Mutex<Option<PlatformAudio>>>,
    local_audio_pub: Option<LocalTrackPublication>,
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
        Self {
            config,
            shared: Arc::new(Mutex::new(SharedRoomState::new(ReconnectPolicy::default()))),
            session_active: Arc::new(AtomicBool::new(false)),
            remote_audio: Arc::new(RemoteAudioRegistry::new()),
            runtime_handle: None,
            owned_runtime: None,
            room: None,
            event_task: None,
            platform_audio: Arc::new(Mutex::new(None)),
            local_audio_pub: None,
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
    pub fn gate_capture_frame_in_place(&self, samples: &mut [i16], delta_ms: f64) -> bool {
        let Ok(mut shared) = self.shared.lock() else {
            samples.fill(0);
            return false;
        };
        let (muted, deafened) = (shared.options.muted, shared.options.deafened);
        shared.input_gate.sync_flags(muted, deafened);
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
        options: VoiceMediaOptions,
    ) -> Result<(), VoiceError> {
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
        }
        self.config.validate()?;
        validate_join_params(&params)?;

        if let Ok(mut shared) = self.shared.lock() {
            shared.state = VoiceConnectionState::Connecting;
            shared.options = options.clone();
        }

        let mut room_options = RoomOptions::default();
        room_options.auto_subscribe = self.config.auto_subscribe;
        room_options.dynacast = self.config.dynacast;
        room_options.connect_timeout = Duration::from_millis(self.config.connect_timeout_ms);

        let (room, events) = match Room::connect(&params.url, &params.token, room_options).await {
            Ok(pair) => pair,
            Err(err) => {
                if let Ok(mut shared) = self.shared.lock() {
                    shared.state = VoiceConnectionState::Failed {
                        reason: err.to_string(),
                    };
                }
                return Err(VoiceError::Transport(err.to_string()));
            }
        };

        let room = Arc::new(room);

        let mut initial_remote_audio = Vec::new();

        // Seed participant roster and already-subscribed remote audio tracks
        // from the joined room snapshot.
        {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            shared.participants.clear();
            let local_p = room.local_participant();
            let local_id = if !params.identity.is_empty() {
                params.identity.clone()
            } else {
                local_p.identity().0
            };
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
                shared.upsert_participant(ParticipantState {
                    identity: remote_id.clone(),
                    display_name: remote.name(),
                    is_muted: false,
                    is_speaking: remote.is_speaking(),
                    is_deafened: false,
                    audio_level: remote.audio_level(),
                });
                for (sid, publication) in remote.track_publications() {
                    if let Some(RemoteTrack::Audio(audio_track)) = publication.track() {
                        initial_remote_audio.push((
                            sid.to_string(),
                            remote_id.clone(),
                            audio_track,
                        ));
                    }
                }
            }
            shared.options = options.clone();
            shared.input_gate.sync_options(&options);
            shared.active_join = Some(params);
            shared.qos = Some(AudioQoSStats::default());
            shared.reconnect_attempt = 0;
            shared.transmitting = false;
            shared.state = VoiceConnectionState::Connected;
        }

        self.session_active.store(true, Ordering::Release);
        self.remote_audio.reset_for_session(options.deafened);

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

        let shared_for_task = Arc::clone(&self.shared);
        let session_active_for_task = Arc::clone(&self.session_active);
        let platform_audio_for_task = Arc::clone(&self.platform_audio);
        let remote_audio_for_task = Arc::clone(&self.remote_audio);
        let event_task = tokio::spawn(run_room_event_loop(
            events,
            shared_for_task,
            session_active_for_task,
            platform_audio_for_task,
            remote_audio_for_task,
        ));

        self.room = Some(room);
        self.event_task = Some(event_task);
        Ok(())
    }

    /// Disconnects from the active LiveKit room and releases audio playback and
    /// microphone capture resources.
    pub async fn disconnect_async(&mut self) -> Result<(), VoiceError> {
        let is_disconnected = self
            .shared
            .lock()
            .map(|s| matches!(s.state, VoiceConnectionState::Disconnected))
            .unwrap_or(true);
        if is_disconnected && self.room.is_none() {
            return Err(VoiceError::NotConnected);
        }

        self.session_active.store(false, Ordering::Release);
        let _ = self.remote_audio.clear_all(true);

        // Stop recording and drop local audio resources before closing the room.
        take_and_stop_platform_audio(&self.platform_audio);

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

        if let Some(room) = self.room.take() {
            let _ = room.close().await;
        }

        if let Ok(mut shared) = self.shared.lock() {
            shared.clear_session();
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

        let effective = transmitting && !options.muted && !options.deafened;
        if effective {
            let room = self.room.clone().ok_or(VoiceError::NotConnected)?;
            self.ensure_microphone_published(&room, &options).await?;
            if let Some(pub_track) = &self.local_audio_pub {
                pub_track.unmute();
            }
            if let Some(audio) = clone_platform_audio(&self.platform_audio) {
                audio
                    .start_recording()
                    .map_err(|e| VoiceError::Transport(format!("start_recording failed: {e}")))?;
            }
        } else {
            if let Some(pub_track) = &self.local_audio_pub {
                pub_track.mute();
            }
            stop_platform_audio_recording(&self.platform_audio);
        }

        if let Ok(mut shared) = self.shared.lock() {
            shared.transmitting = effective;
        }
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
        let audio =
            get_or_init_platform_audio(&self.platform_audio, &self.session_active, Some(options))?;
        let _ = audio.configure_audio_processing(AudioProcessingOptions {
            echo_cancellation: options.echo_cancellation,
            noise_suppression: options.noise_suppression,
            auto_gain_control: options.auto_gain_control,
            prefer_hardware_processing: false,
        });

        let track = LocalAudioTrack::create_audio_track("microphone", audio.rtc_source());
        let publish_options = TrackPublishOptions {
            source: TrackSource::Microphone,
            ..TrackPublishOptions::default()
        };
        let pub_track = room
            .local_participant()
            .publish_track(LocalTrack::Audio(track), publish_options)
            .await
            .map_err(|e| VoiceError::Transport(format!("publish_track failed: {e}")))?;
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
        self.session_active.store(false, Ordering::Release);
        let _ = self.remote_audio.clear_all(true);
        take_and_stop_platform_audio(&self.platform_audio);
        if let Some(task) = self.event_task.take() {
            task.abort();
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

fn clone_platform_audio(slot: &Arc<Mutex<Option<PlatformAudio>>>) -> Option<PlatformAudio> {
    slot.lock().ok().and_then(|guard| guard.clone())
}

fn stop_platform_audio_recording(slot: &Arc<Mutex<Option<PlatformAudio>>>) {
    if let Some(audio) = clone_platform_audio(slot) {
        let _ = audio.stop_recording();
    }
}

fn take_and_stop_platform_audio(slot: &Arc<Mutex<Option<PlatformAudio>>>) {
    let taken = slot.lock().ok().and_then(|mut guard| guard.take());
    if let Some(audio) = taken {
        let _ = audio.stop_recording();
        drop(audio);
    }
}

fn get_or_init_platform_audio(
    slot: &Arc<Mutex<Option<PlatformAudio>>>,
    session_active: &AtomicBool,
    options: Option<&VoiceMediaOptions>,
) -> Result<PlatformAudio, VoiceError> {
    if !session_active.load(Ordering::Acquire) {
        return Err(VoiceError::NotConnected);
    }
    if let Some(existing) = clone_platform_audio(slot) {
        return Ok(existing);
    }

    let created = PlatformAudio::new()
        .map_err(|e| VoiceError::Transport(format!("PlatformAudio::new failed: {e}")))?;
    if let Some(opts) = options {
        let _ = created.configure_audio_processing(AudioProcessingOptions {
            echo_cancellation: opts.echo_cancellation,
            noise_suppression: opts.noise_suppression,
            auto_gain_control: opts.auto_gain_control,
            prefer_hardware_processing: false,
        });
    }

    let stored = match slot.lock() {
        Ok(mut guard) => {
            if !session_active.load(Ordering::Acquire) {
                None
            } else if let Some(existing) = guard.as_ref() {
                Some(existing.clone())
            } else {
                *guard = Some(created.clone());
                Some(created.clone())
            }
        }
        Err(_) => None,
    };

    match stored {
        Some(audio) => Ok(audio),
        None => {
            drop(created);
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
    let options = shared.lock().ok().map(|s| s.options.clone());
    if let Err(_err) = get_or_init_platform_audio(platform_audio, session_active, options.as_ref())
    {
        // Headless environments without audio hardware still keep track
        // subscription lifecycle and deafen gating intact.
    }

    let track_for_stream = audio_track.clone();
    let track_control: Arc<dyn RemoteAudioTrackControl> = Arc::new(audio_track);
    remote_audio.subscribe_track(
        track_sid,
        participant_identity,
        track_control,
        move |cancel_rx, deafened, frames_processed| {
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
            ))
        },
    );
}

async fn run_remote_audio_stream_task(
    mut stream: NativeAudioStream,
    mut cancel_rx: watch::Receiver<bool>,
    deafened: Arc<AtomicBool>,
    frames_processed: Arc<AtomicU64>,
) {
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
                let Some(_frame) = maybe_frame else {
                    break;
                };
                if deafened.load(Ordering::Acquire) {
                    continue;
                }
                frames_processed.fetch_add(1, Ordering::Relaxed);
            }
        }
    }
    stream.close();
}

async fn run_room_event_loop(
    mut events: mpsc::UnboundedReceiver<RoomEvent>,
    shared: Arc<Mutex<SharedRoomState>>,
    session_active: Arc<AtomicBool>,
    platform_audio: Arc<Mutex<Option<PlatformAudio>>>,
    remote_audio: Arc<RemoteAudioRegistry>,
) {
    while let Some(event) = events.recv().await {
        match event {
            RoomEvent::ParticipantConnected(participant) => {
                let Ok(mut state) = shared.lock() else {
                    break;
                };
                state.upsert_participant(ParticipantState {
                    identity: participant.identity().0,
                    display_name: participant.name(),
                    is_muted: false,
                    is_speaking: participant.is_speaking(),
                    is_deafened: false,
                    audio_level: participant.audio_level(),
                });
            }
            RoomEvent::ParticipantDisconnected(participant) => {
                let identity = participant.identity().0;
                {
                    let Ok(mut state) = shared.lock() else {
                        break;
                    };
                    state.remove_participant(&identity);
                }
                let _ = remote_audio.remove_participant_tracks(&identity);
            }
            RoomEvent::TrackSubscribed {
                track: RemoteTrack::Audio(audio_track),
                publication,
                participant,
            } => {
                subscribe_livekit_audio_track(
                    publication.sid().to_string(),
                    participant.identity().0,
                    audio_track,
                    &shared,
                    &session_active,
                    &platform_audio,
                    &remote_audio,
                );
            }
            RoomEvent::TrackUnsubscribed {
                track: RemoteTrack::Audio(_),
                publication,
                ..
            } => {
                let _ = remote_audio.unsubscribe_track(&publication.sid().to_string());
            }
            RoomEvent::ActiveSpeakersChanged { speakers } => {
                let Ok(mut state) = shared.lock() else {
                    break;
                };
                let speaker_ids: HashSet<String> =
                    speakers.iter().map(|s| s.identity().0).collect();
                for p in &mut state.participants {
                    if let Some(speaker) = speakers.iter().find(|s| s.identity().0 == p.identity) {
                        p.is_speaking = true;
                        p.audio_level = speaker.audio_level();
                    } else if !speaker_ids.contains(&p.identity) {
                        p.is_speaking = false;
                        p.audio_level = 0.0;
                    }
                }
            }
            RoomEvent::TrackMuted {
                participant,
                publication,
            } if publication.kind() == TrackKind::Audio => {
                let Ok(mut state) = shared.lock() else {
                    break;
                };
                let id = participant_identity(&participant);
                if let Some(p) = state.participants.iter_mut().find(|p| p.identity == id) {
                    p.is_muted = true;
                    p.is_speaking = false;
                    p.audio_level = 0.0;
                }
            }
            RoomEvent::TrackUnmuted {
                participant,
                publication,
            } if publication.kind() == TrackKind::Audio => {
                let Ok(mut state) = shared.lock() else {
                    break;
                };
                let id = participant_identity(&participant);
                if let Some(p) = state.participants.iter_mut().find(|p| p.identity == id) {
                    p.is_muted = false;
                }
            }
            RoomEvent::Reconnecting => {
                let Ok(mut state) = shared.lock() else {
                    break;
                };
                let attempt = state.reconnect_attempt;
                state.reconnect_attempt = state.reconnect_attempt.saturating_add(1);
                let _ = state.apply_reconnecting(attempt, 0.0);
            }
            RoomEvent::Reconnected => {
                let Ok(mut state) = shared.lock() else {
                    break;
                };
                state.reconnect_attempt = 0;
                state.state = VoiceConnectionState::Connected;
            }
            RoomEvent::Disconnected { .. } => {
                session_active.store(false, Ordering::Release);
                let _ = remote_audio.clear_all(true);
                take_and_stop_platform_audio(&platform_audio);
                if let Ok(mut state) = shared.lock() {
                    state.clear_session();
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

impl VoiceTransport for LiveKitVoiceAdapter {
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
        {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            if !matches!(shared.state, VoiceConnectionState::Connected) {
                return Err(VoiceError::NotConnected);
            }
            shared.options.muted = muted;
            shared.input_gate.set_muted(muted);
            if muted {
                shared.transmitting = false;
            }
            shared.sync_local_participant();
        }
        if let Some(pub_track) = &self.local_audio_pub {
            if muted {
                pub_track.mute();
            } else {
                pub_track.unmute();
            }
        }
        if muted {
            stop_platform_audio_recording(&self.platform_audio);
        }
        Ok(())
    }

    fn set_deafened(&mut self, deafened: bool) -> Result<(), VoiceError> {
        {
            let mut shared = self
                .shared
                .lock()
                .map_err(|_| VoiceError::Transport("state lock poisoned".to_string()))?;
            if !matches!(shared.state, VoiceConnectionState::Connected) {
                return Err(VoiceError::NotConnected);
            }
            shared.options.deafened = deafened;
            shared.input_gate.set_deafened(deafened);
            if deafened {
                shared.options.muted = true;
                shared.transmitting = false;
            }
            shared.sync_local_participant();
        }
        self.remote_audio.set_deafened(deafened);
        if deafened {
            if let Some(pub_track) = &self.local_audio_pub {
                pub_track.mute();
            }
            stop_platform_audio_recording(&self.platform_audio);
        }
        Ok(())
    }

    fn media_options(&self) -> VoiceMediaOptions {
        self.shared
            .lock()
            .map(|s| s.options.clone())
            .unwrap_or_default()
    }

    fn participants(&self) -> Vec<ParticipantState> {
        self.shared
            .lock()
            .map(|s| s.participants.clone())
            .unwrap_or_default()
    }

    fn qos_stats(&self) -> Option<AudioQoSStats> {
        self.shared.lock().ok().and_then(|s| s.qos.clone())
    }

    fn fast_switch_channel(&mut self, params: VoiceJoinParams) -> Result<(), VoiceError> {
        let handle = self.ensure_runtime_handle()?;
        handle.block_on(self.fast_switch_channel_async(params))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample_join(room: &str) -> VoiceJoinParams {
        VoiceJoinParams {
            url: "wss://livekit.example.com".to_string(),
            token: "lk-token".to_string(),
            channel_id: "general".to_string(),
            room_name: room.to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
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
    ) -> impl FnOnce(watch::Receiver<bool>, Arc<AtomicBool>, Arc<AtomicU64>) -> JoinHandle<()> {
        move |mut cancel_rx, deafened, frames_processed| {
            let guard = DropFlagGuard(dropped);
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
                            let Some(_sample) = frame else {
                                break;
                            };
                            if deafened.load(Ordering::Acquire) {
                                continue;
                            }
                            frames_processed.fetch_add(1, Ordering::Relaxed);
                        }
                    }
                }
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
}
