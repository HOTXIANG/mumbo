//! Stateful session coordinator for the Mumbo Linux client.
//!
//! Uses `mumbo_core::build_channel_tree` and `mumbo_core::flatten_channel_tree`
//! directly (zero FFI overhead) and delegates real-time media to a pluggable
//! [`VoiceTransport`].

use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use mumbo_core::channel_switch::parse_rfc3339_millis;
#[cfg(test)]
use mumbo_core::credentials::InMemoryCredentialStore;
use mumbo_core::credentials::{
    preferred_display_label_parts, preferred_handle_parts, CredentialStoreError,
    IdentityResolutionOutcome, ResolvedIdentityCache, ResolvedIdentitySummary,
    SecureCredentialStore, StoredAuthSession,
};
use mumbo_core::mcp::VoiceConnectionState;
use mumbo_core::vad::VadConfig;
use mumbo_core::{
    build_channel_tree, flatten_channel_tree, normalize_server_url, watermark_readers_by_message,
    AuthMeResponse, AuthRefreshRequest, AuthSessionRequest, AuthSessionResponse, Channel,
    ChannelNode, ChatMessage, CreateChannelRequest, FlatChannelEntry, JoinTokenRequest,
    JoinTokenResponse, MessageFormat, MessageReactionsUpdatedPayload, MessageScope,
    PresenceParticipant, PublicStatusResponse, ReactionSummary, ServerInfo, TypingTracker,
    TypingUpdatedEvent, TypingUpdatedPayload,
};
use mumbo_voice::{
    clamp_bitrate_bps, formatted_dbfs, AudioDeviceInfo, AudioDeviceList,
    DEFAULT_VAD_LOWER_THRESHOLD_DBFS, DEFAULT_VAD_UPPER_THRESHOLD_DBFS, DEFAULT_VOICE_BITRATE_BPS,
    SUPPORTED_BITRATE_TIERS_BPS,
};
use serde::{Deserialize, Serialize};

use crate::api::{
    channel_password_error, is_move_permission_denied, spawn_livekit_prewarm, ApiError,
    ChannelLiveResponse, ChannelPasswordError, ChannelReadCursorsResponse, ChannelReadSummary,
    ChannelsWithMetadata, CreateLoopbackSessionRequest, CreateWhipIngressResponse, DecodedSseEvent,
    DirectConversation, DirectMessageListResponse, DirectReadCursor, DirectReadCursorResponse,
    HttpTransport, LiveStream, LiveStreamPreset, MoveChannelParticipantRequest,
    MoveChannelParticipantResponse, MumboApiClient, PeerReadReceipt, ReadCursor, ReadCursorScope,
    RefreshJoinTokenRequest, ServerProbeError, DEFAULT_PROBE_TIMEOUT,
};
pub use crate::api::{
    is_e2ee_live_split_forbidden_error, is_stream_not_split_error, AudioMixPreferences,
    AudioMixPreferencesUpdate, AudioMixReason, AudioMixSyncState, ChannelCapabilities,
    ChannelNodeRouting, CreateChannelWithNodesRequest, DownlinkAudioMode, EffectivePermissions,
    JoinTokenNodeRouting, LiveStreamTokenResponse, LiveStreamTokenRole, MediaNode,
    MediaNodeCapability, MediaNodeHealthStatus, ServerCapabilities, SpeakerMixPreference,
    TokenAudioMixConfig, TokenServerTiming, UpdateChannelRequest,
};
use crate::attachments::{
    is_valid_attachment_id, AttachmentResponse, CompressedImage, MessageDto, MessageListResponse,
    PendingAttachmentItem, PendingAttachmentStatus, MAX_ATTACHMENTS_PER_MESSAGE,
};
use crate::auth::{
    access_token_needs_refresh, credential_save_failure_notice, is_refresh_auth_rejection,
    map_auth_error, normalized_username, resolve_peer_display_label, BookmarkAuthMode,
    SESSION_EXPIRED_REAUTH_NOTICE,
};
pub use crate::chat_presentation::{
    default_sender_pill_metrics, sender_pill_metrics, SenderPillMetrics,
};
use crate::chat_presentation::{is_message_mentioning_user, sort_direct_conversations};
use crate::hotkey::{
    probe_current_ptt_backend, GlobalHotkeyBinding, PttAction, PttBackend, PttHotkeyController,
    PttReleaseReason, PttSource,
};
use crate::message_alerts::{self, MessageAlert, MessageAlertContext, MessageAlertTarget};
use crate::read_receipts::{
    build_channel_reader_inspector_model, build_direct_reader_inspector_model,
    merge_reader_profile_metadata, normalize_optional_string, resolve_reader_display_name,
    ReaderInspectorModel, ReaderLocale, ReaderRowModel,
};
use crate::voice::{
    clamp_speaker_volume, is_hidden_mixer_participant, is_same_server_origin, mix_track_name_for,
    resolve_local_speaking, sanitize_switch_error, validate_speaker_identity, AudioMixAction,
    AudioMixEvent, AudioMixSessionConfig, AudioMixStatus, ChannelSwitchPhase, ChannelSwitchStatus,
    LocalSpeakingInputs, LoopbackState, ParticipantState, ServerLoopbackParams, TransmitMode,
    VoiceError, VoiceTransport, DEFAULT_AUDIO_MIX_CHANNELS, DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
    DEFAULT_MIXER_IDENTITY, MAX_SPEAKER_PREFERENCES,
};
pub use crate::voice::{
    ActiveAecMode, AudioRole, AudioRoleStatus, LiveScreenAudioTrackSnapshot, LiveTracksSnapshot,
    LiveVideoTrackOrigin, LiveVideoTrackSnapshot, LiveVideoTrackSource, LocalScreenShareSnapshot,
    ScreenAudioTrackSource, ScreenSharePreset, StreamRoomJoinParams, StreamRoomStatusSnapshot,
    VideoFrameMeta, MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS, SCREEN_AUDIO_VOLUME_BACKEND,
};

/// Top-level workspace page matching Apple's `MumboWorkspacePage`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum WorkspacePage {
    #[default]
    Channels,
    AudioMixer,
}

/// Unified Preferences window tabs matching Apple's `MumboPreferencesTab`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum PreferencesTab {
    #[default]
    General,
    Account,
    Audio,
    About,
}

/// Channel switch progress milestones matching Apple's `joinChannel` flow.
pub const SWITCH_PROGRESS_REQUESTED: f32 = 0.15;
pub const SWITCH_PROGRESS_TOKEN_RECEIVED: f32 = 0.28;
pub const SWITCH_PROGRESS_TRANSPORT_READY: f32 = 0.40;
pub const SWITCH_PROGRESS_CONNECTING: f32 = 0.50;
pub const SWITCH_PROGRESS_FINALIZING: f32 = 0.96;
/// Interval between timed milestones while the media handshake is opaque.
pub const SWITCH_PROGRESS_STEP_MS: u64 = 110;
/// Timed milestones; they stop at `0.93` and never claim completion.
pub const SWITCH_PROGRESS_CONNECT_STEPS: [f32; 10] =
    [0.57, 0.64, 0.70, 0.76, 0.81, 0.85, 0.88, 0.90, 0.92, 0.93];

/// Stage of an active channel switch, ordered by how far it has progressed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum SwitchStage {
    Requested,
    TokenReceived,
    TransportReady,
    ConnectingMedia,
}

impl SwitchStage {
    /// Progress to display `elapsed_ms` after entering this stage.
    pub fn progress(self, elapsed_ms: u64) -> f32 {
        match self {
            Self::Requested => SWITCH_PROGRESS_REQUESTED,
            Self::TokenReceived => SWITCH_PROGRESS_TOKEN_RECEIVED,
            Self::TransportReady => SWITCH_PROGRESS_TRANSPORT_READY,
            Self::ConnectingMedia => {
                let steps = (elapsed_ms / SWITCH_PROGRESS_STEP_MS) as usize;
                match steps.min(SWITCH_PROGRESS_CONNECT_STEPS.len()) {
                    0 => SWITCH_PROGRESS_CONNECTING,
                    n => SWITCH_PROGRESS_CONNECT_STEPS[n - 1],
                }
            }
        }
    }
}

/// Lock-free stage signal from the join worker to the UI thread.
///
/// The worker holds the session lock for the whole media handshake, so the UI
/// can't read progress from the session. Generation and stage share one atomic,
/// which keeps updates monotonic and drops those of superseded switches.
#[derive(Debug, Default)]
pub struct SwitchStageSignal(AtomicU64);

impl SwitchStageSignal {
    pub fn advance(&self, generation: u64, stage: SwitchStage) {
        self.0
            .fetch_max((generation << 2) | stage as u64, Ordering::Relaxed);
    }

    /// Stage reached by `generation`, or `Requested` when nothing was signalled.
    pub fn stage(&self, generation: u64) -> SwitchStage {
        let raw = self.0.load(Ordering::Relaxed);
        if raw >> 2 != generation {
            return SwitchStage::Requested;
        }
        match raw & 0b11 {
            0 => SwitchStage::Requested,
            1 => SwitchStage::TokenReceived,
            2 => SwitchStage::TransportReady,
            _ => SwitchStage::ConnectingMedia,
        }
    }
}

/// Rounds a clamped `[0.0, 1.0]` channel-switch progress fraction to an integer percent.
#[inline]
pub fn quantized_switch_progress_pct(progress: f32) -> u8 {
    (progress.clamp(0.0, 1.0) * 100.0).round() as u8
}

/// Returns `true` when two [`ChannelSwitchStatus`] values match on every UI-visible
/// field (ignoring sub-percent float noise and `updated_at_ms`).
pub fn switch_status_materially_equal(a: &ChannelSwitchStatus, b: &ChannelSwitchStatus) -> bool {
    a.phase == b.phase
        && a.switch_generation == b.switch_generation
        && a.target_channel_id == b.target_channel_id
        && a.target_room_name == b.target_room_name
        && a.warm_audio_retained == b.warm_audio_retained
        && a.same_server == b.same_server
        && a.error == b.error
        && quantized_switch_progress_pct(a.progress) == quantized_switch_progress_pct(b.progress)
}

/// Returns `true` when a switch-status delta only advances progress or phase
/// within the same active in-flight switch generation, target, and error state.
pub fn is_switch_progress_only_change(
    prev: &ChannelSwitchStatus,
    next: &ChannelSwitchStatus,
) -> bool {
    prev.phase.is_in_flight()
        && next.phase.is_in_flight()
        && prev.switch_generation == next.switch_generation
        && prev.target_channel_id == next.target_channel_id
        && prev.target_room_name == next.target_room_name
        && prev.warm_audio_retained == next.warm_audio_retained
        && prev.same_server == next.same_server
        && prev.error == next.error
        && (prev.phase != next.phase
            || quantized_switch_progress_pct(prev.progress)
                != quantized_switch_progress_pct(next.progress))
}

/// Deferral window for non-critical HTTP refreshes after channel join/switch.
/// Keeps the join frame free of competing network/snapshot churn while staying
/// responsive for unread badges, live counts, DM inbox, and secondary presence.
pub const POST_JOIN_DEFERRED_REFRESH_DELAY_MS: u64 = 280;

/// Generation-scoped guard captured when scheduling deferred post-join refreshes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DeferredPostJoinScope {
    pub switch_generation: u64,
    pub connection_epoch: u64,
    pub session_scope_generation: u64,
}

impl DeferredPostJoinScope {
    /// Returns `true` when all three generations still match the active session.
    pub fn matches(
        self,
        switch_generation: u64,
        connection_epoch: u64,
        session_scope_generation: u64,
    ) -> bool {
        self.switch_generation == switch_generation
            && self.connection_epoch == connection_epoch
            && self.session_scope_generation == session_scope_generation
    }
}

/// Kind of non-critical HTTP refresh deferred past the join/switch frame.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub enum DeferredPostJoinTask {
    LiveStreams { channel_id: String },
    ReadCursors { channel_id: String },
    DirectConversations,
    PresenceRefresh,
}

/// Pending generation-guarded post-join refresh batch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScheduledPostJoinBatch {
    pub scope: DeferredPostJoinScope,
    pub deadline_ms: u64,
    pub tasks: Vec<DeferredPostJoinTask>,
}

/// Pure headless scheduler/guard model for deferred post-join refreshes.
///
/// Enforces a single pending batch per active `(switch_generation,
/// connection_epoch, session_scope_generation)` so superseded switches and
/// disconnects cancel stale work deterministically.
#[derive(Debug, Clone, Default)]
pub struct DeferredPostJoinQueue {
    pending: Option<ScheduledPostJoinBatch>,
    next_cancel_epoch: u64,
}

impl DeferredPostJoinQueue {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn has_pending(&self) -> bool {
        self.pending.is_some()
    }

    pub fn pending_deadline_ms(&self) -> Option<u64> {
        self.pending.as_ref().map(|b| b.deadline_ms)
    }

    pub fn pending_scope(&self) -> Option<DeferredPostJoinScope> {
        self.pending.as_ref().map(|b| b.scope)
    }

    pub fn has_pending_task(
        &self,
        scope: DeferredPostJoinScope,
        task: &DeferredPostJoinTask,
    ) -> bool {
        self.pending
            .as_ref()
            .is_some_and(|b| b.scope == scope && b.tasks.contains(task))
    }

    /// Schedules (or replaces) the pending post-join refresh batch.
    ///
    /// Deduplicates identical tasks within the same batch and cancels any
    /// earlier batch if the scope changed. Returns `true` when the caller
    /// should arm/re-arm its timer handle.
    pub fn schedule(
        &mut self,
        scope: DeferredPostJoinScope,
        now_ms: u64,
        delay_ms: u64,
        tasks: Vec<DeferredPostJoinTask>,
    ) -> bool {
        if tasks.is_empty() {
            return false;
        }
        let mut deduped = Vec::with_capacity(tasks.len());
        for task in tasks {
            if !deduped.contains(&task) {
                deduped.push(task);
            }
        }
        if let Some(existing) = self.pending.as_mut() {
            if existing.scope == scope {
                for task in deduped {
                    if !existing.tasks.contains(&task) {
                        existing.tasks.push(task);
                    }
                }
                return false;
            }
        }
        self.next_cancel_epoch = self.next_cancel_epoch.wrapping_add(1).max(1);
        self.pending = Some(ScheduledPostJoinBatch {
            scope,
            deadline_ms: now_ms.saturating_add(delay_ms),
            tasks: deduped,
        });
        true
    }

    /// Cancels any pending batch unconditionally (e.g., on disconnect or supersede).
    /// Returns `true` if a pending batch was dropped.
    pub fn cancel_all(&mut self) -> bool {
        let had = self.pending.take().is_some();
        if had {
            self.next_cancel_epoch = self.next_cancel_epoch.wrapping_add(1).max(1);
        }
        had
    }

    /// Cancels the pending batch if its scope no longer matches `current_scope`.
    pub fn cancel_if_stale(&mut self, current_scope: DeferredPostJoinScope) -> bool {
        let stale = self
            .pending
            .as_ref()
            .is_some_and(|b| b.scope != current_scope);
        if stale {
            self.cancel_all()
        } else {
            false
        }
    }

    /// Releases ready tasks iff `now_ms >= deadline_ms` and `current_scope`
    /// still matches the scheduled batch. Stale batches are dropped and
    /// return an empty `Vec`.
    pub fn take_ready(
        &mut self,
        now_ms: u64,
        current_scope: DeferredPostJoinScope,
    ) -> Vec<DeferredPostJoinTask> {
        let Some(batch) = self.pending.as_ref() else {
            return Vec::new();
        };
        if batch.scope != current_scope {
            let _ = self.cancel_all();
            return Vec::new();
        }
        if now_ms < batch.deadline_ms {
            return Vec::new();
        }
        self.pending.take().map(|b| b.tasks).unwrap_or_default()
    }

    /// Returns `true` when an async response captured with `captured` may commit
    /// into `current_scope`.
    pub fn can_commit_response(
        captured: DeferredPostJoinScope,
        current_scope: DeferredPostJoinScope,
    ) -> bool {
        captured == current_scope
    }
}

/// Trailing debounce duration (ms) for server-side per-speaker volume and mute
/// synchronization in `Mixed` downlink audio mode (ADR-0009).
pub const AUDIO_MIX_PREF_DEBOUNCE_MS: u64 = 50;

/// Polling cadence (ms) for `GET /api/v1/channels/{id}/audio-mix/preferences`
/// while awaiting `applied_revision >= server_revision` from `mumbo-mixer`.
pub const AUDIO_MIX_ACK_POLL_INTERVAL_MS: u64 = 100;

/// Lead time (ms) prior to `expires_at` when active join tokens refresh.
pub const JOIN_TOKEN_REFRESH_LEAD_MS: i64 = 60_000;

/// Canonical track key prefix for per-remote-user local effects (`remoteUser:<identity>`).
pub const REMOTE_USER_TRACK_KEY_PREFIX: &str = "remoteUser:";

/// Builds the canonical per-remote-user effect track key `remoteUser:<identity>`.
pub fn remote_user_track_key(identity: &str) -> String {
    let trimmed = identity.trim();
    if let Some(rest) = trimmed.strip_prefix(REMOTE_USER_TRACK_KEY_PREFIX) {
        format!("{REMOTE_USER_TRACK_KEY_PREFIX}{rest}")
    } else {
        format!("{REMOTE_USER_TRACK_KEY_PREFIX}{trimmed}")
    }
}

/// Extracts the remote participant identity from a `remoteUser:<identity>` track key.
pub fn parse_remote_user_track_key(key: &str) -> Option<&str> {
    key.strip_prefix(REMOTE_USER_TRACK_KEY_PREFIX)
        .filter(|id| !id.is_empty())
}

/// Single local audio effect attached to a `remoteUser:<identity>` mixer track.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteUserEffect {
    pub id: String,
    pub name: String,
    pub enabled: bool,
}

/// Remote human participant track descriptor rendered in the standalone Audio Mixer
/// (`Remote Users` section, strictly excluding `mumbo-mixer` and the local user).
#[derive(Debug, Clone, PartialEq)]
pub struct RemoteMixerTrackState {
    pub track_key: String,
    pub identity: String,
    pub display_name: String,
    pub volume: f64,
    pub muted: bool,
    pub manual_split: bool,
    pub effects: Vec<RemoteUserEffect>,
    pub enabled_effect_count: usize,
    pub is_split: bool,
    pub is_pending: bool,
    pub scoped_error: Option<String>,
    pub is_speaking: bool,
}

/// Strictly redacted downlink audio-mix status snapshot surfaced in
/// [`SessionSnapshot`] and [`VoicePollTelemetry`]. Never contains tokens or URLs.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DownlinkAudioStatusSnapshot {
    pub requested_mode: DownlinkAudioMode,
    pub effective_mode: DownlinkAudioMode,
    pub reason: AudioMixReason,
    pub server_supports_audio_mix: bool,
    pub is_e2ee_channel: bool,
    pub is_mixer_healthy: bool,
    pub is_mode_switch_in_flight: bool,
    pub split_identities: BTreeSet<String>,
    pub pending_split_identities: BTreeSet<String>,
    pub failed_split_errors: BTreeMap<String, String>,
    pub mixed_track_count: usize,
    pub split_track_count: usize,
    pub direct_track_count: usize,
    pub total_active_audio_tracks: usize,
    pub sample_rate_hz: u32,
    pub channels: u8,
    pub applied_revision: u64,
    pub pending_revision: Option<u64>,
}

impl Default for DownlinkAudioStatusSnapshot {
    fn default() -> Self {
        Self {
            requested_mode: DownlinkAudioMode::Direct,
            effective_mode: DownlinkAudioMode::Direct,
            reason: AudioMixReason::Default,
            server_supports_audio_mix: false,
            is_e2ee_channel: false,
            is_mixer_healthy: true,
            is_mode_switch_in_flight: false,
            split_identities: BTreeSet::new(),
            pending_split_identities: BTreeSet::new(),
            failed_split_errors: BTreeMap::new(),
            mixed_track_count: 0,
            split_track_count: 0,
            direct_track_count: 0,
            total_active_audio_tracks: 0,
            sample_rate_hz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
            channels: DEFAULT_AUDIO_MIX_CHANNELS,
            applied_revision: 0,
            pending_revision: None,
        }
    }
}

/// Hard-unavailable reason for disabling downlink audio mode / split-out controls,
/// matching `MumboDownlinkAudioPickerState.DisabledReason` in
/// `docs/ui-reference/server-mixed-audio-splitout/README.md`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum DownlinkAudioPickerDisabledReason {
    E2ee,
    ServerUnsupported,
    MixerUnavailable,
}

impl DownlinkAudioPickerDisabledReason {
    pub const fn footnote(self) -> &'static str {
        match self {
            Self::E2ee => "End-to-end encrypted channels always use Direct Per-User audio.",
            Self::ServerUnsupported => "This server does not advertise server-side audio mixing.",
            Self::MixerUnavailable => {
                "Server mixer is currently unavailable. Falling back to Direct Per-User audio."
            }
        }
    }

    pub const fn icon_name(self) -> &'static str {
        match self {
            Self::E2ee => "channel-secure-symbolic",
            Self::ServerUnsupported | Self::MixerUnavailable => "dialog-warning-symbolic",
        }
    }

    pub const fn is_warning(self) -> bool {
        !matches!(self, Self::E2ee)
    }
}

/// Pure view-model for Preferences -> Audio -> `Downlink Audio Mode` picker.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DownlinkAudioPickerState {
    pub is_disabled: bool,
    pub disabled_reason: Option<DownlinkAudioPickerDisabledReason>,
    pub effective_selected_mode: DownlinkAudioMode,
    pub footnote: &'static str,
    pub is_mode_switch_in_flight: bool,
}

impl DownlinkAudioPickerState {
    /// Resolves picker disabled state, displayed mode, and footnote in strict
    /// priority order matching `docs/ui-reference/server-mixed-audio-splitout/README.md` §3.1.
    pub fn resolve(
        preferred_mode: DownlinkAudioMode,
        status: &DownlinkAudioStatusSnapshot,
        is_connected_to_server: bool,
        is_in_voice_channel: bool,
        server_supports_audio_mix: bool,
        is_e2ee_channel: bool,
    ) -> Self {
        if is_e2ee_channel || status.is_e2ee_channel || status.reason == AudioMixReason::E2ee {
            return Self {
                is_disabled: true,
                disabled_reason: Some(DownlinkAudioPickerDisabledReason::E2ee),
                effective_selected_mode: DownlinkAudioMode::Direct,
                footnote: DownlinkAudioPickerDisabledReason::E2ee.footnote(),
                is_mode_switch_in_flight: false,
            };
        }
        if is_connected_to_server && !server_supports_audio_mix && !status.server_supports_audio_mix
        {
            return Self {
                is_disabled: true,
                disabled_reason: Some(DownlinkAudioPickerDisabledReason::ServerUnsupported),
                effective_selected_mode: DownlinkAudioMode::Direct,
                footnote: DownlinkAudioPickerDisabledReason::ServerUnsupported.footnote(),
                is_mode_switch_in_flight: false,
            };
        }
        if is_in_voice_channel
            && (!status.is_mixer_healthy || status.reason == AudioMixReason::MixerUnavailable)
        {
            return Self {
                is_disabled: true,
                disabled_reason: Some(DownlinkAudioPickerDisabledReason::MixerUnavailable),
                effective_selected_mode: DownlinkAudioMode::Direct,
                footnote: DownlinkAudioPickerDisabledReason::MixerUnavailable.footnote(),
                is_mode_switch_in_flight: false,
            };
        }

        let footnote = match preferred_mode {
            DownlinkAudioMode::Mixed => {
                "Receives a single 48 kHz stereo server mix to reduce bandwidth and CPU. Per-user FX automatically splits that speaker out."
            }
            DownlinkAudioMode::Direct => {
                "Subscribes to each remote speaker independently. Switches live in-room without reconnecting."
            }
        };
        Self {
            is_disabled: false,
            disabled_reason: None,
            effective_selected_mode: preferred_mode,
            footnote,
            is_mode_switch_in_flight: status.is_mode_switch_in_flight,
        }
    }
}

/// Canonical route badge variant (`Server Mix` vs `Split Track · Local FX`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum AudioMixBadgeKind {
    ServerMix,
    SplitTrackLocalFx,
}

impl AudioMixBadgeKind {
    pub const fn label(self) -> &'static str {
        match self {
            Self::ServerMix => "Server Mix",
            Self::SplitTrackLocalFx => "Split Track · Local FX",
        }
    }

    pub const fn icon_name(self) -> &'static str {
        match self {
            Self::ServerMix => "audio-speakers-symbolic",
            Self::SplitTrackLocalFx => "multimedia-volume-control-symbolic",
        }
    }

    pub const fn a11y_value(self) -> &'static str {
        match self {
            Self::ServerMix => "Server mix",
            Self::SplitTrackLocalFx => "Split track, local effects",
        }
    }

    pub const fn is_accent(self) -> bool {
        matches!(self, Self::SplitTrackLocalFx)
    }
}

/// Interaction mode for per-user audio mix controls in Popover & Audio Mixer.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PerUserAudioMixInteractionMode {
    ActiveMixed {
        is_split: bool,
        is_manual_split: bool,
        is_auto_split_by_plugins: bool,
        is_pending: bool,
        scoped_error: Option<String>,
    },
    DirectClientOverride {
        persisted_manual_split: bool,
        has_enabled_plugins: bool,
        is_mode_switch_in_flight: bool,
    },
    Disabled {
        reason: DownlinkAudioPickerDisabledReason,
    },
}

/// Pure view-model for per-user `Server Mix` / `Split Track · Local FX` controls,
/// replicating `MumboPerUserAudioMixControlState` in
/// `docs/ui-reference/server-mixed-audio-splitout/README.md` §3.2.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PerUserAudioMixControlState {
    pub interaction_mode: PerUserAudioMixInteractionMode,
    pub badge_kind: AudioMixBadgeKind,
    pub is_pending: bool,
    pub toggle_button_title: &'static str,
    pub toggle_button_icon: &'static str,
    pub toggle_action_sets_manual_split_to: bool,
    pub is_toggle_disabled: bool,
    pub tooltip: Option<&'static str>,
    pub inline_note: Option<&'static str>,
    pub scoped_error_message: Option<String>,
    pub shows_quick_switch_to_mixed: bool,
    pub persisted_choice_is_independent: bool,
}

impl PerUserAudioMixControlState {
    #[allow(clippy::too_many_arguments)]
    pub fn resolve(
        participant_id: &str,
        status: &DownlinkAudioStatusSnapshot,
        user_preferred_mode: DownlinkAudioMode,
        is_connected_to_server: bool,
        is_in_voice_channel: bool,
        server_supports_audio_mix: bool,
        is_e2ee_channel: bool,
        is_manually_split: bool,
        has_enabled_plugins: bool,
    ) -> Self {
        if is_e2ee_channel || status.is_e2ee_channel || status.reason == AudioMixReason::E2ee {
            let reason = DownlinkAudioPickerDisabledReason::E2ee;
            return Self {
                interaction_mode: PerUserAudioMixInteractionMode::Disabled { reason },
                badge_kind: AudioMixBadgeKind::SplitTrackLocalFx,
                is_pending: false,
                toggle_button_title: "Split Track",
                toggle_button_icon: AudioMixBadgeKind::SplitTrackLocalFx.icon_name(),
                toggle_action_sets_manual_split_to: true,
                is_toggle_disabled: true,
                tooltip: Some(reason.footnote()),
                inline_note: Some(reason.footnote()),
                scoped_error_message: None,
                shows_quick_switch_to_mixed: false,
                persisted_choice_is_independent: is_manually_split || has_enabled_plugins,
            };
        }
        if is_connected_to_server && !server_supports_audio_mix && !status.server_supports_audio_mix
        {
            let reason = DownlinkAudioPickerDisabledReason::ServerUnsupported;
            return Self {
                interaction_mode: PerUserAudioMixInteractionMode::Disabled { reason },
                badge_kind: AudioMixBadgeKind::SplitTrackLocalFx,
                is_pending: false,
                toggle_button_title: "Split Track",
                toggle_button_icon: AudioMixBadgeKind::SplitTrackLocalFx.icon_name(),
                toggle_action_sets_manual_split_to: true,
                is_toggle_disabled: true,
                tooltip: Some(reason.footnote()),
                inline_note: Some(reason.footnote()),
                scoped_error_message: None,
                shows_quick_switch_to_mixed: false,
                persisted_choice_is_independent: is_manually_split || has_enabled_plugins,
            };
        }
        if !status.is_mixer_healthy || status.reason == AudioMixReason::MixerUnavailable {
            let reason = DownlinkAudioPickerDisabledReason::MixerUnavailable;
            return Self {
                interaction_mode: PerUserAudioMixInteractionMode::Disabled { reason },
                badge_kind: AudioMixBadgeKind::SplitTrackLocalFx,
                is_pending: false,
                toggle_button_title: "Split Track",
                toggle_button_icon: AudioMixBadgeKind::SplitTrackLocalFx.icon_name(),
                toggle_action_sets_manual_split_to: true,
                is_toggle_disabled: true,
                tooltip: Some(reason.footnote()),
                inline_note: Some(reason.footnote()),
                scoped_error_message: None,
                shows_quick_switch_to_mixed: false,
                persisted_choice_is_independent: is_manually_split || has_enabled_plugins,
            };
        }

        // Non-E2EE mixer-capable channel when user's default mode is Direct Per-User:
        // keep per-user persisted preference editable + show hint + one-click Switch to Server Mixed.
        if status.effective_mode == DownlinkAudioMode::Direct
            && (status.reason == AudioMixReason::ClientOverride
                || user_preferred_mode == DownlinkAudioMode::Direct)
        {
            let independent = is_manually_split || has_enabled_plugins;
            return Self {
                interaction_mode: PerUserAudioMixInteractionMode::DirectClientOverride {
                    persisted_manual_split: is_manually_split,
                    has_enabled_plugins,
                    is_mode_switch_in_flight: status.is_mode_switch_in_flight,
                },
                badge_kind: AudioMixBadgeKind::SplitTrackLocalFx,
                is_pending: status.is_mode_switch_in_flight,
                toggle_button_title: if is_manually_split {
                    "Return to Server Mix"
                } else {
                    "Split Track"
                },
                toggle_button_icon: if is_manually_split {
                    AudioMixBadgeKind::ServerMix.icon_name()
                } else {
                    AudioMixBadgeKind::SplitTrackLocalFx.icon_name()
                },
                toggle_action_sets_manual_split_to: !is_manually_split,
                is_toggle_disabled: false,
                tooltip: None,
                inline_note: Some(
                    "Your default mode is Direct Per-User (all tracks independent). Switch default to Server Mixed to mix non-split users.",
                ),
                scoped_error_message: None,
                shows_quick_switch_to_mixed: true,
                persisted_choice_is_independent: independent,
            };
        }

        // Active Mixed mode: live per-speaker split / re-fold controls.
        // When not currently in a voice channel, reflect persisted split/FX
        // state so pre-join Popover badges match what will hydrate on join.
        let is_split = if is_in_voice_channel {
            status.split_identities.contains(participant_id)
        } else {
            is_manually_split || has_enabled_plugins
        };
        let is_pending = status.pending_split_identities.contains(participant_id);
        let scoped_error = status.failed_split_errors.get(participant_id).cloned();
        let is_auto_split_by_plugins = has_enabled_plugins && !is_manually_split;
        let badge_kind = if is_split {
            AudioMixBadgeKind::SplitTrackLocalFx
        } else {
            AudioMixBadgeKind::ServerMix
        };

        let (button_title, button_icon, next_manual, toggle_disabled, tooltip, note) =
            if !is_split && scoped_error.is_some() && is_manually_split {
                (
                    "Split Track",
                    AudioMixBadgeKind::SplitTrackLocalFx.icon_name(),
                    true,
                    is_pending,
                    None,
                    has_enabled_plugins
                        .then_some("Track is in Server Mix — local effects apply once split out."),
                )
            } else if is_manually_split {
                (
                    "Return to Server Mix",
                    AudioMixBadgeKind::ServerMix.icon_name(),
                    false,
                    is_pending,
                    has_enabled_plugins
                        .then_some("Disable or remove local effects to return to Server Mix."),
                    has_enabled_plugins.then_some("Split from server mix to apply local effects"),
                )
            } else if is_auto_split_by_plugins {
                (
                    "Return to Server Mix",
                    AudioMixBadgeKind::ServerMix.icon_name(),
                    false,
                    true,
                    Some("Disable or remove local effects to return to Server Mix."),
                    Some(if is_split {
                        "Split from server mix to apply local effects"
                    } else {
                        "Track is in Server Mix — local effects apply once split out."
                    }),
                )
            } else if is_split {
                (
                    "Return to Server Mix",
                    AudioMixBadgeKind::ServerMix.icon_name(),
                    false,
                    is_pending,
                    None,
                    None,
                )
            } else {
                (
                    "Split Track",
                    AudioMixBadgeKind::SplitTrackLocalFx.icon_name(),
                    true,
                    is_pending,
                    None,
                    None,
                )
            };

        Self {
            interaction_mode: PerUserAudioMixInteractionMode::ActiveMixed {
                is_split,
                is_manual_split: is_manually_split,
                is_auto_split_by_plugins,
                is_pending,
                scoped_error: scoped_error.clone(),
            },
            badge_kind,
            is_pending,
            toggle_button_title: button_title,
            toggle_button_icon: button_icon,
            toggle_action_sets_manual_split_to: next_manual,
            is_toggle_disabled: toggle_disabled,
            tooltip,
            inline_note: note,
            scoped_error_message: scoped_error,
            shows_quick_switch_to_mixed: false,
            persisted_choice_is_independent: is_manually_split || has_enabled_plugins,
        }
    }
}

/// Formats the canonical Connection Stats primary downlink audio readout:
/// - `Mixed`: `"Mixed: 1 track (+N split)"`
/// - `Direct`: `"Direct: 1 track"` / `"Direct: M tracks"`
pub fn format_downlink_audio_stats_primary(status: &DownlinkAudioStatusSnapshot) -> String {
    match status.effective_mode {
        DownlinkAudioMode::Mixed => {
            let mixed_tracks = status.mixed_track_count.max(1);
            format!(
                "Mixed: {mixed_tracks} track (+{} split)",
                status.split_track_count
            )
        }
        DownlinkAudioMode::Direct => {
            if status.direct_track_count == 1 {
                "Direct: 1 track".to_string()
            } else {
                format!("Direct: {} tracks", status.direct_track_count)
            }
        }
    }
}

/// Formats the optional Connection Stats fallback reason line when in `Direct` mode.
pub fn format_downlink_audio_fallback_reason(
    status: &DownlinkAudioStatusSnapshot,
) -> Option<&'static str> {
    if status.effective_mode != DownlinkAudioMode::Direct {
        return None;
    }
    match status.reason {
        AudioMixReason::E2ee => Some("E2EE"),
        AudioMixReason::MixerUnavailable => Some("Mixer Unavailable"),
        AudioMixReason::ClientOverride => Some("Client Override"),
        AudioMixReason::Default | AudioMixReason::Unknown => None,
    }
}

/// Background HTTP work item emitted by [`MumboSessionState::take_due_audio_mix_network_work`].
/// `Debug` strictly redacts `join_token`.
#[derive(Clone)]
pub enum AudioMixNetworkWork {
    Put {
        session_gen: u64,
        epoch: u64,
        channel_id: String,
        local_revision: u64,
        mode: DownlinkAudioMode,
        speakers: BTreeMap<String, SpeakerMixPreference>,
        split_targets: BTreeSet<String>,
        is_mode_switch: bool,
        client: MumboApiClient,
        join_token: String,
    },
    GetAck {
        session_gen: u64,
        epoch: u64,
        channel_id: String,
        client: MumboApiClient,
        join_token: String,
    },
    Delete {
        session_gen: u64,
        epoch: u64,
        channel_id: String,
        client: MumboApiClient,
        join_token: String,
    },
}

impl fmt::Debug for AudioMixNetworkWork {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Put {
                session_gen,
                epoch,
                channel_id,
                local_revision,
                mode,
                speakers,
                split_targets,
                is_mode_switch,
                ..
            } => f
                .debug_struct("AudioMixNetworkWork::Put")
                .field("session_gen", session_gen)
                .field("epoch", epoch)
                .field("channel_id", channel_id)
                .field("local_revision", local_revision)
                .field("mode", mode)
                .field("speaker_count", &speakers.len())
                .field("split_targets", split_targets)
                .field("is_mode_switch", is_mode_switch)
                .field("join_token", &"[REDACTED]")
                .finish(),
            Self::GetAck {
                session_gen,
                epoch,
                channel_id,
                ..
            } => f
                .debug_struct("AudioMixNetworkWork::GetAck")
                .field("session_gen", session_gen)
                .field("epoch", epoch)
                .field("channel_id", channel_id)
                .field("join_token", &"[REDACTED]")
                .finish(),
            Self::Delete {
                session_gen,
                epoch,
                channel_id,
                ..
            } => f
                .debug_struct("AudioMixNetworkWork::Delete")
                .field("session_gen", session_gen)
                .field("epoch", epoch)
                .field("channel_id", channel_id)
                .field("join_token", &"[REDACTED]")
                .finish(),
        }
    }
}

impl AudioMixNetworkWork {
    /// Executes this audio-mix HTTP operation off-lock and returns a strictly
    /// redacted [`AudioMixNetworkOutcome`].
    pub fn execute(self) -> AudioMixNetworkOutcome {
        match self {
            Self::Put {
                session_gen,
                epoch,
                channel_id,
                local_revision,
                mode,
                speakers,
                split_targets,
                is_mode_switch,
                client,
                join_token,
            } => {
                let update = AudioMixPreferencesUpdate {
                    identity: None,
                    mode: Some(mode),
                    speakers: Some(speakers),
                };
                match client.put_audio_mix_preferences(&channel_id, &join_token, &update) {
                    Ok(prefs) => AudioMixNetworkOutcome::Put {
                        session_gen,
                        epoch,
                        local_revision,
                        split_targets,
                        is_mode_switch,
                        result: Ok(prefs),
                        http_status: Some(200),
                        error_code: None,
                    },
                    Err(err) => {
                        let (http_status, error_code) = match &err {
                            ApiError::Http { status, code, .. } => {
                                (Some(*status), Some(code.clone()))
                            }
                            _ => (None, None),
                        };
                        AudioMixNetworkOutcome::Put {
                            session_gen,
                            epoch,
                            local_revision,
                            split_targets,
                            is_mode_switch,
                            result: Err(sanitize_switch_error(&err.to_string())),
                            http_status,
                            error_code,
                        }
                    }
                }
            }
            Self::GetAck {
                session_gen,
                epoch,
                channel_id,
                client,
                join_token,
            } => match client.get_audio_mix_preferences(&channel_id, &join_token) {
                Ok(prefs) => AudioMixNetworkOutcome::GetAck {
                    session_gen,
                    epoch,
                    result: Ok(prefs),
                    http_status: Some(200),
                },
                Err(err) => {
                    let http_status = match &err {
                        ApiError::Http { status, .. } => Some(*status),
                        _ => None,
                    };
                    AudioMixNetworkOutcome::GetAck {
                        session_gen,
                        epoch,
                        result: Err(sanitize_switch_error(&err.to_string())),
                        http_status,
                    }
                }
            },
            Self::Delete {
                session_gen,
                epoch,
                channel_id,
                client,
                join_token,
            } => match client.delete_audio_mix_preferences(&channel_id, &join_token) {
                Ok(prefs) => AudioMixNetworkOutcome::Delete {
                    session_gen,
                    epoch,
                    result: Ok(prefs),
                    http_status: Some(200),
                },
                Err(err) => {
                    let http_status = match &err {
                        ApiError::Http { status, .. } => Some(*status),
                        _ => None,
                    };
                    AudioMixNetworkOutcome::Delete {
                        session_gen,
                        epoch,
                        result: Err(sanitize_switch_error(&err.to_string())),
                        http_status,
                    }
                }
            },
        }
    }
}

/// Sanitized outcome returned by [`AudioMixNetworkWork::execute`].
#[derive(Debug, Clone)]
pub enum AudioMixNetworkOutcome {
    Put {
        session_gen: u64,
        epoch: u64,
        local_revision: u64,
        split_targets: BTreeSet<String>,
        is_mode_switch: bool,
        result: Result<AudioMixPreferences, String>,
        http_status: Option<u16>,
        error_code: Option<String>,
    },
    GetAck {
        session_gen: u64,
        epoch: u64,
        result: Result<AudioMixPreferences, String>,
        http_status: Option<u16>,
    },
    Delete {
        session_gen: u64,
        epoch: u64,
        result: Result<AudioMixPreferences, String>,
        http_status: Option<u16>,
    },
}

/// Context for executing a pre-expiry `POST /api/v1/channels/{id}/token/refresh`
/// off-lock. Built dynamically at dispatch time so `preferred_audio_mix_mode`
/// ALWAYS reflects the user's latest preference (never frozen before sleeping).
#[derive(Clone)]
pub struct JoinTokenRefreshWork {
    pub epoch: u64,
    pub scope_gen: u64,
    pub channel_id: String,
    pub client: MumboApiClient,
    pub request: RefreshJoinTokenRequest,
    pub auth_bearer: Option<String>,
}

impl fmt::Debug for JoinTokenRefreshWork {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("JoinTokenRefreshWork")
            .field("epoch", &self.epoch)
            .field("scope_gen", &self.scope_gen)
            .field("channel_id", &self.channel_id)
            .field("request", &self.request)
            .field(
                "auth_bearer",
                &self.auth_bearer.as_ref().map(|_| "[REDACTED]"),
            )
            .finish()
    }
}

#[derive(Debug, Clone, PartialEq)]
struct PendingAudioMixPush {
    local_revision: u64,
    mode: DownlinkAudioMode,
    speakers: BTreeMap<String, SpeakerMixPreference>,
    split_targets: BTreeSet<String>,
    is_mode_switch: bool,
    due_at_ms: u64,
}

/// Track strip descriptor for the standalone Audio Mixer workspace page
/// matching `docs/ui-reference/audio-mixer-local-mic/README.md` and
/// `docs/ui-reference/server-mixed-audio-splitout/README.md`.
#[derive(Debug, Clone, PartialEq)]
pub struct MixerTrackState {
    pub id: &'static str,
    pub badge: &'static str,
    pub label: &'static str,
    pub route: &'static str,
    pub gain: f64,
    pub muted: bool,
    pub bypassed: bool,
    pub downlink_mode: DownlinkAudioMode,
    pub fallback_reason: AudioMixReason,
    pub split_speaker_count: usize,
    pub total_active_audio_tracks: usize,
}

/// Returns the default 4-track standalone mixer layout (`IN` / `MON` / `M1` / `M2`).
pub fn default_mixer_tracks() -> Vec<MixerTrackState> {
    vec![
        MixerTrackState {
            id: "in",
            badge: "IN",
            label: "Input Mic",
            route: "Mic → Gate",
            gain: 1.0,
            muted: false,
            bypassed: false,
            downlink_mode: DownlinkAudioMode::Direct,
            fallback_reason: AudioMixReason::Default,
            split_speaker_count: 0,
            total_active_audio_tracks: 0,
        },
        MixerTrackState {
            id: "mon",
            badge: "MON",
            label: "Local Monitor",
            route: "Zero Uplink",
            gain: 1.0,
            muted: false,
            bypassed: false,
            downlink_mode: DownlinkAudioMode::Direct,
            fallback_reason: AudioMixReason::Default,
            split_speaker_count: 0,
            total_active_audio_tracks: 0,
        },
        MixerTrackState {
            id: "m1",
            badge: "M1",
            label: "Master Bus 1",
            route: "Post-FX",
            gain: 1.0,
            muted: false,
            bypassed: false,
            downlink_mode: DownlinkAudioMode::Direct,
            fallback_reason: AudioMixReason::Default,
            split_speaker_count: 0,
            total_active_audio_tracks: 0,
        },
        MixerTrackState {
            id: "m2",
            badge: "M2",
            label: "Master Bus 2",
            route: "Aux Send",
            gain: 1.0,
            muted: false,
            bypassed: false,
            downlink_mode: DownlinkAudioMode::Direct,
            fallback_reason: AudioMixReason::Default,
            split_speaker_count: 0,
            total_active_audio_tracks: 0,
        },
    ]
}

/// Maximum number of recent server connections retained in the welcome view.
pub const MAX_RECENT_BOOKMARKS: usize = 10;
/// Minimum separation between VAD silence (lower) and speech (upper) thresholds.
pub const MIN_VAD_THRESHOLD_GAP: f32 = 0.05;
/// Magnetic snap radius around 100% (`1.0`) for per-user audio volume sliders.
pub const USER_VOLUME_SNAP_RADIUS: f64 = 0.025;
/// Upper bound (300%) for per-user local volume boost.
pub const USER_VOLUME_MAX: f64 = 3.0;
/// Maximum hold duration in milliseconds shown in the NeoMumble VAD slider.
pub const MAX_VAD_HOLD_MS: f64 = 300.0;
/// Default Linux Push-to-Talk shortcut (OS-level modifier adapted from macOS Cmd).
pub const DEFAULT_PTT_SHORTCUT: &str = "Ctrl+Space";
/// Stable sentinel ID representing the OS system default audio route.
pub const SYSTEM_DEFAULT_DEVICE_ID: &str = "__mumbo_system_default__";
/// Persistence scale marker for normalized VAD thresholds (`2` = log `[-60, 0] dBFS`).
pub const CURRENT_VAD_THRESHOLD_SCALE_VERSION: u32 = 2;

/// Returns `true` when `id` represents the System Default route (`None`, empty,
/// whitespace, or [`SYSTEM_DEFAULT_DEVICE_ID`]).
pub fn is_system_default_selection(id: Option<&str>) -> bool {
    match id {
        None => true,
        Some(raw) => {
            let trimmed = raw.trim();
            trimmed.is_empty() || trimmed == SYSTEM_DEFAULT_DEVICE_ID
        }
    }
}

/// Normalizes a stored/selected device ID against the currently enumerated device
/// list, falling back to `None` (System Default) when unset, sentinel, or unplugged.
pub fn resolve_selected_device_id(
    selected_id: Option<&str>,
    devices: &[AudioDeviceInfo],
) -> Option<String> {
    if is_system_default_selection(selected_id) {
        return None;
    }
    let id = selected_id?.trim();
    devices.iter().any(|d| d.id == id).then(|| id.to_string())
}

/// Returns the non-blank picker selection ID matching either a present hardware
/// device or [`SYSTEM_DEFAULT_DEVICE_ID`].
pub fn device_picker_selection(selected_id: Option<&str>, devices: &[AudioDeviceInfo]) -> String {
    resolve_selected_device_id(selected_id, devices)
        .unwrap_or_else(|| SYSTEM_DEFAULT_DEVICE_ID.to_string())
}

/// Display label for the first `"System Default"` picker item, including the
/// active OS default device name when available.
pub fn system_default_display_label(devices: &[AudioDeviceInfo]) -> String {
    let Some(default_dev) = devices.iter().find(|d| d.is_default) else {
        return "System Default".to_string();
    };
    let trimmed = default_dev.name.trim();
    let lower = trimmed.to_ascii_lowercase();
    if trimmed.is_empty() || lower == "default" || lower == "system default" {
        "System Default".to_string()
    } else {
        format!("System Default ({trimmed})")
    }
}

/// Formats a normalized `[0.0, 1.0]` audio level or VAD threshold as
/// `"-45 dBFS (25%)"` (or `"-∞ dBFS (0%)"` at floor when requested).
pub fn format_dbfs_percent_label(normalized: f32, show_infinity_at_floor: bool) -> String {
    let clamped = sanitize_unit(normalized);
    let pct = (clamped * 100.0).round() as u32;
    format!(
        "{} ({pct}%)",
        formatted_dbfs(clamped, show_infinity_at_floor)
    )
}

/// Returns a sorted, deduplicated list of selectable Opus bitrate tiers (bps)
/// preserving a custom clamped `current_bps` if present.
pub fn selectable_bitrate_tiers_bps(current_bps: u64) -> Vec<u64> {
    let mut tiers = SUPPORTED_BITRATE_TIERS_BPS.to_vec();
    tiers.push(clamp_bitrate_bps(current_bps));
    tiers.sort_unstable();
    tiers.dedup();
    tiers
}

/// Formats an Opus target bitrate tier for the Preferences picker.
pub fn format_bitrate_tier_label(bps: u64) -> String {
    let clamped = clamp_bitrate_bps(bps);
    let kbps = (clamped as f64 / 1_000.0).round() as u64;
    if clamped == DEFAULT_VOICE_BITRATE_BPS {
        format!("{kbps} kbps (Default)")
    } else {
        format!("{kbps} kbps")
    }
}

/// Appearance override matching the NeoMumble Preferences General screen.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum AppearanceMode {
    #[default]
    System,
    Light,
    Dark,
}

impl AppearanceMode {
    pub const fn as_label(self) -> &'static str {
        match self {
            Self::System => "System Default",
            Self::Light => "Light",
            Self::Dark => "Dark",
        }
    }

    pub const fn from_index(index: u32) -> Self {
        match index {
            1 => Self::Light,
            2 => Self::Dark,
            _ => Self::System,
        }
    }

    pub const fn to_index(self) -> u32 {
        match self {
            Self::System => 0,
            Self::Light => 1,
            Self::Dark => 2,
        }
    }
}

/// Detection strategy displayed in the NeoMumble Input / VAD settings view.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum VadDetectionMode {
    #[default]
    Amplitude,
    SignalToNoise,
}

impl VadDetectionMode {
    pub const fn as_label(self) -> &'static str {
        match self {
            Self::Amplitude => "Amplitude",
            Self::SignalToNoise => "Signal to Noise",
        }
    }

    pub const fn from_index(index: u32) -> Self {
        match index {
            1 => Self::SignalToNoise,
            _ => Self::Amplitude,
        }
    }

    pub const fn to_index(self) -> u32 {
        match self {
            Self::Amplitude => 0,
            Self::SignalToNoise => 1,
        }
    }
}

/// Persisted local audio/VAD/PTT preferences for the Linux client.
///
/// Cold-start invariant: constructing [`AudioSettings::default`] never opens
/// any microphone or playback device.
#[derive(Debug, Clone, PartialEq)]
pub struct AudioSettings {
    pub selected_input_id: Option<String>,
    pub selected_output_id: Option<String>,
    pub input_gain: f64,
    pub vad_detection_mode: VadDetectionMode,
    pub vad_config: VadConfig,
    pub vad_threshold_scale_version: u32,
    pub audio_bitrate_bps: u64,
    pub hi_res_audio: bool,
    pub auto_gain_control: bool,
    pub audio_role: AudioRole,
    pub preferred_downlink_audio_mode: DownlinkAudioMode,
    pub ptt_shortcut: String,
    pub appearance: AppearanceMode,
    pub close_to_tray: bool,
    pub notify_chat_mention: bool,
    /// Whether system notifications include the message text.
    pub show_message_text_in_alerts: bool,
}

impl Default for AudioSettings {
    fn default() -> Self {
        Self {
            selected_input_id: None,
            selected_output_id: None,
            input_gain: 1.0,
            vad_detection_mode: VadDetectionMode::Amplitude,
            // Logarithmic dBFS scale defaults: 0.25 = -45 dBFS, 0.50 = -30 dBFS.
            vad_config: VadConfig::new(
                DEFAULT_VAD_LOWER_THRESHOLD_DBFS,
                DEFAULT_VAD_UPPER_THRESHOLD_DBFS,
                100.0,
                VadConfig::DEFAULT_MIN_ATTACK_FRAMES,
            ),
            vad_threshold_scale_version: CURRENT_VAD_THRESHOLD_SCALE_VERSION,
            audio_bitrate_bps: DEFAULT_VOICE_BITRATE_BPS,
            hi_res_audio: false,
            auto_gain_control: true,
            audio_role: AudioRole::NonDuckingMedia,
            preferred_downlink_audio_mode: DownlinkAudioMode::Mixed,
            ptt_shortcut: DEFAULT_PTT_SHORTCUT.to_string(),
            appearance: AppearanceMode::System,
            close_to_tray: true,
            notify_chat_mention: true,
            show_message_text_in_alerts: true,
        }
    }
}

impl AudioSettings {
    /// Clamps and stores lower (silence) threshold while preserving at least
    /// [`MIN_VAD_THRESHOLD_GAP`] below upper (speech) threshold.
    pub fn set_vad_lower_threshold(&mut self, value: f32) {
        let upper = self.vad_config.upper_threshold;
        let max_lower = (upper - MIN_VAD_THRESHOLD_GAP).max(0.0);
        let lower = sanitize_unit(value).min(max_lower);
        self.vad_config = VadConfig::new(
            lower,
            upper,
            self.vad_config.hold_duration_ms,
            self.vad_config.min_attack_frames,
        );
        self.vad_threshold_scale_version = CURRENT_VAD_THRESHOLD_SCALE_VERSION;
    }

    /// Clamps and stores upper (speech) threshold while preserving at least
    /// [`MIN_VAD_THRESHOLD_GAP`] above lower (silence) threshold.
    pub fn set_vad_upper_threshold(&mut self, value: f32) {
        let lower = self.vad_config.lower_threshold;
        let min_upper = (lower + MIN_VAD_THRESHOLD_GAP).min(1.0);
        let upper = sanitize_unit(value).max(min_upper);
        self.vad_config = VadConfig::new(
            lower,
            upper,
            self.vad_config.hold_duration_ms,
            self.vad_config.min_attack_frames,
        );
        self.vad_threshold_scale_version = CURRENT_VAD_THRESHOLD_SCALE_VERSION;
    }

    /// Migrates legacy unversioned linear VAD thresholds to the logarithmic
    /// `[-60, 0] dBFS` defaults (`-45 dBFS` / `-30 dBFS`). Returns `true` when
    /// a migration occurred.
    pub fn migrate_vad_threshold_scale(&mut self) -> bool {
        if self.vad_threshold_scale_version >= CURRENT_VAD_THRESHOLD_SCALE_VERSION {
            return false;
        }
        self.vad_config = VadConfig::new(
            DEFAULT_VAD_LOWER_THRESHOLD_DBFS,
            DEFAULT_VAD_UPPER_THRESHOLD_DBFS,
            self.vad_config.hold_duration_ms,
            self.vad_config.min_attack_frames,
        );
        self.vad_threshold_scale_version = CURRENT_VAD_THRESHOLD_SCALE_VERSION;
        true
    }

    /// Clamps and stores the user-selected Opus target bitrate (bps).
    pub fn set_audio_bitrate_bps(&mut self, bps: u64) -> u64 {
        let clamped = clamp_bitrate_bps(bps);
        self.audio_bitrate_bps = clamped;
        clamped
    }

    /// Returns `true` when speech-only post-VAD AGC is bypassed by Hi-Res Audio.
    pub fn is_post_vad_agc_bypassed(&self) -> bool {
        self.hi_res_audio
    }

    /// Returns whether speech-only post-VAD AGC should actively run.
    pub fn effective_post_vad_agc(&self) -> bool {
        self.auto_gain_control && !self.hi_res_audio
    }

    /// Returns `true` when echo cancellation is bypassed by Hi-Res Audio.
    pub fn is_echo_cancellation_bypassed(&self) -> bool {
        self.hi_res_audio
    }

    /// Returns whether echo cancellation should actively run.
    ///
    /// Always returns `false` when `hi_res_audio` is enabled so the UI never
    /// misreports [`ActiveAecMode::SoftwareAec3`] during Hi-Res bypass.
    pub fn effective_echo_cancellation(&self) -> bool {
        !self.hi_res_audio
    }

    /// Clamps hold duration to `[0.0, MAX_VAD_HOLD_MS]`.
    pub fn set_vad_hold_ms(&mut self, hold_ms: f64) {
        let clamped = if hold_ms.is_finite() {
            hold_ms.clamp(0.0, MAX_VAD_HOLD_MS)
        } else {
            0.0
        };
        self.vad_config = VadConfig::new(
            self.vad_config.lower_threshold,
            self.vad_config.upper_threshold,
            clamped,
            self.vad_config.min_attack_frames,
        );
    }

    /// Clamps microphone input gain to `[0.0, 2.0]`.
    pub fn set_input_gain(&mut self, gain: f64) {
        self.input_gain = if gain.is_finite() {
            gain.clamp(0.0, 2.0)
        } else {
            1.0
        };
    }
}

fn filter_hidden_mixer_presence(
    participants: Vec<PresenceParticipant>,
) -> Vec<PresenceParticipant> {
    participants
        .into_iter()
        .filter(|p| !is_hidden_mixer_participant(&p.identity, DEFAULT_MIXER_IDENTITY))
        .collect()
}

fn sanitize_unit(value: f32) -> f32 {
    if value.is_finite() {
        value.clamp(0.0, 1.0)
    } else {
        0.0
    }
}

fn default_user_audio_volume() -> f64 {
    1.0
}

/// Per-user local/server-synced audio preference keyed by stable participant `identity`,
/// persisted per `(server_key, remote_user)` across channels and reconnects.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct UserAudioSetting {
    #[serde(default = "default_user_audio_volume")]
    pub volume: f64,
    #[serde(default)]
    pub muted: bool,
    #[serde(default)]
    pub manual_split: bool,
}

impl Default for UserAudioSetting {
    fn default() -> Self {
        Self {
            volume: 1.0,
            muted: false,
            manual_split: false,
        }
    }
}

impl UserAudioSetting {
    pub fn is_default(&self) -> bool {
        (self.volume - 1.0).abs() <= f64::EPSILON && !self.muted && !self.manual_split
    }
}

/// Clamps a user volume multiplier into `[0.0, 3.0]` and magnetically snaps
/// values within `±0.025` of `1.0` back to `1.0` (matching NeoMumble
/// `design-tokens.md` §5).
pub fn snap_user_volume(raw: f64) -> f64 {
    if !raw.is_finite() {
        return 1.0;
    }
    let clamped = raw.clamp(0.0, USER_VOLUME_MAX);
    if (clamped - 1.0).abs() <= USER_VOLUME_SNAP_RADIUS {
        1.0
    } else {
        clamped
    }
}

/// Formats a volume multiplier (e.g. `1.2`) as a compact percentage pill (`"120%"`).
pub fn format_volume_percent(volume: f64) -> String {
    format!("{}%", (snap_user_volume(volume) * 100.0).round() as u32)
}

/// Maps round-trip latency (ms) to a NeoMumble semantic CSS class.
///
/// Thresholds match `docs/ui-reference/neomumble/design-tokens.md` §3.2:
/// green `<= 125ms`, yellow `126..=250ms`, red `> 250ms`.
pub fn ping_quality_class(latency_ms: u64) -> &'static str {
    if latency_ms <= 125 {
        "ping-good"
    } else if latency_ms <= 250 {
        "ping-medium"
    } else {
        "ping-bad"
    }
}

/// Formats a channel/server occupancy badge and reports whether it is at capacity.
pub fn format_user_count(current: usize, max_users: i32) -> (String, bool) {
    if max_users > 0 {
        let is_full = current >= max_users as usize;
        (format!("{current}/{max_users}"), is_full)
    } else {
        (current.to_string(), false)
    }
}

/// Active 1:1 direct message peer selection. Redacts `identity` and `display_name`
/// in [`std::fmt::Debug`] so private DM peers never leak into diagnostics/logs.
#[derive(Clone, PartialEq, Eq)]
pub struct ActiveDirectTarget {
    pub identity: String,
    pub display_name: String,
}

impl std::fmt::Debug for ActiveDirectTarget {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ActiveDirectTarget")
            .field("identity", &"<redacted>")
            .field("display_name", &"<redacted>")
            .finish()
    }
}

/// Non-DM mention notification event drained by the UI layer for toasts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MentionNotificationEvent {
    pub channel_id: String,
    pub message_id: String,
    pub sender_display_name: String,
    pub is_mention_all: bool,
}

/// Channel or system chat message rendered in the workspace messages pane.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChannelMessage {
    pub id: u64,
    pub server_id: Option<String>,
    pub client_msg_id: Option<String>,
    pub seq: Option<u64>,
    pub channel_id: String,
    pub sender_identity: String,
    pub sender_display_name: String,
    pub body: String,
    pub timestamp_label: String,
    pub is_local: bool,
    pub is_system: bool,
    pub is_direct: bool,
    pub direct_peer: Option<String>,
    pub attachment_ids: Vec<String>,
    pub mention_identities: Vec<String>,
    pub mention_all: bool,
    pub reply_to_id: Option<String>,
    pub edited_at: Option<String>,
    pub deleted_at: Option<String>,
    pub reactions: Vec<ReactionSummary>,
}

/// Returns `true` when advancing a read cursor from `(current_id, current_seq)` to
/// `(candidate_id, candidate_seq)` is valid and non-regressing.
pub fn read_cursor_should_advance(
    current_id: Option<&str>,
    current_seq: Option<u64>,
    candidate_id: &str,
    candidate_seq: Option<u64>,
) -> bool {
    let cand_id = candidate_id.trim();
    if cand_id.is_empty() {
        return false;
    }
    let cur_id = current_id.map(str::trim).filter(|s| !s.is_empty());
    if cur_id.is_none() && current_seq.is_none() {
        return true;
    }
    if let (Some(c_seq), Some(cur_s)) = (candidate_seq, current_seq) {
        return c_seq > cur_s;
    }
    if candidate_seq.is_some() && current_seq.is_none() {
        return true;
    }
    if current_seq.is_some() && candidate_seq.is_none() {
        return false;
    }
    cur_id != Some(cand_id)
}

/// Returns `true` when `(current_id, current_seq)` and `(candidate_id, candidate_seq)`
/// represent the exact same cursor position (used for non-regressive metadata enrichment).
pub fn read_cursor_is_same_position(
    current_id: &str,
    current_seq: Option<u64>,
    candidate_id: &str,
    candidate_seq: Option<u64>,
) -> bool {
    let cur = current_id.trim();
    let cand = candidate_id.trim();
    if cand.is_empty() {
        return false;
    }
    match (current_seq, candidate_seq) {
        (Some(cs), Some(ns)) if cs > 0 => cs == ns,
        _ => cur == cand,
    }
}

/// Returns `true` when a read cursor `(cursor_id, cursor_seq)` covers `(message_id, message_seq)`.
pub fn read_cursor_covers_message(
    cursor_id: &str,
    cursor_seq: Option<u64>,
    message_id: &str,
    message_seq: Option<u64>,
) -> bool {
    let cur_id = cursor_id.trim();
    let msg_id = message_id.trim();
    if cur_id.is_empty() || msg_id.is_empty() {
        return false;
    }
    if cur_id == msg_id {
        return true;
    }
    if let (Some(c_seq), Some(m_seq)) = (cursor_seq, message_seq) {
        return c_seq >= m_seq;
    }
    false
}

/// Formats an ISO-8601 UTC timestamp string (e.g. `"2026-12-25T14:07:32Z"`) into
/// an `"HH:MM"` display clock label, falling back safely to current local clock.
fn format_message_timestamp_label(iso: &str) -> String {
    let trimmed = iso.trim();
    if let Some((_, time_part)) = trimmed.split_once('T') {
        if time_part.len() >= 5 {
            let hh = &time_part[0..2];
            let mm = &time_part[3..5];
            if time_part.as_bytes()[2] == b':'
                && hh.bytes().all(|b| b.is_ascii_digit())
                && mm.bytes().all(|b| b.is_ascii_digit())
            {
                return format!("{hh}:{mm}");
            }
        }
    }
    current_clock_label()
}

/// Normalizes a server base URL for scope comparisons (lowercase, no trailing slash).
pub fn normalize_server_key(base_url: &str) -> String {
    base_url.trim().trim_end_matches('/').to_ascii_lowercase()
}

/// Determines whether `current` should display a sender header above its bubble
/// (groups consecutive same-sender non-system messages within `< 15 min` matching
/// centered time separators).
pub fn should_show_message_header(
    previous: Option<&ChannelMessage>,
    current: &ChannelMessage,
) -> bool {
    !current.is_system && !crate::chat_presentation::is_same_bubble_group(previous, current)
}

/// 5-state system tray status matching `MUStatusBarController` in
/// `docs/ui-reference/neomumble/design-tokens.md` §3.2 & `screens-catalog.md` §11.
///
/// Precedence: `Deafened > Muted > Speaking > Idle > Disconnected`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrayVoiceStatus {
    Deafened,
    Muted,
    Speaking,
    Idle,
    Disconnected,
}

impl TrayVoiceStatus {
    /// Freedesktop symbolic icon name corresponding to the 5 NeoMumble states.
    pub const fn icon_name(self) -> &'static str {
        match self {
            Self::Deafened => "audio-volume-muted-symbolic",
            Self::Muted => "microphone-disabled-symbolic",
            Self::Speaking => "audio-input-microphone-symbolic",
            Self::Idle => "audio-headphones-symbolic",
            Self::Disconnected => "network-offline-symbolic",
        }
    }

    pub const fn status_label(self) -> &'static str {
        match self {
            Self::Deafened => "Deafened",
            Self::Muted => "Muted",
            Self::Speaking => "Speaking",
            Self::Idle => "Connected",
            Self::Disconnected => "Disconnected",
        }
    }

    pub const fn css_class(self) -> &'static str {
        match self {
            Self::Deafened => "tray-deafened",
            Self::Muted => "tray-muted",
            Self::Speaking => "tray-speaking",
            Self::Idle => "tray-idle",
            Self::Disconnected => "tray-disconnected",
        }
    }
}

fn effective_local_audio_flags_with_local_state(
    snapshot: &SessionSnapshot,
    local_participant_id: Option<&str>,
    local_participant_muted: bool,
    local_participant_deafened: bool,
) -> (bool, bool) {
    let local_id = snapshot
        .local_identity
        .as_deref()
        .map(str::trim)
        .filter(|id| !id.is_empty())
        .or_else(|| {
            local_participant_id
                .map(str::trim)
                .filter(|id| !id.is_empty())
        });
    let active_channel = snapshot
        .active_channel_id
        .as_deref()
        .map(str::trim)
        .filter(|id| !id.is_empty());
    let (server_muted, server_deafened) = if let Some(id) = local_id {
        let mut s_muted = false;
        let mut s_deafened = false;
        for p in &snapshot.presence {
            if p.identity.trim() != id {
                continue;
            }
            if let Some(ch_id) = active_channel {
                if !p.channel_id.trim().is_empty() && p.channel_id.trim() != ch_id {
                    continue;
                }
            }
            s_muted |= p.server_muted;
            s_deafened |= p.server_deafened;
        }
        (s_muted, s_deafened)
    } else {
        (false, false)
    };
    let effective_deafened = snapshot.is_deafened || local_participant_deafened || server_deafened;
    let effective_muted =
        snapshot.is_muted || local_participant_muted || server_muted || effective_deafened;
    (effective_muted, effective_deafened)
}

fn effective_local_audio_flags(snapshot: &SessionSnapshot) -> (bool, bool) {
    let local_p = snapshot.local_participants.iter().find(|p| p.is_local);
    effective_local_audio_flags_with_local_state(
        snapshot,
        local_p.map(|p| p.identity.as_str()),
        local_p.is_some_and(|p| p.is_muted),
        local_p.is_some_and(|p| p.is_deafened),
    )
}

/// Strictly resolves local participant speaking state from post-VAD /
/// post-PTT uplink flags via [`mumbo_voice::resolve_local_speaking`],
/// gated by local and server-enforced mute/deafen state.
/// Never triggers from pre-VAD raw mic preview level or lagged server events.
pub fn is_local_speaking(snapshot: &SessionSnapshot) -> bool {
    let connected = snapshot.is_connected
        && matches!(snapshot.voice_state, VoiceConnectionState::Connected { .. });
    let (effective_muted, effective_deafened) = effective_local_audio_flags(snapshot);
    let transport_local_speaking = snapshot
        .local_participants
        .iter()
        .find(|p| p.is_local)
        .is_some_and(|p| p.is_speaking);
    resolve_local_speaking(LocalSpeakingInputs {
        connected,
        is_muted: effective_muted,
        is_deafened: effective_deafened,
        transmitting: snapshot.is_transmitting,
        loopback_active: snapshot.loopback.mode.is_active() || snapshot.loopback.uplink_paused,
        transmit_mode: snapshot.transmit_mode.to_voice_mode(),
        ptt_active: snapshot.ptt_active,
        processor_active: snapshot.local_processor_active,
        gate_open: snapshot.local_gate_open && transport_local_speaking,
    })
}

/// Computes the 5-state tray icon status from the current session snapshot.
/// Precedence: `!is_connected -> Disconnected`, otherwise
/// `Deafened > Muted > Speaking > Idle` (including `server_deafened` / `server_muted`).
pub fn derive_tray_status(snapshot: &SessionSnapshot) -> TrayVoiceStatus {
    if !snapshot.is_connected {
        return TrayVoiceStatus::Disconnected;
    }
    let (effective_muted, effective_deafened) = effective_local_audio_flags(snapshot);
    if effective_deafened {
        return TrayVoiceStatus::Deafened;
    }
    if effective_muted {
        return TrayVoiceStatus::Muted;
    }
    if is_local_speaking(snapshot) {
        return TrayVoiceStatus::Speaking;
    }
    TrayVoiceStatus::Idle
}

/// Lightweight tray status derivation for `VoicePollDelta::SpeakingOnly` ticks,
/// avoiding a full `SessionSnapshot` clone while preserving local + server
/// mute/deafen precedence.
pub fn derive_tray_status_from_speaking(
    snapshot: &SessionSnapshot,
    local_speaking: bool,
    participants: &[ParticipantSpeakingState],
) -> TrayVoiceStatus {
    if !snapshot.is_connected {
        return TrayVoiceStatus::Disconnected;
    }
    let local_p = participants.iter().find(|p| p.is_local);
    let (effective_muted, effective_deafened) = effective_local_audio_flags_with_local_state(
        snapshot,
        local_p.map(|p| p.identity.as_str()),
        local_p.is_some_and(|p| p.is_muted),
        local_p.is_some_and(|p| p.is_deafened),
    );
    if effective_deafened {
        return TrayVoiceStatus::Deafened;
    }
    if effective_muted {
        return TrayVoiceStatus::Muted;
    }
    let voice_connected = matches!(snapshot.voice_state, VoiceConnectionState::Connected { .. });
    if voice_connected
        && local_speaking
        && !snapshot.loopback.mode.is_active()
        && !snapshot.loopback.uplink_paused
    {
        return TrayVoiceStatus::Speaking;
    }
    TrayVoiceStatus::Idle
}

/// Formats the StatusNotifierItem tooltip matching `derive_tray_menu_state`.
pub fn format_tray_tooltip(server_name: Option<&str>, status: TrayVoiceStatus) -> String {
    if let Some(name) = server_name {
        format!("Mumbo — {} ({})", name, status.status_label())
    } else {
        format!("Mumbo — {}", status.status_label())
    }
}

/// Returns `true` when `current` already matches `format_tray_tooltip(server_name, status)`
/// without allocating a temporary `String`.
pub fn tray_tooltip_matches(
    current: &str,
    server_name: Option<&str>,
    status: TrayVoiceStatus,
) -> bool {
    let Some(rest) = current.strip_prefix("Mumbo — ") else {
        return false;
    };
    let label = status.status_label();
    match server_name {
        Some(name) => {
            rest.strip_prefix(name)
                .and_then(|s| s.strip_prefix(" ("))
                .and_then(|s| s.strip_suffix(')'))
                == Some(label)
        }
        None => rest == label,
    }
}

/// Derived state for the StatusNotifierItem tray tooltip and context menu.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrayMenuState {
    pub status: TrayVoiceStatus,
    pub show_window_label: &'static str,
    pub show_audio_controls: bool,
    pub is_muted: bool,
    pub is_deafened: bool,
    pub can_disconnect: bool,
    pub tooltip: String,
}

/// Builds the tray menu/tooltip state from `snapshot` and current window visibility.
pub fn derive_tray_menu_state(snapshot: &SessionSnapshot, window_visible: bool) -> TrayMenuState {
    let status = derive_tray_status(snapshot);
    let (is_muted, is_deafened) = effective_local_audio_flags(snapshot);
    let tooltip = format_tray_tooltip(
        snapshot.server_info.as_ref().map(|info| info.name.as_str()),
        status,
    );
    TrayMenuState {
        status,
        show_window_label: if window_visible {
            "Hide Mumbo"
        } else {
            "Show Mumbo"
        },
        show_audio_controls: snapshot.is_connected,
        is_muted,
        is_deafened,
        can_disconnect: snapshot.is_connected,
        tooltip,
    }
}

/// Pure sidebar display and interaction classification derived from ACL state
/// and tree structure (aligned with `docs/ui-reference/channel-tree-categories/README.md`).
/// No separate server-side category/folder entity is required.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChannelPresentationKind {
    /// Enterable channel without a password (`enter != false && !has_password`).
    Channel,
    /// Enterable channel requiring a password (`enter != false && has_password`).
    PasswordChannel,
    /// Non-enterable parent node (`enter == false && has_children`), styled as a category/folder.
    CategoryFolder,
    /// Non-enterable leaf node (`enter == false && !has_children`), styled as restricted.
    RestrictedChannel,
}

impl ChannelPresentationKind {
    /// Whether the caller is permitted to join this node.
    pub const fn is_enterable(self) -> bool {
        matches!(self, Self::Channel | Self::PasswordChannel)
    }

    /// Whether this node represents a structural folder/category grouping.
    pub const fn is_category_folder(self) -> bool {
        matches!(self, Self::CategoryFolder)
    }

    /// Whether the context menu should expose the Join/Rejoin action.
    pub const fn shows_join_action(self) -> bool {
        self.is_enterable()
    }

    /// Compact tag included in incremental channel-tree cache keys.
    pub const fn cache_tag(self) -> &'static str {
        match self {
            Self::Channel => "ch",
            Self::PasswordChannel => "pw",
            Self::CategoryFolder => "cat",
            Self::RestrictedChannel => "res",
        }
    }

    pub const fn accessibility_label(self) -> &'static str {
        match self {
            Self::Channel => "Channel",
            Self::PasswordChannel => "Password-protected channel",
            Self::CategoryFolder => "Category folder",
            Self::RestrictedChannel => "Restricted channel",
        }
    }
}

/// Tap outcome emitted by a sidebar channel row after presentation-kind gating.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChannelRowTapAction {
    Select,
    SelectAndJoin,
    ToggleCollapse,
}

/// Canonical GTK4 visual and interaction tokens for sidebar channel rows across
/// all 4 presentation kinds (zero per-row blur/GL shaders).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ChannelRowPresentation {
    pub kind: ChannelPresentationKind,
    pub leading_icon_name: &'static str,
    pub leading_icon_pixel_size: i32,
    pub row_css_class: &'static str,
    pub uses_flat_surface_when_unselected: bool,
    pub shows_trailing_password_badge: bool,
    pub shows_join_menu_action: bool,
    pub resting_opacity: f64,
    pub top_margin_px: i32,
    pub leading_icon_a11y_label: &'static str,
}

impl ChannelRowPresentation {
    /// Resolves GTK4 presentation tokens matching `docs/ui-reference/channel-tree-categories/README.md`.
    pub const fn resolve(
        kind: ChannelPresentationKind,
        is_active: bool,
        is_collapsed: bool,
    ) -> Self {
        match kind {
            ChannelPresentationKind::Channel => Self {
                kind,
                leading_icon_name: if is_active {
                    "audio-speakers-symbolic"
                } else {
                    "view-list-bullet-symbolic"
                },
                leading_icon_pixel_size: 16,
                row_css_class: "mumbo-channel-row-open",
                uses_flat_surface_when_unselected: false,
                shows_trailing_password_badge: false,
                shows_join_menu_action: true,
                resting_opacity: 1.0,
                top_margin_px: 0,
                leading_icon_a11y_label: "Channel",
            },
            ChannelPresentationKind::PasswordChannel => Self {
                kind,
                leading_icon_name: if is_active {
                    "audio-speakers-symbolic"
                } else {
                    "view-list-bullet-symbolic"
                },
                leading_icon_pixel_size: 16,
                row_css_class: "mumbo-channel-row-password",
                uses_flat_surface_when_unselected: false,
                shows_trailing_password_badge: true,
                shows_join_menu_action: true,
                resting_opacity: 1.0,
                top_margin_px: 0,
                leading_icon_a11y_label: "Password-protected channel",
            },
            ChannelPresentationKind::CategoryFolder => Self {
                kind,
                leading_icon_name: if is_collapsed {
                    "folder-symbolic"
                } else {
                    "folder-open-symbolic"
                },
                leading_icon_pixel_size: 15,
                row_css_class: "mumbo-channel-row-category",
                uses_flat_surface_when_unselected: true,
                shows_trailing_password_badge: false,
                shows_join_menu_action: false,
                resting_opacity: 1.0,
                top_margin_px: 2,
                leading_icon_a11y_label: "Category folder",
            },
            ChannelPresentationKind::RestrictedChannel => Self {
                kind,
                leading_icon_name: "action-unavailable-symbolic",
                leading_icon_pixel_size: 15,
                row_css_class: "mumbo-channel-row-restricted",
                uses_flat_surface_when_unselected: true,
                shows_trailing_password_badge: false,
                shows_join_menu_action: false,
                resting_opacity: 0.78,
                top_margin_px: 0,
                leading_icon_a11y_label: "Restricted channel",
            },
        }
    }
}

/// Returns whether the caller can enter `channel`.
/// Missing permissions (`my_permissions == None`) are treated as enterable to prevent false lockouts.
pub fn channel_is_enterable(channel: &Channel) -> bool {
    !matches!(channel.my_permissions.as_ref(), Some(perms) if !perms.enter)
}

/// Derives the 4-state sidebar presentation kind for `channel`.
/// `restricted` (`enter == false`) strictly takes precedence over `has_password`.
pub fn channel_presentation_kind(channel: &Channel, has_children: bool) -> ChannelPresentationKind {
    if !channel_is_enterable(channel) {
        if has_children {
            ChannelPresentationKind::CategoryFolder
        } else {
            ChannelPresentationKind::RestrictedChannel
        }
    } else if channel.has_password {
        ChannelPresentationKind::PasswordChannel
    } else {
        ChannelPresentationKind::Channel
    }
}

/// Resolves single-click vs. double-click interaction for a channel tree row.
pub const fn resolve_channel_row_tap(
    kind: ChannelPresentationKind,
    is_double_click: bool,
) -> ChannelRowTapAction {
    match kind {
        ChannelPresentationKind::CategoryFolder => ChannelRowTapAction::ToggleCollapse,
        ChannelPresentationKind::RestrictedChannel => ChannelRowTapAction::Select,
        ChannelPresentationKind::Channel | ChannelPresentationKind::PasswordChannel => {
            if is_double_click {
                ChannelRowTapAction::SelectAndJoin
            } else {
                ChannelRowTapAction::Select
            }
        }
    }
}

/// Returns whether `flat_channels[index]` has at least one child in DFS pre-order.
pub fn channel_has_children(flat_channels: &[FlatChannelEntry], index: usize) -> bool {
    let Some(entry) = flat_channels.get(index) else {
        return false;
    };
    flat_channels
        .get(index + 1)
        .is_some_and(|next| next.depth > entry.depth)
}

/// Flattened sidebar row paired with derived presentation kind and collapse state.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VisibleChannelEntry<'a> {
    pub entry: &'a FlatChannelEntry,
    pub has_children: bool,
    pub kind: ChannelPresentationKind,
    pub is_collapsed: bool,
}

/// Filters collapsed category-folder descendants from DFS `flat_channels`.
/// When `search_active` is `true`, all entries remain visible so matches are never hidden.
/// Only `CategoryFolder` nodes honor collapse state so enterable parents cannot get stuck hidden.
pub fn visible_channel_entries<'a>(
    flat_channels: &'a [FlatChannelEntry],
    collapsed_ids: &HashSet<String>,
    search_active: bool,
) -> Vec<VisibleChannelEntry<'a>> {
    let mut visible = Vec::with_capacity(flat_channels.len());
    let mut collapsed_depth: Option<usize> = None;

    for (index, entry) in flat_channels.iter().enumerate() {
        if let Some(depth) = collapsed_depth {
            if entry.depth > depth {
                continue;
            }
            collapsed_depth = None;
        }
        let has_children = channel_has_children(flat_channels, index);
        let kind = channel_presentation_kind(&entry.channel, has_children);
        let is_collapsed = !search_active
            && kind.is_category_folder()
            && collapsed_ids.contains(&entry.channel.id);
        visible.push(VisibleChannelEntry {
            entry,
            has_children,
            kind,
            is_collapsed,
        });
        if is_collapsed {
            collapsed_depth = Some(entry.depth);
        }
    }

    visible
}

/// Toggles collapse state for `channel_id` and returns the new collapsed boolean.
pub fn toggle_channel_collapsed(collapsed_ids: &mut HashSet<String>, channel_id: &str) -> bool {
    if collapsed_ids.remove(channel_id) {
        false
    } else {
        collapsed_ids.insert(channel_id.to_string());
        true
    }
}

/// User-facing badge descriptor derived from optional channel capabilities.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChannelBadge {
    pub label: String,
    pub css_class: &'static str,
}

/// Builds status badges for a channel's E2EE and media-ACL capabilities.
pub fn channel_badges(caps: &ChannelCapabilities) -> Vec<ChannelBadge> {
    let mut badges = Vec::new();
    if caps.e2ee_enabled {
        let label = match caps.e2ee_mode.as_deref().map(str::trim) {
            Some(mode) if !mode.is_empty() => format!("E2EE ({mode})"),
            _ => "E2EE".to_string(),
        };
        badges.push(ChannelBadge {
            label,
            css_class: "accent",
        });
    }
    if !caps.allow_screen_share {
        badges.push(ChannelBadge {
            label: "No Screen Share".to_string(),
            css_class: "warning",
        });
    }
    if !caps.allow_video {
        badges.push(ChannelBadge {
            label: "No Video".to_string(),
            css_class: "warning",
        });
    }
    badges
}

/// Formats channel capability badges as a compact dot-separated summary string.
pub fn format_channel_badges_summary(caps: &ChannelCapabilities) -> String {
    channel_badges(caps)
        .into_iter()
        .map(|b| b.label)
        .collect::<Vec<_>>()
        .join(" · ")
}

/// Pre-connect auto-refresh cadence matching the Apple Welcome Hub benchmark.
pub const SERVER_PROBE_REFRESH_INTERVAL_SECS: u64 = 30;

/// Fast RTT keep-alive `GET /healthz` cadence for Welcome Hub and in-channel loops.
pub const SERVER_HEALTH_POLL_INTERVAL_SECS: u64 = 1;

/// Minimum per-canonical-URL cooldown (ms) before firing a recovery-triggered
/// `GET /api/v1/status` refresh after an offline -> online transition.
pub const SERVER_PROBE_RECOVERY_COOLDOWN_MS: u64 = 5_000;

/// Bounded per-tick probe timeout matching [`DEFAULT_PROBE_TIMEOUT`].
pub const SERVER_PROBE_TIMEOUT: Duration = DEFAULT_PROBE_TIMEOUT;

/// Default client-side cooldown (seconds) when `GET /api/v1/status` returns
/// HTTP `429` without a valid numeric `Retry-After` header.
pub const DEFAULT_SERVER_PROBE_BACKOFF_SECS: u64 = 60;

/// Outcome of applying a fast `1 s` `GET /healthz` probe result.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HealthProbeApplyOutcome {
    /// `true` when the result passed generation validation and updated state.
    pub applied: bool,
    /// `true` when the target transitioned from `failed == true` to online.
    pub recovered: bool,
    /// `true` when the caller should trigger a targeted `GET /api/v1/status`
    /// refresh (either on recovery past cooldown, or when a previously deferred
    /// recovery clears its `>= 5 s` cooldown and no `429` backoff is active).
    pub should_refresh_status: bool,
}

/// Pre-connect status probe snapshot for a normalized server base URL.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ServerProbeSnapshot {
    pub rtt_ms: Option<u64>,
    pub active_users: Option<u32>,
    pub max_users: Option<u32>,
    pub failed: bool,
    pub rate_limited_until_ms: Option<u64>,
}

impl ServerProbeSnapshot {
    /// Returns `true` only when `active_users` and `max_users` are both known,
    /// `max_users > 0`, and `active_users >= max_users`.
    pub fn is_full(&self) -> bool {
        matches!(
            (self.active_users, self.max_users),
            (Some(active), Some(max)) if max > 0 && active >= max
        )
    }

    /// Formats the online user count badge and full-capacity flag.
    ///
    /// Returns `None` when `active_users` is omitted (`None`), never
    /// fabricating `"0"`. When `active_users` is `Some(0)` and `max_users` is
    /// absent or `0`, returns `Some(("0".to_string(), false))`.
    pub fn user_count_label(&self) -> Option<(String, bool)> {
        let active = self.active_users?;
        let text = match self.max_users {
            Some(max) if max > 0 => {
                if let Ok(max_i32) = i32::try_from(max) {
                    format_user_count(active as usize, max_i32).0
                } else {
                    format!("{active}/{max}")
                }
            }
            _ => format_user_count(active as usize, 0).0,
        };
        Some((text, self.is_full()))
    }

    /// Returns an accessible summary label matching the Apple benchmark
    /// (`"0 online"`, `"8 of 64 online"`), or `None` when `active_users` is absent.
    pub fn user_count_accessibility_label(&self) -> Option<String> {
        let active = self.active_users?;
        match self.max_users {
            Some(max) if max > 0 => Some(format!("{active} of {max} online")),
            _ => Some(format!("{active} online")),
        }
    }

    /// Returns `true` when an HTTP `429` backoff window is still active at `now_ms`.
    pub fn is_rate_limited_at(&self, now_ms: u64) -> bool {
        self.rate_limited_until_ms
            .is_some_and(|until| until > now_ms)
    }
}

/// Normalizes a server URL for pre-connect status probing and deduplication.
///
/// Lowercases scheme and host, strips default ports (`80`/`443`), trims trailing
/// slashes, strips query strings and fragments, preserves non-default ports and
/// reverse-proxy path prefixes, and rejects non-`http(s)` schemes, missing hosts,
/// whitespace/control chars, and embedded userinfo credentials.
pub fn normalize_probe_url(raw: &str) -> Result<String, ApiError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(ApiError::InvalidBaseUrl(
            "URL must not be empty".to_string(),
        ));
    }
    if trimmed
        .chars()
        .any(|c| c.is_control() || c.is_ascii_whitespace())
    {
        return Err(ApiError::InvalidBaseUrl(
            "URL must not contain whitespace or control characters".to_string(),
        ));
    }
    let without_qf = trimmed
        .split_once(['?', '#'])
        .map(|(head, _)| head)
        .unwrap_or(trimmed);
    let (scheme_raw, rest) = without_qf.split_once("://").ok_or_else(|| {
        ApiError::InvalidBaseUrl("missing http:// or https:// scheme".to_string())
    })?;
    let scheme = scheme_raw.to_ascii_lowercase();
    let default_port = match scheme.as_str() {
        "http" => 80u16,
        "https" => 443u16,
        _ => {
            return Err(ApiError::InvalidBaseUrl(format!(
                "unsupported scheme '{scheme}'"
            )));
        }
    };
    let (authority, path_raw) = match rest.find('/') {
        Some(idx) => (&rest[..idx], &rest[idx..]),
        None => (rest, ""),
    };
    if authority.is_empty() || authority.contains(['\\', '@']) {
        return Err(ApiError::InvalidBaseUrl(
            "invalid server authority".to_string(),
        ));
    }
    let (host_lower, explicit_port, is_ipv6) = if let Some(after_open) = authority.strip_prefix('[')
    {
        let (addr, tail) = after_open
            .split_once(']')
            .ok_or_else(|| ApiError::InvalidBaseUrl("unclosed IPv6 host".to_string()))?;
        if addr.is_empty() || addr.contains(['[', ']']) {
            return Err(ApiError::InvalidBaseUrl("invalid IPv6 host".to_string()));
        }
        let port = if tail.is_empty() {
            None
        } else if let Some(port_str) = tail.strip_prefix(':') {
            let parsed = port_str
                .parse::<u16>()
                .map_err(|_| ApiError::InvalidBaseUrl("invalid port".to_string()))?;
            if parsed == 0 {
                return Err(ApiError::InvalidBaseUrl(
                    "port must be non-zero".to_string(),
                ));
            }
            Some(parsed)
        } else {
            return Err(ApiError::InvalidBaseUrl(
                "unexpected authority suffix".to_string(),
            ));
        };
        (addr.to_ascii_lowercase(), port, true)
    } else if let Some((h, port_str)) = authority.rsplit_once(':') {
        let parsed = port_str
            .parse::<u16>()
            .map_err(|_| ApiError::InvalidBaseUrl("invalid port".to_string()))?;
        if parsed == 0 {
            return Err(ApiError::InvalidBaseUrl(
                "port must be non-zero".to_string(),
            ));
        }
        (h.to_ascii_lowercase(), Some(parsed), false)
    } else {
        (authority.to_ascii_lowercase(), None, false)
    };
    if host_lower.is_empty() || host_lower.contains(['[', ']']) {
        return Err(ApiError::InvalidBaseUrl(
            "empty or invalid host".to_string(),
        ));
    }
    let host_part = if is_ipv6 {
        format!("[{host_lower}]")
    } else {
        host_lower
    };
    let port_part = match explicit_port {
        Some(port) if port != default_port => format!(":{port}"),
        _ => String::new(),
    };
    let trimmed_path = path_raw.trim_end_matches('/');
    Ok(format!("{scheme}://{host_part}{port_part}{trimmed_path}"))
}

/// Probes an unauthenticated server URL via `GET /api/v1/status` (with HTTP
/// `404` fallback to `GET /healthz`) using the supplied [`HttpTransport`].
///
/// Validates and normalizes `base_url` first, measures round-trip time in
/// milliseconds, and never sends auth headers, tokens, or touches audio state.
pub fn probe_server_url_with_transport(
    base_url: &str,
    transport: Arc<dyn HttpTransport>,
) -> Result<(PublicStatusResponse, u64), ServerProbeError> {
    let normalized = normalize_probe_url(base_url).map_err(|error| ServerProbeError {
        error,
        retry_after_secs: None,
    })?;
    let client = MumboApiClient::with_transport(&normalized, transport).map_err(|error| {
        ServerProbeError {
            error,
            retry_after_secs: None,
        }
    })?;
    let started = Instant::now();
    let status = client.get_public_status_with_retry_info()?;
    let rtt_ms = started.elapsed().as_millis().min(u64::MAX as u128) as u64;
    Ok((status, rtt_ms))
}

/// Probes an unauthenticated server URL via `GET /healthz` with
/// `Cache-Control: no-cache`, measuring round-trip time in milliseconds.
///
/// Validates and normalizes `base_url` first and never sends auth headers,
/// cookies, tokens, or touches audio state.
pub fn probe_health_url_with_transport(
    base_url: &str,
    transport: Arc<dyn HttpTransport>,
) -> Result<u64, ApiError> {
    let normalized = normalize_probe_url(base_url)?;
    let client = MumboApiClient::with_transport(&normalized, transport)?;
    let started = Instant::now();
    let _ = client.health_no_cache()?;
    Ok(started.elapsed().as_millis().min(u64::MAX as u128) as u64)
}

/// Saved Mumbo server connection profile (strictly non-secret metadata only;
/// passwords and tokens live solely inside [`SecureCredentialStore`]).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ServerBookmark {
    pub id: String,
    pub name: String,
    pub base_url: String,
    pub identity: String,
    pub display_name: String,
    #[serde(default)]
    pub auth_mode: BookmarkAuthMode,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub saved_username: Option<String>,
    #[serde(default)]
    pub remember_password: bool,
}

impl ServerBookmark {
    /// Returns the default local development server bookmark.
    pub fn default_local() -> Self {
        let user = std::env::var("USER")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| "linux-user".to_string());
        Self {
            id: "local-dev".to_string(),
            name: "Local Dev Server".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: user.clone(),
            display_name: user,
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        }
    }

    /// Returns the normalized account username when `auth_mode == Account`.
    pub fn effective_username(&self) -> Option<String> {
        if self.auth_mode != BookmarkAuthMode::Account {
            return None;
        }
        let raw = self
            .saved_username
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(self.identity.as_str());
        let norm = normalized_username(raw);
        (!norm.is_empty()).then_some(norm)
    }

    /// Returns a human-readable subtitle label without leaking raw `usr_...` IDs.
    pub fn display_subtitle_identity(&self) -> String {
        match self.auth_mode {
            BookmarkAuthMode::Account => {
                if let Some(username) =
                    preferred_handle_parts(self.saved_username.as_deref(), Some(&self.identity))
                {
                    format!("Account · @{username}")
                } else {
                    "Account".to_string()
                }
            }
            BookmarkAuthMode::Guest => {
                let label = preferred_display_label_parts(
                    Some(&self.display_name),
                    None,
                    Some(&self.identity),
                    true,
                );
                format!("Guest · {label}")
            }
        }
    }
}

/// Errors returned when validating/importing bookmark JSON.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BookmarkImportError {
    InvalidJson,
    ForbiddenSecretField(String),
}

impl std::fmt::Display for BookmarkImportError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::InvalidJson => f.write_str("invalid bookmark JSON"),
            Self::ForbiddenSecretField(name) => {
                write!(
                    f,
                    "bookmark JSON contains forbidden secret field \"{name}\""
                )
            }
        }
    }
}

impl std::error::Error for BookmarkImportError {}

const FORBIDDEN_BOOKMARK_SECRET_KEYS: &[&str] = &[
    "password",
    "account_password",
    "accountpassword",
    "refresh_token",
    "refreshtoken",
    "access_token",
    "accesstoken",
    "passphrase",
    "server_passphrase",
    "serverpassphrase",
    "invite_code",
    "invitecode",
    "token",
    "secret",
];

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
struct BookmarksFileEnvelope {
    #[serde(default)]
    version: u32,
    #[serde(default)]
    bookmarks: Vec<ServerBookmark>,
    #[serde(default)]
    account_password_owners: HashMap<String, String>,
}

/// Returns `$XDG_CONFIG_HOME/mumbo/bookmarks.json` (or `~/.config/mumbo/bookmarks.json`).
pub fn bookmarks_storage_path() -> PathBuf {
    crate::updater::mumbo_config_dir().join("bookmarks.json")
}

fn default_preferred_downlink_mode() -> DownlinkAudioMode {
    DownlinkAudioMode::Mixed
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
struct AudioPreferencesFileEnvelope {
    #[serde(default)]
    version: u32,
    #[serde(default = "default_preferred_downlink_mode")]
    preferred_downlink_audio_mode: DownlinkAudioMode,
    #[serde(default)]
    user_audio_by_server: HashMap<String, HashMap<String, UserAudioSetting>>,
}

/// Returns `$XDG_CONFIG_HOME/mumbo/audio_preferences.json`.
pub fn audio_preferences_storage_path() -> PathBuf {
    crate::updater::mumbo_config_dir().join("audio_preferences.json")
}

/// Loads strictly non-secret downlink audio mode and per-`(server_key, remote_user)`
/// volume/mute/manual-split preferences from disk. Missing files return defaults.
#[allow(clippy::type_complexity)]
pub fn load_audio_preferences_from_path(
    path: &Path,
) -> Result<
    (
        DownlinkAudioMode,
        HashMap<String, HashMap<String, UserAudioSetting>>,
    ),
    BookmarkImportError,
> {
    let raw = match std::fs::read_to_string(path) {
        Ok(content) => content,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok((DownlinkAudioMode::Mixed, HashMap::new()));
        }
        Err(_) => return Err(BookmarkImportError::InvalidJson),
    };
    let mut value: serde_json::Value =
        serde_json::from_str(&raw).map_err(|_| BookmarkImportError::InvalidJson)?;
    if let Some(forbidden) = find_forbidden_secret_key(&value) {
        return Err(BookmarkImportError::ForbiddenSecretField(forbidden));
    }
    if let Some(obj) = value.as_object_mut() {
        if let Some(mode_val) = obj.get_mut("preferred_downlink_audio_mode") {
            if let Some(mode_str) = mode_val.as_str() {
                let normalized = if mode_str.trim().eq_ignore_ascii_case("direct") {
                    "direct"
                } else {
                    "mixed"
                };
                *mode_val = serde_json::Value::String(normalized.to_string());
            }
        }
    }
    let env: AudioPreferencesFileEnvelope =
        serde_json::from_value(value).map_err(|_| BookmarkImportError::InvalidJson)?;
    let mut cleaned: HashMap<String, HashMap<String, UserAudioSetting>> = HashMap::new();
    for (server_key, users) in env.user_audio_by_server {
        let norm_server = normalize_server_key(&server_key);
        if norm_server.is_empty() {
            continue;
        }
        let mut user_map = HashMap::new();
        for (identity, mut setting) in users {
            if validate_speaker_identity(&identity).is_err() {
                continue;
            }
            setting.volume = snap_user_volume(setting.volume);
            if !setting.is_default() {
                user_map.insert(identity, setting);
            }
        }
        if !user_map.is_empty() {
            cleaned.insert(norm_server, user_map);
        }
    }
    Ok((env.preferred_downlink_audio_mode, cleaned))
}

/// Atomically persists strictly non-secret downlink audio mode and
/// per-`(server_key, remote_user)` preferences with mode `0700` dir / `0600` file.
pub fn save_audio_preferences_to_path(
    path: &Path,
    preferred_downlink_audio_mode: DownlinkAudioMode,
    user_audio_by_server: &HashMap<String, HashMap<String, UserAudioSetting>>,
) -> std::io::Result<()> {
    use std::io::Write;
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(parent)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
    }

    let env = AudioPreferencesFileEnvelope {
        version: 1,
        preferred_downlink_audio_mode,
        user_audio_by_server: user_audio_by_server.clone(),
    };
    let bytes = serde_json::to_vec_pretty(&env)
        .map_err(|err| std::io::Error::new(std::io::ErrorKind::InvalidData, err))?;

    let tmp_name = format!(
        ".{}.tmp-{}-{}",
        path.file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("audio_preferences.json"),
        std::process::id(),
        current_unix_ms()
    );
    let tmp_path = parent.join(tmp_name);
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let write_res = (|| -> std::io::Result<()> {
        let mut file = opts.open(&tmp_path)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    std::fs::rename(&tmp_path, path)
}

fn find_forbidden_secret_key(value: &serde_json::Value) -> Option<String> {
    match value {
        serde_json::Value::Object(map) => {
            for (k, v) in map {
                let lower = k.trim().to_ascii_lowercase();
                if FORBIDDEN_BOOKMARK_SECRET_KEYS.contains(&lower.as_str()) {
                    return Some(k.clone());
                }
                if let Some(found) = find_forbidden_secret_key(v) {
                    return Some(found);
                }
            }
            None
        }
        serde_json::Value::Array(items) => items.iter().find_map(find_forbidden_secret_key),
        _ => None,
    }
}

/// Exports strictly non-secret bookmarks JSON, forcing `remember_password: false`
/// on every entry so exported files never claim or carry saved credentials.
pub fn export_bookmarks_json(bookmarks: &[ServerBookmark]) -> Result<String, serde_json::Error> {
    let sanitized: Vec<ServerBookmark> = bookmarks
        .iter()
        .map(|bm| {
            let mut copy = bm.clone();
            copy.remember_password = false;
            copy
        })
        .collect();
    serde_json::to_string_pretty(&sanitized)
}

/// Parses and validates imported bookmark JSON (legacy bare array or envelope),
/// rejecting any forbidden secret key and resetting `remember_password: false`.
pub fn import_bookmarks_json(raw: &str) -> Result<Vec<ServerBookmark>, BookmarkImportError> {
    let value: serde_json::Value =
        serde_json::from_str(raw).map_err(|_| BookmarkImportError::InvalidJson)?;
    if let Some(forbidden) = find_forbidden_secret_key(&value) {
        return Err(BookmarkImportError::ForbiddenSecretField(forbidden));
    }
    let mut bookmarks: Vec<ServerBookmark> = if value.is_array() {
        serde_json::from_value(value).map_err(|_| BookmarkImportError::InvalidJson)?
    } else if value.is_object() {
        let env: BookmarksFileEnvelope =
            serde_json::from_value(value).map_err(|_| BookmarkImportError::InvalidJson)?;
        env.bookmarks
    } else {
        return Err(BookmarkImportError::InvalidJson);
    };
    for bm in &mut bookmarks {
        bm.remember_password = false;
    }
    Ok(bookmarks)
}

/// Loads persisted bookmarks and non-secret `account_password_owners` metadata.
/// Accepts both the versioned envelope object and legacy bare JSON arrays.
pub fn load_bookmarks_from_path(
    path: &Path,
) -> Result<(Vec<ServerBookmark>, HashMap<String, String>), BookmarkImportError> {
    let raw = match std::fs::read_to_string(path) {
        Ok(content) => content,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            return Ok((vec![ServerBookmark::default_local()], HashMap::new()));
        }
        Err(_) => return Err(BookmarkImportError::InvalidJson),
    };
    let value: serde_json::Value =
        serde_json::from_str(&raw).map_err(|_| BookmarkImportError::InvalidJson)?;
    if let Some(forbidden) = find_forbidden_secret_key(&value) {
        return Err(BookmarkImportError::ForbiddenSecretField(forbidden));
    }
    if value.is_array() {
        let list: Vec<ServerBookmark> =
            serde_json::from_value(value).map_err(|_| BookmarkImportError::InvalidJson)?;
        return Ok((
            if list.is_empty() {
                vec![ServerBookmark::default_local()]
            } else {
                list
            },
            HashMap::new(),
        ));
    }
    if value.is_object() {
        let env: BookmarksFileEnvelope =
            serde_json::from_value(value).map_err(|_| BookmarkImportError::InvalidJson)?;
        let list = if env.bookmarks.is_empty() {
            vec![ServerBookmark::default_local()]
        } else {
            env.bookmarks
        };
        let owners = env
            .account_password_owners
            .into_iter()
            .filter_map(|(url, user)| {
                let canonical = normalize_server_url(&url).ok()?;
                let norm_user = normalized_username(&user);
                (!norm_user.is_empty()).then_some((canonical, norm_user))
            })
            .collect();
        return Ok((list, owners));
    }
    Err(BookmarkImportError::InvalidJson)
}

/// Atomically writes strictly non-secret bookmarks and owner metadata with
/// mode `0700` directory and `0600` file permissions on Unix.
pub fn save_bookmarks_to_path(
    path: &Path,
    bookmarks: &[ServerBookmark],
    account_password_owners: &HashMap<String, String>,
) -> std::io::Result<()> {
    use std::io::Write;
    let parent = path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    std::fs::create_dir_all(parent)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(parent, std::fs::Permissions::from_mode(0o700));
    }

    let env = BookmarksFileEnvelope {
        version: 1,
        bookmarks: bookmarks.to_vec(),
        account_password_owners: account_password_owners.clone(),
    };
    let bytes = serde_json::to_vec_pretty(&env)
        .map_err(|err| std::io::Error::new(std::io::ErrorKind::InvalidData, err))?;

    let tmp_name = format!(
        ".{}.tmp-{}-{}",
        path.file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("bookmarks.json"),
        std::process::id(),
        current_unix_ms()
    );
    let tmp_path = parent.join(tmp_name);
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create(true).truncate(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let write_res = (|| -> std::io::Result<()> {
        let mut file = opts.open(&tmp_path)?;
        file.write_all(&bytes)?;
        file.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&tmp_path, std::fs::Permissions::from_mode(0o600));
    }
    if let Err(err) = std::fs::rename(&tmp_path, path) {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(err);
    }
    Ok(())
}

/// Password storage instruction emitted by [`prepare_pre_connect_auth`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PreConnectPasswordAction {
    None,
    Save { username: String, password: String },
    DeleteIfUnreferenced { username: String },
}

/// Redacted error returned when pre-connect authentication cannot proceed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PreConnectAuthError {
    PasswordRequired,
    SessionExpired,
    AuthFailed(String),
}

impl std::fmt::Display for PreConnectAuthError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::PasswordRequired => f.write_str("Please enter your account password to sign in."),
            Self::SessionExpired => f.write_str(SESSION_EXPIRED_REAUTH_NOTICE),
            Self::AuthFailed(msg) => f.write_str(msg),
        }
    }
}

impl std::error::Error for PreConnectAuthError {}

/// Outcome of [`prepare_pre_connect_auth`] applied atomically inside
/// [`MumboSessionState::apply_connected_with_pre_auth`] only if `connect_generation` is current.
#[derive(Clone)]
pub struct PreConnectAuthResult {
    pub canonical_server_url: String,
    pub session_to_save: Option<StoredAuthSession>,
    pub summary: Option<ResolvedIdentitySummary>,
    pub access_token: Option<String>,
    pub password_action: PreConnectPasswordAction,
    pub is_credential_store_locked: bool,
    pub persistence_warning: Option<String>,
}

impl std::fmt::Debug for PreConnectAuthResult {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PreConnectAuthResult")
            .field("canonical_server_url", &self.canonical_server_url)
            .field("has_session_to_save", &self.session_to_save.is_some())
            .field("summary", &self.summary)
            .field(
                "access_token",
                &self.access_token.as_ref().map(|_| "<redacted>"),
            )
            .field(
                "password_action",
                &match &self.password_action {
                    PreConnectPasswordAction::None => "none",
                    PreConnectPasswordAction::Save { .. } => "save(<redacted>)",
                    PreConnectPasswordAction::DeleteIfUnreferenced { .. } => {
                        "delete_if_unreferenced"
                    }
                },
            )
            .field(
                "is_credential_store_locked",
                &self.is_credential_store_locked,
            )
            .finish()
    }
}

fn build_stored_session_from_response(
    canonical_url: &str,
    resp: &AuthSessionResponse,
    existing_roles: Vec<String>,
) -> StoredAuthSession {
    StoredAuthSession {
        canonical_server_url: canonical_url.to_string(),
        user: resp.user.clone(),
        refresh_token: resp.refresh_token.clone(),
        refresh_expires_at: resp.refresh_expires_at.clone(),
        access_token: Some(resp.access_token.clone()),
        access_expires_at: Some(resp.access_expires_at.clone()),
        family_id: resp.family_id.clone(),
        auth_method: resp.auth_method.clone(),
        roles: existing_roles,
        updated_at: resp.user.last_seen_at.clone(),
    }
}

#[allow(clippy::too_many_arguments)]
fn restore_or_refresh_session(
    client: &MumboApiClient,
    canonical_url: &str,
    stored: StoredAuthSession,
    store: &dyn SecureCredentialStore,
    existing_owner_username: Option<&str>,
    is_remember_opted_in: bool,
    now_ms: i64,
) -> Result<PreConnectAuthResult, PreConnectAuthError> {
    if !access_token_needs_refresh(
        stored.access_token.as_deref(),
        stored.access_expires_at.as_deref(),
        now_ms,
    ) {
        let access_token = stored.access_token.clone().filter(|t| !t.trim().is_empty());
        let summary = stored.redacted_summary(true, false);
        return Ok(PreConnectAuthResult {
            canonical_server_url: canonical_url.to_string(),
            session_to_save: None,
            summary: Some(summary),
            access_token,
            password_action: PreConnectPasswordAction::None,
            is_credential_store_locked: false,
            persistence_warning: None,
        });
    }

    match client.refresh_auth_session(&AuthRefreshRequest {
        refresh_token: stored.refresh_token.clone(),
    }) {
        Ok(refreshed) => {
            let rotated =
                build_stored_session_from_response(canonical_url, &refreshed, stored.roles);
            let summary = rotated.redacted_summary(true, false);
            Ok(PreConnectAuthResult {
                canonical_server_url: canonical_url.to_string(),
                session_to_save: Some(rotated),
                summary: Some(summary),
                access_token: Some(refreshed.access_token),
                password_action: PreConnectPasswordAction::None,
                is_credential_store_locked: false,
                persistence_warning: None,
            })
        }
        Err(err) if is_refresh_auth_rejection(&err) => {
            // Strictly fail closed: only re-auth with remembered password when
            // opted in AND the stored owner matches this session's username.
            let session_user = stored
                .user
                .username
                .as_deref()
                .map(normalized_username)
                .filter(|u| !u.is_empty());
            let owner = existing_owner_username
                .map(normalized_username)
                .filter(|u| !u.is_empty());
            if is_remember_opted_in && session_user.is_some() && owner == session_user {
                let username = session_user.unwrap_or_default();
                match store.load_account_password(canonical_url) {
                    Ok(Some(pw)) if !pw.is_empty() => {
                        let req = AuthSessionRequest {
                            mode: Some("local_login".to_string()),
                            display_name: None,
                            passphrase: None,
                            invite_code: None,
                            username: Some(username),
                            password: Some(pw),
                        };
                        match client.create_auth_session(&req) {
                            Ok(reauthed) => {
                                let new_stored = build_stored_session_from_response(
                                    canonical_url,
                                    &reauthed,
                                    stored.roles,
                                );
                                let summary = new_stored.redacted_summary(true, false);
                                Ok(PreConnectAuthResult {
                                    canonical_server_url: canonical_url.to_string(),
                                    session_to_save: Some(new_stored),
                                    summary: Some(summary),
                                    access_token: Some(reauthed.access_token),
                                    password_action: PreConnectPasswordAction::None,
                                    is_credential_store_locked: false,
                                    persistence_warning: None,
                                })
                            }
                            Err(reauth_err) => {
                                Err(PreConnectAuthError::AuthFailed(map_auth_error(&reauth_err)))
                            }
                        }
                    }
                    Err(store_err) if store_err.is_transient_lock() => Ok(PreConnectAuthResult {
                        canonical_server_url: canonical_url.to_string(),
                        session_to_save: None,
                        summary: Some(stored.redacted_summary(true, true)),
                        access_token: None,
                        password_action: PreConnectPasswordAction::None,
                        is_credential_store_locked: true,
                        persistence_warning: None,
                    }),
                    _ => Err(PreConnectAuthError::SessionExpired),
                }
            } else {
                Err(PreConnectAuthError::SessionExpired)
            }
        }
        Err(_) => {
            // Preserve cached identity on transient network/5xx failures (no Guest downgrade).
            Ok(PreConnectAuthResult {
                canonical_server_url: canonical_url.to_string(),
                session_to_save: None,
                summary: Some(stored.redacted_summary(true, false)),
                access_token: stored.access_token.clone().filter(|t| !t.trim().is_empty()),
                password_action: PreConnectPasswordAction::None,
                is_credential_store_locked: false,
                persistence_warning: None,
            })
        }
    }
}

/// Runs pre-connect authentication, session restoration, proactive `<= 60 s`
/// access-token refresh, and owner-bound remembered-password `local_login`
/// fallback BEFORE any join token is minted (zero Guest flash, zero double-join).
#[allow(clippy::too_many_arguments)]
pub fn prepare_pre_connect_auth(
    client: &MumboApiClient,
    bookmark: &ServerBookmark,
    explicit_password: Option<&str>,
    remember_password_override: Option<bool>,
    store: &dyn SecureCredentialStore,
    existing_owner_username: Option<&str>,
    is_remember_opted_in: bool,
    now_ms: i64,
) -> Result<PreConnectAuthResult, PreConnectAuthError> {
    let canonical_url = normalize_server_url(&bookmark.base_url)
        .unwrap_or_else(|_| normalize_server_key(&bookmark.base_url));
    let owner = existing_owner_username
        .map(normalized_username)
        .filter(|u| !u.is_empty());

    if bookmark.auth_mode == BookmarkAuthMode::Account {
        let target_username = bookmark.effective_username();
        if let Some(pw) = explicit_password.filter(|s| !s.is_empty()) {
            let Some(username) = target_username else {
                return Err(PreConnectAuthError::AuthFailed(
                    "Please enter your username.".to_string(),
                ));
            };
            let display_name = {
                let d = bookmark.display_name.trim();
                (!d.is_empty() && !d.starts_with("usr_") && d != username).then_some(d.to_string())
            };
            let req = AuthSessionRequest {
                mode: Some("local_login".to_string()),
                display_name,
                passphrase: None,
                invite_code: None,
                username: Some(username.clone()),
                password: Some(pw.to_string()),
            };
            let resp = client
                .create_auth_session(&req)
                .map_err(|err| PreConnectAuthError::AuthFailed(map_auth_error(&err)))?;
            let stored = build_stored_session_from_response(&canonical_url, &resp, Vec::new());
            let summary = stored.redacted_summary(true, false);
            let password_action = match remember_password_override {
                Some(true) => PreConnectPasswordAction::Save {
                    username,
                    password: pw.to_string(),
                },
                Some(false) => PreConnectPasswordAction::DeleteIfUnreferenced { username },
                None if bookmark.remember_password => PreConnectPasswordAction::Save {
                    username,
                    password: pw.to_string(),
                },
                None => PreConnectPasswordAction::None,
            };
            return Ok(PreConnectAuthResult {
                canonical_server_url: canonical_url,
                session_to_save: Some(stored),
                summary: Some(summary),
                access_token: Some(resp.access_token),
                password_action,
                is_credential_store_locked: false,
                persistence_warning: None,
            });
        }

        // Saved Account bookmark without explicit password: check stored session matching username.
        let stored_res = store.load_auth_session(&canonical_url);
        match stored_res {
            Err(err) if err.is_transient_lock() => {
                return Ok(PreConnectAuthResult {
                    canonical_server_url: canonical_url,
                    session_to_save: None,
                    summary: None,
                    access_token: None,
                    password_action: PreConnectPasswordAction::None,
                    is_credential_store_locked: true,
                    persistence_warning: None,
                });
            }
            Ok(Some(stored))
                if !stored
                    .user
                    .provider
                    .eq(&mumbo_core::AuthIdentityProvider::Guest) =>
            {
                let stored_user = stored
                    .user
                    .username
                    .as_deref()
                    .map(normalized_username)
                    .filter(|u| !u.is_empty());
                if target_username.is_some() && stored_user == target_username {
                    return restore_or_refresh_session(
                        client,
                        &canonical_url,
                        stored,
                        store,
                        owner.as_deref(),
                        is_remember_opted_in,
                        now_ms,
                    );
                }
            }
            _ => {}
        }

        // No matching stored session: only reuse remembered password when strictly bound to target_username.
        let Some(username) = target_username else {
            return Err(PreConnectAuthError::PasswordRequired);
        };
        if !is_remember_opted_in || owner.as_deref() != Some(username.as_str()) {
            return Err(PreConnectAuthError::PasswordRequired);
        }
        match store.load_account_password(&canonical_url) {
            Err(err) if err.is_transient_lock() => Ok(PreConnectAuthResult {
                canonical_server_url: canonical_url,
                session_to_save: None,
                summary: None,
                access_token: None,
                password_action: PreConnectPasswordAction::None,
                is_credential_store_locked: true,
                persistence_warning: None,
            }),
            Ok(Some(pw)) if !pw.is_empty() => {
                let req = AuthSessionRequest {
                    mode: Some("local_login".to_string()),
                    display_name: None,
                    passphrase: None,
                    invite_code: None,
                    username: Some(username),
                    password: Some(pw),
                };
                let resp = client
                    .create_auth_session(&req)
                    .map_err(|err| PreConnectAuthError::AuthFailed(map_auth_error(&err)))?;
                let stored = build_stored_session_from_response(&canonical_url, &resp, Vec::new());
                let summary = stored.redacted_summary(true, false);
                Ok(PreConnectAuthResult {
                    canonical_server_url: canonical_url,
                    session_to_save: Some(stored),
                    summary: Some(summary),
                    access_token: Some(resp.access_token),
                    password_action: PreConnectPasswordAction::None,
                    is_credential_store_locked: false,
                    persistence_warning: None,
                })
            }
            _ => Err(PreConnectAuthError::PasswordRequired),
        }
    } else {
        // Guest mode: NEVER delete saved account passwords. Restore any existing
        // stored session for this canonical server URL before joining.
        match store.load_auth_session(&canonical_url) {
            Ok(Some(stored)) => restore_or_refresh_session(
                client,
                &canonical_url,
                stored,
                store,
                owner.as_deref(),
                is_remember_opted_in,
                now_ms,
            ),
            Err(err) if err.is_transient_lock() => Ok(PreConnectAuthResult {
                canonical_server_url: canonical_url,
                session_to_save: None,
                summary: None,
                access_token: None,
                password_action: PreConnectPasswordAction::None,
                is_credential_store_locked: true,
                persistence_warning: None,
            }),
            _ => Ok(PreConnectAuthResult {
                canonical_server_url: canonical_url,
                session_to_save: None,
                summary: None,
                access_token: None,
                password_action: PreConnectPasswordAction::None,
                is_credential_store_locked: false,
                persistence_warning: None,
            }),
        }
    }
}

/// Severity for transient user-facing notifications.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToastSeverity {
    Info,
    Success,
    Warning,
    Error,
}

/// Optional quick CTA action attached to a transient toast banner.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ToastAction {
    OpenAccountAuth,
}

/// Transient user-facing notification message.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToastMessage {
    pub title: String,
    pub message: String,
    pub severity: ToastSeverity,
    pub action: Option<ToastAction>,
}

impl ToastMessage {
    pub fn plain(
        title: impl Into<String>,
        message: impl Into<String>,
        severity: ToastSeverity,
    ) -> Self {
        Self {
            title: title.into(),
            message: message.into(),
            severity,
            action: None,
        }
    }
}

/// Stale-response guard captured before starting an async auth request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuthScopeGuard {
    pub epoch: u64,
    pub scope_gen: u64,
    pub auth_gen: u64,
    pub server_key: String,
}

/// Combined error type surfaced by [`MumboSessionState`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SessionError {
    NotConnected,
    Api(ApiError),
    Voice(VoiceError),
}

impl std::fmt::Display for SessionError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::NotConnected => f.write_str("not connected to a Mumbo server"),
            Self::Api(err) => err.fmt(f),
            Self::Voice(err) => err.fmt(f),
        }
    }
}

impl std::error::Error for SessionError {}

impl From<ApiError> for SessionError {
    fn from(value: ApiError) -> Self {
        Self::Api(value)
    }
}

impl From<VoiceError> for SessionError {
    fn from(value: VoiceError) -> Self {
        Self::Voice(value)
    }
}

/// Sanitized per-channel live-streaming capability metadata from `GET /live`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChannelLiveConfig {
    pub e2ee_enabled: bool,
    pub whip_available: bool,
    pub max_concurrent_streams: usize,
    pub active_count: usize,
    pub voice_node_id: Option<String>,
    pub stream_node_id: Option<String>,
    pub stream_node_region: Option<String>,
    pub stream_split: bool,
}

impl ChannelLiveConfig {
    /// Formats the Apple-aligned split-routing badge label, if split is active.
    pub fn split_badge_label(&self) -> Option<String> {
        if !self.stream_split {
            return None;
        }
        Some(match self.stream_node_region.as_deref().map(str::trim) {
            Some(region) if !region.is_empty() => format!("Stream · {region}"),
            _ => "Stream · Split".to_string(),
        })
    }
}

impl Default for ChannelLiveConfig {
    fn default() -> Self {
        Self {
            e2ee_enabled: false,
            whip_available: false,
            max_concurrent_streams: MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS,
            active_count: 0,
            voice_node_id: None,
            stream_node_id: None,
            stream_node_region: None,
            stream_split: false,
        }
    }
}

/// Strictly redacted snapshot of the active voice/stream media node routing.
/// Never contains JWTs, raw tokens, WHIP stream keys, or server URLs.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct ActiveSplitRoutingSnapshot {
    pub voice_node_id: Option<String>,
    pub voice_node_region: Option<String>,
    pub stream_node_id: Option<String>,
    pub stream_node_region: Option<String>,
    pub stream_split: bool,
    pub live_room_name: Option<String>,
    pub stream_room_connected: bool,
    pub stream_room_error: Option<String>,
}

impl ActiveSplitRoutingSnapshot {
    /// Formats the Apple-aligned Voice region pill label when region is known.
    pub fn voice_badge_label(&self) -> Option<String> {
        self.voice_node_region
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|r| format!("Voice · {r}"))
    }

    /// Formats the Apple-aligned Stream split badge label when split routing is active.
    pub fn split_badge_label(&self) -> Option<String> {
        if !self.stream_split {
            return None;
        }
        Some(match self.stream_node_region.as_deref().map(str::trim) {
            Some(region) if !region.is_empty() => format!("Stream · {region}"),
            _ => "Stream · Split".to_string(),
        })
    }
}

/// Strictly memory-only WHIP ingress session holding a one-time `stream_key`
/// and `whip_url`. Never serialized, logged, or exposed in `SessionSnapshot` or
/// MCP debug bridges. Zeroized immediately on `wipe()` or `Drop`.
pub struct EphemeralWhipSession {
    pub ingress_id: String,
    pub channel_id: String,
    pub room_name: String,
    whip_url: String,
    stream_key: String,
    pub preset: LiveStreamPreset,
    pub idle_expires_at: Option<String>,
    pub key_copied: bool,
}

impl std::fmt::Debug for EphemeralWhipSession {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("EphemeralWhipSession")
            .field("ingress_id", &self.ingress_id)
            .field("channel_id", &self.channel_id)
            .field("room_name", &self.room_name)
            .field("whip_url", &"[REDACTED]")
            .field("stream_key", &"[REDACTED]")
            .field("preset", &self.preset)
            .field("idle_expires_at", &self.idle_expires_at)
            .field("key_copied", &self.key_copied)
            .finish()
    }
}

impl EphemeralWhipSession {
    fn from_response(resp: CreateWhipIngressResponse, preset: LiveStreamPreset) -> Self {
        Self {
            ingress_id: resp.ingress_id,
            channel_id: resp.channel_id,
            room_name: resp.room_name,
            whip_url: resp.whip_url,
            stream_key: resp.stream_key,
            preset,
            idle_expires_at: resp.idle_expires_at,
            key_copied: false,
        }
    }

    /// Volatile-zeroizes `stream_key` and `whip_url` and clears session fields.
    pub fn wipe(&mut self) {
        mumbo_voice::zeroize_string(&mut self.stream_key);
        mumbo_voice::zeroize_string(&mut self.whip_url);
        self.ingress_id.clear();
        self.channel_id.clear();
        self.room_name.clear();
        self.idle_expires_at = None;
        self.key_copied = false;
    }

    pub fn whip_url(&self) -> &str {
        &self.whip_url
    }

    pub fn stream_key(&self) -> &str {
        &self.stream_key
    }
}

impl Drop for EphemeralWhipSession {
    fn drop(&mut self) {
        self.wipe();
    }
}

/// Maps server live-stream / WHIP error codes into clean redacted user messages.
pub fn map_live_api_error(err: &ApiError) -> String {
    match err {
        ApiError::Http { status, code, .. } => match (*status, code.as_str()) {
            (409, "e2ee_ingress_forbidden") => {
                "WHIP streaming is disabled in end-to-end encrypted channels. Use Quick Share instead."
                    .to_string()
            }
            (409, "stream_not_split") => {
                "This channel uses a single media node for voice and live streams.".to_string()
            }
            (409, "e2ee_live_split_forbidden") => {
                "Split live-stream routing is unavailable in end-to-end encrypted channels."
                    .to_string()
            }
            (409, "live_stream_limit_reached") => {
                "This channel has reached its maximum number of active live streams.".to_string()
            }
            (403, "screen_share_forbidden") => {
                "You do not have permission to start a live stream in this channel.".to_string()
            }
            (403, "channel_password_required") => {
                "Enter the channel password to start a WHIP stream.".to_string()
            }
            (403, "invalid_channel_password") => {
                "Incorrect channel password for WHIP stream creation.".to_string()
            }
            (503, "ingress_unavailable") => {
                "WHIP streaming is currently unavailable on this server.".to_string()
            }
            (502, "ingress_error") => {
                "The streaming ingress service failed to process the request. Try again."
                    .to_string()
            }
            (400, "invalid_live_preset") => {
                "Selected live stream preset is not supported by this server.".to_string()
            }
            _ => sanitize_switch_error(&err.to_string()),
        },
        _ => sanitize_switch_error(&err.to_string()),
    }
}

/// Privacy-safe per-phase join latency diagnostics (numeric milliseconds only).
/// Never stores JWTs, identities, passwords, headers, or URL strings.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct JoinTimingDiagnostics {
    pub server_connect_ms: Option<u64>,
    pub token_mint_ms: Option<u64>,
    pub server_acl_ms: Option<f64>,
    pub server_conflict_ms: Option<f64>,
    pub server_mint_ms: Option<f64>,
    pub audio_prep_ms: Option<u64>,
    pub media_connect_ms: Option<u64>,
    pub mic_publish_ms: Option<u64>,
    pub time_to_enter_ms: Option<u64>,
    pub total_ready_ms: Option<u64>,
}

impl std::fmt::Display for JoinTimingDiagnostics {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let mut parts = Vec::with_capacity(10);
        if let Some(v) = self.server_connect_ms {
            parts.push(format!("connect={v}ms"));
        }
        if let Some(v) = self.token_mint_ms {
            parts.push(format!("token={v}ms"));
        }
        if let Some(v) = self.server_acl_ms {
            parts.push(format!("acl={v:.1}ms"));
        }
        if let Some(v) = self.server_conflict_ms {
            parts.push(format!("conflict={v:.1}ms"));
        }
        if let Some(v) = self.server_mint_ms {
            parts.push(format!("mint={v:.1}ms"));
        }
        if let Some(v) = self.audio_prep_ms {
            parts.push(format!("prep={v}ms"));
        }
        if let Some(v) = self.media_connect_ms {
            parts.push(format!("media={v}ms"));
        }
        if let Some(v) = self.mic_publish_ms {
            parts.push(format!("mic={v}ms"));
        }
        if let Some(v) = self.time_to_enter_ms {
            parts.push(format!("enter={v}ms"));
        }
        if let Some(v) = self.total_ready_ms {
            parts.push(format!("ready={v}ms"));
        }
        if parts.is_empty() {
            f.write_str("none")
        } else {
            f.write_str(&parts.join(" "))
        }
    }
}

/// Speculative join token result returned alongside [`ConnectBundle`].
pub struct SpeculativeTokenFetch {
    pub channel_id: String,
    pub result: Result<
        (
            JoinTokenResponse,
            JoinTokenNodeRouting,
            TokenServerTiming,
            u64,
        ),
        ApiError,
    >,
}

/// Result of concurrently fetching control-plane connect state and launching
/// best-effort LiveKit SFU DNS/TCP pre-warm.
pub struct ConnectBundle {
    pub info: ServerInfo,
    pub server_caps: ServerCapabilities,
    pub channels_meta: ChannelsWithMetadata,
    pub presence: Vec<PresenceParticipant>,
    pub health_rtt_ms: u64,
    pub total_connect_ms: u64,
    pub speculative_token: Option<SpeculativeTokenFetch>,
}

/// Fetches server health, server info, channel tree + metadata, presence, and
/// an optional speculative auto-join token concurrently using `std::thread::scope`.
///
/// Kicks off non-blocking, bounded DNS/TCP pre-warm once `info.livekit_url` is
/// received without blocking connect or leaking credentials.
pub fn fetch_connect_bundle(
    client: &MumboApiClient,
    bookmark: &ServerBookmark,
    auto_join_channel_id: Option<&str>,
) -> Result<ConnectBundle, SessionError> {
    fetch_connect_bundle_with_auth(client, bookmark, auto_join_channel_id, None, None, None)
}

/// Concurrent control-plane connect bundle optionally carrying a pre-authenticated
/// Bearer access token and human-readable display identity so speculative join
/// never flashes Guest or leaks raw `usr_...` IDs.
pub fn fetch_connect_bundle_with_auth(
    client: &MumboApiClient,
    bookmark: &ServerBookmark,
    auto_join_channel_id: Option<&str>,
    auth_bearer: Option<&str>,
    auth_identity: Option<&str>,
    auth_display_name: Option<&str>,
) -> Result<ConnectBundle, SessionError> {
    fetch_connect_bundle_with_auth_and_mix_mode(
        client,
        bookmark,
        auto_join_channel_id,
        auth_bearer,
        auth_identity,
        auth_display_name,
        DownlinkAudioMode::Mixed,
    )
}

/// Concurrent control-plane connect bundle with an explicit user
/// `preferred_audio_mix_mode` forwarded to any speculative join token request.
pub fn fetch_connect_bundle_with_auth_and_mix_mode(
    client: &MumboApiClient,
    bookmark: &ServerBookmark,
    auto_join_channel_id: Option<&str>,
    auth_bearer: Option<&str>,
    auth_identity: Option<&str>,
    auth_display_name: Option<&str>,
    preferred_audio_mix_mode: DownlinkAudioMode,
) -> Result<ConnectBundle, SessionError> {
    let connect_start = Instant::now();
    let auto_join_target = auto_join_channel_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let display_name = auth_display_name
        .map(str::trim)
        .filter(|s| !s.is_empty() && !s.starts_with("usr_"))
        .map(str::to_string)
        .unwrap_or_else(|| {
            preferred_display_label_parts(
                Some(&bookmark.display_name),
                bookmark.saved_username.as_deref(),
                Some(&bookmark.identity),
                bookmark.auth_mode == BookmarkAuthMode::Guest,
            )
            .to_string()
        });
    let join_identity = auth_identity
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(bookmark.identity.as_str());

    let (health_res, info_res, channels_res, presence, speculative_token) =
        std::thread::scope(|scope| {
            let health_handle = scope.spawn(|| {
                let start = Instant::now();
                let res = client.health();
                let rtt = start.elapsed().as_millis() as u64;
                (res, rtt)
            });
            let info_handle = scope.spawn(|| {
                let res = client.server_info_with_capabilities();
                if let Ok((ref info, _)) = res {
                    let _ = spawn_livekit_prewarm(info.livekit_url.clone());
                }
                res
            });
            let channels_handle = scope.spawn(|| client.list_channels_with_metadata(None));
            let presence_handle = scope.spawn(|| client.list_presence().unwrap_or_default());
            let token_handle = auto_join_target.as_deref().map(|target_id| {
                let identity = join_identity.to_string();
                let display = display_name.clone();
                scope.spawn(move || {
                    let start = Instant::now();
                    let res = client
                        .request_join_token_with_timing_and_routing(
                            target_id,
                            &JoinTokenRequest {
                                identity,
                                display_name: display,
                                metadata: String::new(),
                                password: None,
                                passphrase: None,
                                preferred_audio_mix_mode: Some(preferred_audio_mix_mode),
                            },
                            auth_bearer,
                        )
                        .map(|(tok, routing, timing)| {
                            (tok, routing, timing, start.elapsed().as_millis() as u64)
                        });
                    SpeculativeTokenFetch {
                        channel_id: target_id.to_string(),
                        result: res,
                    }
                })
            });

            let health_out = health_handle
                .join()
                .unwrap_or_else(|_| (Err(ApiError::Transport("health task panicked".into())), 0));
            let info_out = info_handle
                .join()
                .unwrap_or_else(|_| Err(ApiError::Transport("server info task panicked".into())));
            let channels_out = channels_handle
                .join()
                .unwrap_or_else(|_| Err(ApiError::Transport("channels task panicked".into())));
            let presence_out = presence_handle.join().unwrap_or_default();
            let token_out = token_handle.and_then(|h| h.join().ok());
            (health_out, info_out, channels_out, presence_out, token_out)
        });

    let (health_status, health_rtt_ms) = health_res;
    let _ = health_status?;
    let (info, server_caps) = info_res?;
    let channels_meta = channels_res?;
    let total_connect_ms = connect_start.elapsed().as_millis() as u64;

    Ok(ConnectBundle {
        info,
        server_caps,
        channels_meta,
        presence,
        health_rtt_ms,
        total_connect_ms,
        speculative_token,
    })
}

/// Pure view-model readout for the Linux Audio Role & Software AEC3 settings
/// panel, replicating `docs/ui-reference/desktop-non-ducking-audio/README.md`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioRoleStatusReadout {
    pub role_description: String,
    pub backend_label: String,
    pub env_status: String,
    pub is_warning: bool,
    pub restart_required: bool,
    pub restart_hint: Option<String>,
    pub controls_enabled: bool,
}

/// Computes truthful, strictly redacted UI copy for the desktop audio role and
/// active AEC3 backend state (never exposes raw env values, paths, or tokens).
pub fn describe_audio_role_status(
    settings: &AudioSettings,
    status: &AudioRoleStatus,
    voice_connected: bool,
) -> AudioRoleStatusReadout {
    let hi_res = settings.hi_res_audio;
    let role_description = if hi_res {
        "Disabled while Hi-Res Audio is active (AEC, NS, and post-VAD AGC are bypassed)."
            .to_string()
    } else if settings.audio_role == AudioRole::NonDuckingMedia {
        "Uses in-app WebRTC software AEC3 / noise suppression so other apps keep full volume. Switch to OS System Call Mode to let PipeWire / PulseAudio handle call routing (may duck other apps)."
            .to_string()
    } else {
        "Uses PipeWire / PulseAudio system call mode. May duck other apps' audio (games, music, browsers) or switch Bluetooth headsets to HFP while in voice chat."
            .to_string()
    };

    let backend_label = if hi_res {
        "Bypassed (Hi-Res / Music Hi-Fi)".to_string()
    } else if !voice_connected && status.active_aec_mode == ActiveAecMode::None {
        if settings.audio_role == AudioRole::NonDuckingMedia {
            "Configured: WebRTC software AEC3 (non-ducking when connected)".to_string()
        } else {
            "Configured: OS system call mode (may duck other apps when connected)".to_string()
        }
    } else {
        match status.active_aec_mode {
            ActiveAecMode::SoftwareAec3 if status.effective_echo_cancellation => {
                if settings.audio_role == AudioRole::NonDuckingMedia {
                    "Active backend: WebRTC software AEC3 (non-ducking)".to_string()
                } else {
                    "Active backend: WebRTC software AEC3".to_string()
                }
            }
            ActiveAecMode::Hardware if status.effective_echo_cancellation => {
                "Active backend: Hardware AEC".to_string()
            }
            _ => "Active backend: Processing bypassed".to_string(),
        }
    };

    let (env_status, restart_required, restart_hint, env_warning) =
        match status.applied_mechanism.as_str() {
            "linux_pre_adm_env" => (
                "PipeWire/PulseAudio role: non-ducking pre-ADM env applied".to_string(),
                false,
                None,
                false,
            ),
            "linux_pre_adm_env_user_override" => (
                "PipeWire/PulseAudio role: user env override preserved (may duck other apps)"
                    .to_string(),
                false,
                None,
                true,
            ),
            "linux_pre_adm_env_missing" => (
                "PipeWire/PulseAudio role: pre-ADM env missing".to_string(),
                true,
                Some(
                    "Audio subsystem initialized without non-ducking env vars. Restart Mumbo to apply Non-Ducking Media."
                        .to_string(),
                ),
                true,
            ),
            "linux_pre_adm_env_pending" => (
                "PipeWire/PulseAudio role: pending first audio init".to_string(),
                false,
                None,
                false,
            ),
            "system_call_mode" if status.linux_pre_adm_env_applied => (
                "OS system call mode selected after pre-ADM init".to_string(),
                true,
                Some(
                    "Non-ducking env vars were already locked in at startup. Restart Mumbo to switch PipeWire/PulseAudio to OS System Call Mode."
                        .to_string(),
                ),
                true,
            ),
            "system_call_mode" => (
                "OS system call mode active (may duck other apps)".to_string(),
                false,
                None,
                true,
            ),
            "wasapi_endpoint_pinned" => (
                "Non-ducking endpoint pinned".to_string(),
                false,
                None,
                false,
            ),
            "wasapi_default_unpinned" => (
                "Non-ducking default requested (endpoint not yet pinned)".to_string(),
                false,
                None,
                true,
            ),
            _ if settings.audio_role == AudioRole::NonDuckingMedia => (
                "PipeWire/PulseAudio role: non-ducking default (pending audio init)".to_string(),
                false,
                None,
                false,
            ),
            _ => (
                "OS system call mode (may duck other apps)".to_string(),
                false,
                None,
                true,
            ),
        };

    let role_mismatch = settings.audio_role == AudioRole::NonDuckingMedia
        && (status.audio_role == AudioRole::SystemCallMode
            || (voice_connected
                && status.effective_echo_cancellation
                && status.active_aec_mode == ActiveAecMode::Hardware));

    AudioRoleStatusReadout {
        role_description,
        backend_label,
        env_status,
        is_warning: !hi_res && (env_warning || role_mismatch),
        restart_required,
        restart_hint,
        controls_enabled: !hi_res,
    }
}

/// Snapshot of state consumed by GTK4 views and tests.
#[derive(Debug, Clone, PartialEq)]
pub struct SessionSnapshot {
    pub is_connected: bool,
    pub server_info: Option<ServerInfo>,
    pub server_capabilities: ServerCapabilities,
    pub latency_ms: Option<u64>,
    pub bookmarks: Vec<ServerBookmark>,
    pub recent_bookmarks: Vec<ServerBookmark>,
    pub last_ping_ms: HashMap<String, u64>,
    pub server_probes: HashMap<String, ServerProbeSnapshot>,
    pub flat_channels: Vec<FlatChannelEntry>,
    pub channel_capabilities: HashMap<String, ChannelCapabilities>,
    pub channel_node_routing: HashMap<String, ChannelNodeRouting>,
    pub active_routing: ActiveSplitRoutingSnapshot,
    pub admin_media_nodes: Vec<MediaNode>,
    pub can_edit_media_nodes: bool,
    pub channel_move_permissions: HashMap<String, bool>,
    pub participant_avatar_urls: HashMap<String, Option<String>>,
    pub can_moderate_participants: bool,
    pub search_query: String,
    pub selected_channel_id: Option<String>,
    pub active_channel_id: Option<String>,
    pub voice_state: VoiceConnectionState,
    pub is_muted: bool,
    pub is_deafened: bool,
    pub is_transmitting: bool,
    pub transmit_mode: TransmitMode,
    pub loopback: LoopbackState,
    pub loopback_disabled_reason: Option<String>,
    pub loopback_error: Option<String>,
    pub workspace_page: WorkspacePage,
    pub preferences_tab: Option<PreferencesTab>,
    pub local_mic_preview_active: bool,
    pub local_mic_preview_level: f32,
    pub local_audio_level: f32,
    pub local_input_monitor_level: f32,
    pub local_input_monitor_dbfs: f32,
    pub mic_preview_error: Option<String>,
    pub ptt_active: bool,
    pub local_processor_active: bool,
    pub local_gate_open: bool,
    pub local_speaking: bool,
    pub mixer_tracks: Vec<MixerTrackState>,
    pub remote_mixer_tracks: Vec<RemoteMixerTrackState>,
    pub selected_mixer_track: usize,
    pub audio_settings: AudioSettings,
    pub audio_role: AudioRole,
    pub audio_role_status: AudioRoleStatus,
    pub downlink_audio: DownlinkAudioStatusSnapshot,
    pub user_audio_settings: HashMap<String, UserAudioSetting>,
    pub messages: Vec<ChannelMessage>,
    pub ptt_backend: PttBackend,
    pub ptt_hotkey: GlobalHotkeyBinding,
    pub presence: Vec<PresenceParticipant>,
    pub local_participants: Vec<ParticipantState>,
    pub switch_status: ChannelSwitchStatus,
    pub switch_target_channel_name: Option<String>,
    pub is_refreshing: bool,
    pub last_join_timing: JoinTimingDiagnostics,
    pub live_streams_by_channel: HashMap<String, Vec<LiveStream>>,
    pub live_config_by_channel: HashMap<String, ChannelLiveConfig>,
    pub watched_stream_id: Option<String>,
    pub subscribed_stream_ids: Vec<String>,
    pub auto_watch_live: bool,
    pub stream_audio_overrides: HashMap<String, f32>,
    /// Sanitized boolean indicator only — raw `stream_key` / `whip_url` never leave `EphemeralWhipSession`.
    pub has_ephemeral_whip_session: bool,
    pub live_tracks: LiveTracksSnapshot,
    pub live_error: Option<String>,
    pub channel_unread_counts: HashMap<String, u64>,
    pub channel_mention_counts: HashMap<String, u64>,
    pub direct_unread_counts: HashMap<String, u64>,
    pub direct_conversations: Vec<DirectConversation>,
    pub active_direct_target: Option<ActiveDirectTarget>,
    pub direct_messages: Vec<ChannelMessage>,
    pub dm_section_expanded: bool,
    pub ignored_identities: HashSet<String>,
    pub channel_read_cursors: HashMap<String, Vec<ReadCursor>>,
    pub direct_peer_receipts: HashMap<String, PeerReadReceipt>,
    pub social_aliases: HashMap<String, String>,
    pub active_typers: Vec<TypingUpdatedPayload>,
    pub session_scope_generation: u64,
    pub event_sequence_applied: u64,
    pub server_key: String,
    pub local_identity: Option<String>,
    pub auth_summary: Option<ResolvedIdentitySummary>,
    pub active_join_token_identity: Option<String>,
    pub direct_message_requires_account: bool,
    pub credential_store_fallback_notice: Option<String>,
    pub hydrated_identities: HashMap<String, ResolvedIdentitySummary>,
    pub hydrated_locked_urls: HashSet<String>,
    pub remembered_password_urls: HashSet<String>,
    pub account_password_owners: HashMap<String, String>,
    pub active_has_remembered_password: bool,
}

impl SessionSnapshot {
    /// Returns `true` when authenticated as a non-guest server account.
    pub fn is_signed_in_account(&self) -> bool {
        self.auth_summary.as_ref().is_some_and(|s| !s.is_guest)
    }

    /// Returns `true` when the credential store is transiently locked for a cached identity.
    pub fn is_credential_store_locked(&self) -> bool {
        self.auth_summary
            .as_ref()
            .is_some_and(|s| s.is_credential_store_locked)
    }

    /// Returns the unread message count for `channel_id`.
    pub fn channel_unread_count(&self, channel_id: &str) -> u64 {
        self.channel_unread_counts
            .get(channel_id)
            .copied()
            .unwrap_or(0)
    }

    /// Returns the unread `@` mention count for `channel_id`.
    pub fn channel_mention_count(&self, channel_id: &str) -> u64 {
        self.channel_mention_counts
            .get(channel_id)
            .copied()
            .unwrap_or(0)
    }

    /// Returns total unread direct messages across all conversations.
    pub fn total_direct_unread_count(&self) -> u64 {
        let mut total = 0u64;
        for (peer, count) in &self.direct_unread_counts {
            if !self.ignored_identities.contains(peer) {
                total = total.saturating_add(*count);
            }
        }
        if total == 0 {
            for conv in &self.direct_conversations {
                if !self.ignored_identities.contains(&conv.peer_identity) {
                    total = total.saturating_add(conv.unread_count as u64);
                }
            }
        }
        total
    }

    /// Returns `true` when `identity` is in the local ignore list.
    pub fn is_ignored(&self, identity: &str) -> bool {
        self.ignored_identities.contains(identity.trim())
    }

    /// Returns the active timeline messages strictly separated between channel
    /// and dedicated 1:1 DM thread.
    pub fn current_timeline_messages(&self) -> &[ChannelMessage] {
        if self.active_direct_target.is_some() {
            &self.direct_messages
        } else {
            &self.messages
        }
    }

    /// Returns the display name of the currently selected channel (for `"Back to #<Channel>"`).
    pub fn active_channel_name(&self) -> String {
        if let Some(ch_id) = self.selected_channel_id.as_deref() {
            if let Some(entry) = self.flat_channels.iter().find(|e| e.channel.id == ch_id) {
                let name = entry.channel.name.trim();
                if !name.is_empty() {
                    return name.to_string();
                }
            }
        }
        "General".to_string()
    }

    /// Returns `true` when `identity` appears online in server presence.
    pub fn is_identity_online(&self, identity: &str) -> bool {
        let id = identity.trim();
        !id.is_empty() && self.presence.iter().any(|p| p.identity.trim() == id)
    }

    /// Returns whether the caller holds `move` ACL permission on `channel_id`
    /// (`false` when omitted by older servers).
    pub fn channel_can_move(&self, channel_id: &str) -> bool {
        self.channel_move_permissions
            .get(channel_id)
            .copied()
            .unwrap_or(false)
    }

    /// Returns the optional avatar URL for `identity` (`None` until served).
    pub fn participant_avatar_url(&self, identity: &str) -> Option<&str> {
        self.participant_avatar_urls
            .get(identity)
            .and_then(|u| u.as_deref())
    }

    /// Returns whether the local user may move `identity` from
    /// `source_channel_id` to `target_channel_id`.
    pub fn can_move_participant(
        &self,
        identity: &str,
        source_channel_id: &str,
        target_channel_id: &str,
    ) -> bool {
        resolve_participant_move_action(
            self.local_identity.as_deref(),
            identity,
            source_channel_id,
            target_channel_id,
            self.can_moderate_participants,
            &self.channel_move_permissions,
        )
        .is_ok()
    }

    /// Returns whether `identity` can be moved to at least one other channel.
    pub fn can_move_any_participant(&self, identity: &str, source_channel_id: &str) -> bool {
        self.flat_channels
            .iter()
            .any(|entry| self.can_move_participant(identity, source_channel_id, &entry.channel.id))
    }

    /// Counts distinct non-self readers whose cursor covers `message` in `channel_id`.
    pub fn channel_read_cursor_summary(&self, channel_id: &str, message: &ChannelMessage) -> usize {
        let Some(cursors) = self.channel_read_cursors.get(channel_id) else {
            return 0;
        };
        let Some(msg_id) = message.server_id.as_deref() else {
            return 0;
        };
        let excluded = self.local_identity.as_deref().map(str::trim);
        let mut readers = HashSet::new();
        for cursor in cursors {
            let reader = cursor.identity.trim();
            if reader.is_empty() || Some(reader) == excluded {
                continue;
            }
            if read_cursor_covers_message(
                &cursor.last_read_message_id,
                cursor.last_read_seq,
                msg_id,
                message.seq,
            ) {
                readers.insert(reader);
            }
        }
        readers.len()
    }

    fn presence_display_names_for_channel(&self, channel_id: &str) -> HashMap<String, String> {
        let mut names = HashMap::new();
        for p in &self.presence {
            let id = p.identity.trim();
            if id.is_empty() {
                continue;
            }
            if let Some(name) = normalize_optional_string(Some(&p.display_name)) {
                if p.channel_id == channel_id || !names.contains_key(id) {
                    names.insert(id.to_string(), name);
                }
            }
        }
        names
    }

    fn history_sender_names(&self) -> HashMap<String, String> {
        let mut names = HashMap::new();
        for msg in self.messages.iter().rev() {
            if msg.is_system {
                continue;
            }
            let id = msg.sender_identity.trim();
            if id.is_empty() || names.contains_key(id) {
                continue;
            }
            if let Some(name) = normalize_optional_string(Some(&msg.sender_display_name)) {
                names.insert(id.to_string(), name);
            }
        }
        names
    }

    fn to_core_chat_message(msg: &ChannelMessage) -> Option<ChatMessage> {
        let server_id = msg.server_id.as_deref()?.trim();
        if server_id.is_empty() {
            return None;
        }
        Some(ChatMessage {
            id: server_id.to_string(),
            seq: msg.seq.unwrap_or(0),
            client_msg_id: msg.client_msg_id.clone().unwrap_or_default(),
            scope: if msg.is_direct {
                MessageScope::Direct
            } else {
                MessageScope::Channel
            },
            channel_id: Some(msg.channel_id.clone()),
            sender_identity: msg.sender_identity.clone(),
            sender_display_name: normalize_optional_string(Some(&msg.sender_display_name)),
            recipient_identity: msg.direct_peer.clone(),
            body: msg.body.clone(),
            format: MessageFormat::Plain,
            reply_to_id: msg.reply_to_id.clone(),
            tree_root_id: None,
            attachment_ids: msg.attachment_ids.clone(),
            mention_identities: msg.mention_identities.clone(),
            mention_all: !msg.is_direct && msg.mention_all,
            created_at: msg.timestamp_label.clone(),
            edited_at: msg.edited_at.clone(),
            deleted_at: msg.deleted_at.clone(),
            reactions: msg.reactions.clone(),
        })
    }

    fn enriched_channel_cursors(
        &self,
        channel_id: &str,
        presence_names: &HashMap<String, String>,
        history_names: &HashMap<String, String>,
        exclude_local: bool,
    ) -> Vec<ReadCursor> {
        let Some(raw) = self.channel_read_cursors.get(channel_id) else {
            return Vec::new();
        };
        let local_id = self.local_identity.as_deref().map(str::trim);
        raw.iter()
            .filter(|c| {
                let id = c.identity.trim();
                !id.is_empty() && (!exclude_local || Some(id) != local_id)
            })
            .map(|c| {
                let mut clone = c.clone();
                let resolved = resolve_reader_display_name(
                    &clone.identity,
                    clone.display_name.as_deref(),
                    &self.social_aliases,
                    presence_names,
                    history_names,
                );
                clone.display_name = Some(resolved);
                clone
            })
            .collect()
    }

    /// Resolves a reader display name via the 5-step Apple `#562` fallback chain.
    pub fn resolved_reader_display_name(
        &self,
        channel_id: &str,
        identity: &str,
        cursor_display_name: Option<&str>,
    ) -> String {
        let presence_names = self.presence_display_names_for_channel(channel_id);
        let history_names = self.history_sender_names();
        resolve_reader_display_name(
            identity,
            cursor_display_name,
            &self.social_aliases,
            &presence_names,
            &history_names,
        )
    }

    /// Computes per-message watermark reader lists using `mumbo_core::watermark_readers_by_message`
    /// with the 5-step display-name fallback applied. Local user is excluded from watermark stacks.
    pub fn watermark_readers_by_message(
        &self,
        channel_id: &str,
    ) -> HashMap<String, Vec<ReadCursor>> {
        let presence_names = self.presence_display_names_for_channel(channel_id);
        let history_names = self.history_sender_names();
        let enriched =
            self.enriched_channel_cursors(channel_id, &presence_names, &history_names, true);
        if enriched.is_empty() {
            return HashMap::new();
        }
        let core_messages: Vec<ChatMessage> = self
            .messages
            .iter()
            .filter(|m| {
                !m.is_system && !m.is_direct && m.channel_id == channel_id && m.seq.is_some()
            })
            .filter_map(Self::to_core_chat_message)
            .collect();
        let mut by_msg: HashMap<String, Vec<ReadCursor>> =
            watermark_readers_by_message(&core_messages, &enriched)
                .into_iter()
                .map(|(k, v)| (k, v.into_iter().cloned().collect()))
                .collect();

        // Fallback for legacy messages with `seq == None`: match exact `last_read_message_id`.
        let legacy_ids: HashSet<&str> = self
            .messages
            .iter()
            .filter(|m| {
                !m.is_system && !m.is_direct && m.channel_id == channel_id && m.seq.is_none()
            })
            .filter_map(|m| m.server_id.as_deref())
            .collect();
        if !legacy_ids.is_empty() {
            for cursor in &enriched {
                if cursor.last_read_seq.is_some() {
                    continue;
                }
                let mid = cursor.last_read_message_id.trim();
                if legacy_ids.contains(mid)
                    && !self.messages.iter().any(|m| {
                        m.server_id.as_deref() == Some(mid)
                            && m.sender_identity.trim() == cursor.identity.trim()
                    })
                {
                    by_msg
                        .entry(mid.to_string())
                        .or_default()
                        .push(cursor.clone());
                }
            }
        }
        by_msg
    }

    /// Builds a [`ReaderInspectorModel`] for any sent channel or direct message.
    pub fn reader_inspector_model(&self, message: &ChannelMessage) -> ReaderInspectorModel {
        let Some(server_id) = message
            .server_id
            .as_deref()
            .filter(|s| !s.trim().is_empty())
        else {
            return if message.is_direct {
                build_direct_reader_inspector_model(None)
            } else {
                ReaderInspectorModel {
                    readers: Vec::new(),
                    unread_participants: Vec::new(),
                    is_direct_message: false,
                }
            };
        };
        let presence_names = self.presence_display_names_for_channel(&message.channel_id);
        let history_names = self.history_sender_names();

        if message.is_direct {
            let peer_reader = message.direct_peer.as_deref().and_then(|peer| {
                let receipt = self.direct_peer_receipts.get(peer)?;
                if !read_cursor_covers_message(
                    &receipt.last_read_message_id,
                    receipt.last_read_seq,
                    server_id,
                    message.seq,
                ) {
                    return None;
                }
                let display_name = resolve_reader_display_name(
                    &receipt.identity,
                    receipt.display_name.as_deref(),
                    &self.social_aliases,
                    &presence_names,
                    &history_names,
                );
                Some(ReaderRowModel {
                    identity: receipt.identity.clone(),
                    display_name,
                    has_avatar: receipt.has_avatar,
                    avatar_etag: receipt.avatar_etag.clone(),
                    read_at: receipt.updated_at.clone(),
                })
            });
            return build_direct_reader_inspector_model(peer_reader);
        }

        let Some(core_msg) = Self::to_core_chat_message(message) else {
            return ReaderInspectorModel {
                readers: Vec::new(),
                unread_participants: Vec::new(),
                is_direct_message: false,
            };
        };
        let enriched = self.enriched_channel_cursors(
            &message.channel_id,
            &presence_names,
            &history_names,
            false,
        );
        let member_ids: Vec<String> = self
            .presence
            .iter()
            .filter(|p| p.channel_id == message.channel_id)
            .map(|p| p.identity.clone())
            .collect();
        build_channel_reader_inspector_model(
            &core_msg,
            &enriched,
            &member_ids,
            self.local_identity.as_deref(),
            &self.social_aliases,
            &presence_names,
            &history_names,
        )
    }

    /// Computes a stable signature of all message read-receipt metadata (reader identities,
    /// resolved display names, avatar flags/etags, timestamps, DM receipt metadata, and locale)
    /// so UI incremental refreshes never stall when only profile metadata or timestamps change.
    pub fn messages_read_receipt_signature(&self, locale: ReaderLocale) -> String {
        let mut sig = format!("{}|", locale.code());
        let watermarks = self
            .selected_channel_id
            .as_deref()
            .map(|ch| self.watermark_readers_by_message(ch))
            .unwrap_or_default();
        let presence_names = self
            .selected_channel_id
            .as_deref()
            .map(|ch| self.presence_display_names_for_channel(ch))
            .unwrap_or_default();
        let history_names = self.history_sender_names();

        for msg in &self.messages {
            sig.push_str(&msg.id.to_string());
            sig.push(':');
            if let Some(ref sid) = msg.server_id {
                sig.push_str(sid);
            }
            sig.push(':');
            sig.push_str(&msg.attachment_ids.len().to_string());
            sig.push(':');
            sig.push_str(
                &self
                    .channel_read_cursor_summary(&msg.channel_id, msg)
                    .to_string(),
            );
            if msg.is_direct {
                if let Some(peer) = msg.direct_peer.as_deref() {
                    if let Some(receipt) = self.direct_peer_receipts.get(peer) {
                        let resolved = resolve_reader_display_name(
                            &receipt.identity,
                            receipt.display_name.as_deref(),
                            &self.social_aliases,
                            &presence_names,
                            &history_names,
                        );
                        sig.push_str("|dm:");
                        sig.push_str(&receipt.identity);
                        sig.push(':');
                        sig.push_str(&resolved);
                        sig.push(':');
                        sig.push_str(&receipt.last_read_message_id);
                        sig.push(':');
                        sig.push_str(
                            &receipt
                                .last_read_seq
                                .map(|s| s.to_string())
                                .unwrap_or_default(),
                        );
                        sig.push(':');
                        sig.push_str(receipt.updated_at.as_deref().unwrap_or(""));
                        sig.push(':');
                        sig.push_str(&format!("{:?}", receipt.has_avatar));
                        sig.push(':');
                        sig.push_str(receipt.avatar_etag.as_deref().unwrap_or(""));
                    }
                }
            } else if let Some(sid) = msg.server_id.as_deref() {
                if let Some(readers) = watermarks.get(sid) {
                    sig.push_str("|wm:");
                    for r in readers {
                        sig.push_str(&r.identity);
                        sig.push('=');
                        sig.push_str(r.display_name.as_deref().unwrap_or(""));
                        sig.push('=');
                        sig.push_str(&format!("{:?}", r.has_avatar));
                        sig.push('=');
                        sig.push_str(r.avatar_etag.as_deref().unwrap_or(""));
                        sig.push('=');
                        sig.push_str(&r.updated_at);
                        sig.push(';');
                    }
                }
            }
            sig.push(',');
        }
        sig
    }

    /// Returns `true` when the DM peer's read receipt covers `message`.
    pub fn is_direct_message_read_by_peer(
        &self,
        peer_identity: &str,
        message: &ChannelMessage,
    ) -> bool {
        let Some(receipt) = self.direct_peer_receipts.get(peer_identity) else {
            return false;
        };
        let Some(msg_id) = message.server_id.as_deref() else {
            return false;
        };
        read_cursor_covers_message(
            &receipt.last_read_message_id,
            receipt.last_read_seq,
            msg_id,
            message.seq,
        )
    }
    /// Returns the human-readable channel display name for the active/last
    /// switch target, never falling back to raw LiveKit `room_name` slugs.
    pub fn switch_target_display_name(&self) -> Option<&str> {
        if let Some(target_id) = self.switch_status.target_channel_id.as_deref() {
            if let Some(entry) = self
                .flat_channels
                .iter()
                .find(|e| e.channel.id == target_id)
            {
                let name = entry.channel.name.trim();
                if !name.is_empty() {
                    return Some(name);
                }
            }
        }
        self.switch_target_channel_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
    }
    /// Returns E2EE and media-ACL badges for `channel_id`, defaulting cleanly
    /// when a server omits optional capability fields.
    pub fn channel_badges(&self, channel_id: &str) -> Vec<ChannelBadge> {
        self.channel_capabilities
            .get(channel_id)
            .map(channel_badges)
            .unwrap_or_default()
    }

    /// Returns per-user local audio settings for `identity`, defaulting to `100%` unmuted.
    pub fn user_audio_setting(&self, identity: &str) -> UserAudioSetting {
        self.user_audio_settings
            .get(identity)
            .copied()
            .unwrap_or_default()
    }

    /// Returns `true` when `identity` has at least one enabled local effect on `remoteUser:<id>`.
    pub fn remote_user_has_enabled_effects(&self, identity: &str) -> bool {
        self.remote_mixer_tracks
            .iter()
            .find(|t| t.identity == identity)
            .is_some_and(|t| t.enabled_effect_count > 0)
    }

    /// Resolves Preferences -> Audio `Downlink Audio Mode` picker state from this snapshot.
    pub fn downlink_audio_picker_state(&self) -> DownlinkAudioPickerState {
        let in_voice = matches!(self.voice_state, VoiceConnectionState::Connected { .. })
            && self.active_channel_id.is_some();
        let server_supports = self.server_capabilities.supports_server_audio_mix()
            || self
                .server_info
                .as_ref()
                .and_then(|i| i.capabilities.as_ref())
                .is_some_and(|c| c.server_audio_mix)
            || self.downlink_audio.server_supports_audio_mix;
        let is_e2ee = self.downlink_audio.is_e2ee_channel
            || self
                .active_channel_id
                .as_deref()
                .is_some_and(|id| self.channel_is_e2ee(id));
        DownlinkAudioPickerState::resolve(
            self.audio_settings.preferred_downlink_audio_mode,
            &self.downlink_audio,
            self.is_connected,
            in_voice,
            server_supports,
            is_e2ee,
        )
    }

    /// Resolves per-user `Server Mix` / `Split Track · Local FX` control state from this snapshot.
    pub fn per_user_audio_mix_control_state(&self, identity: &str) -> PerUserAudioMixControlState {
        let in_voice = matches!(self.voice_state, VoiceConnectionState::Connected { .. })
            && self.active_channel_id.is_some();
        let server_supports = self.server_capabilities.supports_server_audio_mix()
            || self
                .server_info
                .as_ref()
                .and_then(|i| i.capabilities.as_ref())
                .is_some_and(|c| c.server_audio_mix)
            || self.downlink_audio.server_supports_audio_mix;
        let is_e2ee = self.downlink_audio.is_e2ee_channel
            || self
                .active_channel_id
                .as_deref()
                .is_some_and(|id| self.channel_is_e2ee(id));
        let setting = self.user_audio_setting(identity);
        PerUserAudioMixControlState::resolve(
            identity,
            &self.downlink_audio,
            self.audio_settings.preferred_downlink_audio_mode,
            self.is_connected,
            in_voice,
            server_supports,
            is_e2ee,
            setting.manual_split,
            self.remote_user_has_enabled_effects(identity),
        )
    }

    /// Counts deduplicated active participants currently in `channel_id`
    /// combining control-plane SSE presence and local voice state (excluding `mumbo-mixer`).
    pub fn channel_participant_count(&self, channel_id: &str) -> usize {
        let mut seen: HashSet<&str> = HashSet::new();
        for p in &self.presence {
            if p.channel_id == channel_id
                && !is_hidden_mixer_participant(&p.identity, DEFAULT_MIXER_IDENTITY)
            {
                seen.insert(p.identity.as_str());
            }
        }
        if self.active_channel_id.as_deref() == Some(channel_id) {
            for p in &self.local_participants {
                if !is_hidden_mixer_participant(&p.identity, DEFAULT_MIXER_IDENTITY) {
                    seen.insert(p.identity.as_str());
                }
            }
        }
        seen.len()
    }

    /// Returns tracked live streams for `channel_id`.
    pub fn channel_live_streams(&self, channel_id: &str) -> &[LiveStream] {
        self.live_streams_by_channel
            .get(channel_id)
            .map(Vec::as_slice)
            .unwrap_or(&[])
    }

    /// Counts active (`pending` / `buffering` / `live`) streams in `channel_id`.
    pub fn channel_live_count(&self, channel_id: &str) -> usize {
        self.channel_live_streams(channel_id)
            .iter()
            .filter(|s| s.status.is_active())
            .count()
    }

    /// Returns `true` when `channel_id` has E2EE enabled according to either
    /// channel capabilities or `GET /live`.
    pub fn channel_is_e2ee(&self, channel_id: &str) -> bool {
        self.live_config_by_channel
            .get(channel_id)
            .is_some_and(|c| c.e2ee_enabled)
            || self
                .channel_capabilities
                .get(channel_id)
                .is_some_and(|c| c.e2ee_enabled)
    }

    /// Returns `true` when voice transport is actively connected or connecting.
    pub fn is_voice_connected(&self) -> bool {
        matches!(self.voice_state, VoiceConnectionState::Connected { .. })
    }

    /// Returns optional server-advertised attachment retention period (seconds).
    pub fn attachment_retention_seconds(&self) -> Option<i64> {
        self.server_capabilities
            .retention_policy
            .as_ref()
            .map(|p| p.attachment_retention_seconds)
    }

    /// Returns `true` when WHIP ingress creation is available and allowed on `channel_id`.
    pub fn channel_whip_available(&self, channel_id: &str) -> bool {
        if self.channel_is_e2ee(channel_id) {
            return false;
        }
        self.live_config_by_channel
            .get(channel_id)
            .map(|c| c.whip_available)
            .unwrap_or(true)
    }

    /// Returns parsed per-channel media node bindings (defaulting to empty/default node).
    pub fn channel_node_routing(&self, channel_id: &str) -> ChannelNodeRouting {
        self.channel_node_routing
            .get(channel_id)
            .cloned()
            .unwrap_or_default()
    }

    /// Returns the split-node badge label for `channel_id` when split routing applies.
    pub fn split_node_badge_label(&self, channel_id: &str) -> Option<String> {
        if self.active_channel_id.as_deref() == Some(channel_id) {
            if let Some(label) = self.active_routing.split_badge_label() {
                return Some(label);
            }
        }
        self.live_config_by_channel
            .get(channel_id)
            .and_then(ChannelLiveConfig::split_badge_label)
    }
}

/// Session state manager shared by headless tests and the GTK4 UI.
pub struct MumboSessionState {
    voice: Box<dyn VoiceTransport>,
    http_transport: Option<Arc<dyn HttpTransport>>,
    probe_http_transport: Arc<dyn HttpTransport>,
    api_client: Option<MumboApiClient>,
    bookmarks: Vec<ServerBookmark>,
    recent_bookmarks: Vec<ServerBookmark>,
    last_ping_ms: HashMap<String, u64>,
    server_probes: HashMap<String, ServerProbeSnapshot>,
    server_probe_generations: HashMap<String, u64>,
    server_health_generations: HashMap<String, u64>,
    server_probe_recovery_last_ms: HashMap<String, u64>,
    server_probe_pending_recovery: HashSet<String>,
    active_bookmark: Option<ServerBookmark>,
    server_info: Option<ServerInfo>,
    server_capabilities: ServerCapabilities,
    channels: Vec<Channel>,
    channel_capabilities: HashMap<String, ChannelCapabilities>,
    channel_node_routing: HashMap<String, ChannelNodeRouting>,
    active_node_routing: JoinTokenNodeRouting,
    active_stream_role: Option<LiveStreamTokenRole>,
    split_stream_error: Option<String>,
    admin_media_nodes: Vec<MediaNode>,
    channel_move_permissions: HashMap<String, bool>,
    participant_avatar_urls: HashMap<String, Option<String>>,
    can_moderate_participants: bool,
    /// Optional moderator/admin bearer token held strictly in memory for
    /// `#532` move fallback. Never logged, persisted, or exposed in snapshots.
    admin_bearer_token: Option<String>,
    channel_tree: Vec<ChannelNode>,
    flat_channels: Vec<FlatChannelEntry>,
    presence: Vec<PresenceParticipant>,
    search_query: String,
    selected_channel_id: Option<String>,
    latency_ms: Option<u64>,
    is_connected: bool,
    transmit_mode: TransmitMode,
    audio_settings: AudioSettings,
    user_audio_settings: HashMap<String, UserAudioSetting>,
    persisted_user_audio_by_server: HashMap<String, HashMap<String, UserAudioSetting>>,
    audio_preferences_path: Option<PathBuf>,
    remote_user_effects: BTreeMap<String, Vec<RemoteUserEffect>>,
    next_remote_effect_id: u64,
    audio_mix_origin: Instant,
    audio_mix_session_gen: u64,
    audio_mix_room_active: bool,
    audio_mix_is_e2ee_channel: bool,
    audio_mix_server_supported_for_room: bool,
    audio_mix_mixer_healthy: bool,
    audio_mix_mode_switch_in_flight: bool,
    audio_mix_sample_rate_hz: u32,
    audio_mix_channels: u8,
    audio_mix_pending_splits: BTreeSet<String>,
    audio_mix_failed_speakers: BTreeMap<String, String>,
    audio_mix_pending_push: Option<PendingAudioMixPush>,
    audio_mix_pending_delete: bool,
    audio_mix_network_in_flight: bool,
    audio_mix_pending_server_revisions: Vec<(u64, u64)>,
    audio_mix_next_ack_poll_ms: Option<u64>,
    audio_mix_known_remote_participants: BTreeSet<String>,
    audio_mix_coordinator_speakers: BTreeSet<String>,
    audio_mix_last_ack_timeout_count: u64,
    active_join_token_expires_at_ms: Option<i64>,
    active_join_token_refresh_in_flight: bool,
    active_join_token_refresh_failures: u32,
    active_join_token_refresh_retry_after_ms: Option<i64>,
    messages_by_channel: HashMap<String, Vec<ChannelMessage>>,
    next_message_id: u64,
    /// Active LiveKit join JWT held strictly in memory for authenticated
    /// attachment/message API calls. Never logged, persisted, or included in
    /// snapshots or cache keys.
    active_join_token: Option<String>,
    /// Server-confirmed identity returned alongside `active_join_token`.
    active_join_token_identity: Option<String>,
    /// Credential storage abstraction (Secret Service via `secret-tool`, falling
    /// back cleanly to in-memory with a non-blocking UI notice).
    credential_store: Arc<dyn SecureCredentialStore>,
    /// Non-blocking notice surfaced when persistent keyring storage is unavailable.
    credential_store_fallback_notice: Option<String>,
    /// Non-secret owner binding (`canonical_url -> normalized_username`) ensuring
    /// a single-slot remembered password is never used for a different account.
    account_password_owners: HashMap<String, String>,
    /// Non-secret set of canonical URLs confirmed to have a saved `account_password`.
    remembered_password_urls: HashSet<String>,
    /// Secret-free hydrated identity summaries displayed on Welcome Hub.
    hydrated_identities: HashMap<String, ResolvedIdentitySummary>,
    /// Canonical URLs whose startup hydration hit `InteractionNotAllowed`.
    hydrated_locked_urls: HashSet<String>,
    /// Optional path to `$XDG_CONFIG_HOME/mumbo/bookmarks.json` (set at GUI startup).
    bookmarks_path: Option<PathBuf>,
    /// Monotonic generation bumped on every connect attempt, disconnect, and sign-out
    /// so stale in-flight connect workers never write back tokens/passwords.
    connect_generation: u64,
    /// Injectable unix-ms clock for deterministic token expiry/refresh tests.
    now_provider: Arc<dyn Fn() -> i64 + Send + Sync>,
    /// Session-scoped cache preventing silent Guest downgrade on transient lock.
    resolved_identity_cache: ResolvedIdentityCache,
    /// Strictly secret-free summary of the active server account (or lock-preserved cache).
    active_auth_summary: Option<ResolvedIdentitySummary>,
    /// Set when DM send returns HTTP `403 account_required`.
    direct_message_requires_account: bool,
    /// Monotonic generation bumped on connect/disconnect/auth/logout mutations.
    auth_generation: u64,
    active_voice_url: Option<String>,
    switch_generation: u64,
    active_switch_transport_gen: u64,
    switch_status: ChannelSwitchStatus,
    switch_target_channel_name: Option<String>,
    is_refreshing: bool,
    last_join_timing: JoinTimingDiagnostics,
    switch_started_at: Option<Instant>,
    pending_attachments: Vec<PendingAttachmentItem>,
    attachment_metadata: HashMap<String, AttachmentResponse>,
    ptt_controller: PttHotkeyController,
    latest_toast: Option<ToastMessage>,
    connection_epoch: u64,
    active_loopback_session_id: Option<String>,
    loopback_error: Option<String>,
    loopback_generation: u64,
    workspace_page: WorkspacePage,
    preferences_tab: Option<PreferencesTab>,
    mic_preview_error: Option<String>,
    ptt_button_held: bool,
    local_processor_active: bool,
    local_gate_open_override: Option<bool>,
    mixer_tracks: Vec<MixerTrackState>,
    selected_mixer_track: usize,
    voice_ai: Box<dyn crate::voice_ai::VoiceAiBackend>,
    live_streams_by_channel: HashMap<String, Vec<LiveStream>>,
    live_config_by_channel: HashMap<String, ChannelLiveConfig>,
    watched_stream_id: Option<String>,
    subscribed_stream_ids: Vec<String>,
    auto_watch_live: bool,
    stream_audio_overrides: HashMap<String, f32>,
    ephemeral_whip_session: Option<EphemeralWhipSession>,
    live_error: Option<String>,
    session_scope_generation: u64,
    event_sequence_applied: u64,
    channel_read_cursors: HashMap<String, Vec<ReadCursor>>,
    channel_unread_counts: HashMap<String, u64>,
    channel_mention_counts: HashMap<String, u64>,
    channel_read_summaries: HashMap<String, ChannelReadSummary>,
    last_reported_channel_cursor: HashMap<String, (String, Option<u64>)>,
    direct_self_cursors: HashMap<String, DirectReadCursor>,
    direct_peer_receipts: HashMap<String, PeerReadReceipt>,
    direct_unread_counts: HashMap<String, u64>,
    last_reported_direct_cursor: HashMap<String, (String, Option<u64>)>,
    direct_messages_by_peer: HashMap<String, Vec<ChannelMessage>>,
    direct_conversations: Vec<DirectConversation>,
    direct_conversations_mutation_generation: u64,
    active_direct_target: Option<ActiveDirectTarget>,
    dm_section_expanded: bool,
    ignored_identities: HashSet<String>,
    pending_mention_notifications: Vec<MentionNotificationEvent>,
    pending_message_alerts: Vec<MessageAlert>,
    window_active: bool,
    social_aliases: HashMap<String, String>,
    typing_tracker: TypingTracker,
}

impl Drop for MumboSessionState {
    fn drop(&mut self) {
        self.stop_live_media_and_wipe_whip();
    }
}

impl MumboSessionState {
    /// Creates a session state using the default HTTP transport.
    pub fn new(voice: Box<dyn VoiceTransport>) -> Self {
        Self::with_http_transport(voice, None)
    }

    /// Creates a session state with an optional custom [`HttpTransport`] for testing.
    pub fn with_http_transport(
        voice: Box<dyn VoiceTransport>,
        http_transport: Option<Arc<dyn HttpTransport>>,
    ) -> Self {
        let probe_http_transport = http_transport
            .clone()
            .unwrap_or_else(|| Arc::new(crate::api::StdHttpTransport::new(SERVER_PROBE_TIMEOUT)));
        let cred_init = crate::credentials_linux::default_credential_store_init();
        Self {
            voice,
            http_transport,
            probe_http_transport,
            api_client: None,
            bookmarks: vec![ServerBookmark::default_local()],
            recent_bookmarks: Vec::new(),
            last_ping_ms: HashMap::new(),
            server_probes: HashMap::new(),
            server_probe_generations: HashMap::new(),
            server_health_generations: HashMap::new(),
            server_probe_recovery_last_ms: HashMap::new(),
            server_probe_pending_recovery: HashSet::new(),
            active_bookmark: None,
            server_info: None,
            server_capabilities: ServerCapabilities::default(),
            channels: Vec::new(),
            channel_capabilities: HashMap::new(),
            channel_node_routing: HashMap::new(),
            active_node_routing: JoinTokenNodeRouting::default(),
            active_stream_role: None,
            split_stream_error: None,
            admin_media_nodes: Vec::new(),
            channel_move_permissions: HashMap::new(),
            participant_avatar_urls: HashMap::new(),
            can_moderate_participants: false,
            admin_bearer_token: None,
            channel_tree: Vec::new(),
            flat_channels: Vec::new(),
            presence: Vec::new(),
            search_query: String::new(),
            selected_channel_id: None,
            latency_ms: None,
            is_connected: false,
            transmit_mode: TransmitMode::VoiceActivity,
            audio_settings: AudioSettings::default(),
            user_audio_settings: HashMap::new(),
            persisted_user_audio_by_server: HashMap::new(),
            audio_preferences_path: None,
            remote_user_effects: BTreeMap::new(),
            next_remote_effect_id: 1,
            audio_mix_origin: Instant::now(),
            audio_mix_session_gen: 0,
            audio_mix_room_active: false,
            audio_mix_is_e2ee_channel: false,
            audio_mix_server_supported_for_room: false,
            audio_mix_mixer_healthy: true,
            audio_mix_mode_switch_in_flight: false,
            audio_mix_sample_rate_hz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
            audio_mix_channels: DEFAULT_AUDIO_MIX_CHANNELS,
            audio_mix_pending_splits: BTreeSet::new(),
            audio_mix_failed_speakers: BTreeMap::new(),
            audio_mix_pending_push: None,
            audio_mix_pending_delete: false,
            audio_mix_network_in_flight: false,
            audio_mix_pending_server_revisions: Vec::new(),
            audio_mix_next_ack_poll_ms: None,
            audio_mix_known_remote_participants: BTreeSet::new(),
            audio_mix_coordinator_speakers: BTreeSet::new(),
            audio_mix_last_ack_timeout_count: 0,
            active_join_token_expires_at_ms: None,
            active_join_token_refresh_in_flight: false,
            active_join_token_refresh_failures: 0,
            active_join_token_refresh_retry_after_ms: None,
            messages_by_channel: HashMap::new(),
            next_message_id: 1,
            active_join_token: None,
            active_join_token_identity: None,
            credential_store: cred_init.store,
            credential_store_fallback_notice: cred_init.fallback_notice,
            account_password_owners: HashMap::new(),
            remembered_password_urls: HashSet::new(),
            hydrated_identities: HashMap::new(),
            hydrated_locked_urls: HashSet::new(),
            bookmarks_path: None,
            connect_generation: 0,
            now_provider: Arc::new(|| current_unix_ms() as i64),
            resolved_identity_cache: ResolvedIdentityCache::new(),
            active_auth_summary: None,
            direct_message_requires_account: false,
            auth_generation: 0,
            active_voice_url: None,
            switch_generation: 0,
            active_switch_transport_gen: 0,
            switch_status: ChannelSwitchStatus::default(),
            switch_target_channel_name: None,
            is_refreshing: false,
            last_join_timing: JoinTimingDiagnostics::default(),
            switch_started_at: None,
            pending_attachments: Vec::new(),
            attachment_metadata: HashMap::new(),
            ptt_controller: PttHotkeyController::default(),
            latest_toast: None,
            connection_epoch: 0,
            active_loopback_session_id: None,
            loopback_error: None,
            loopback_generation: 0,
            workspace_page: WorkspacePage::Channels,
            preferences_tab: None,
            mic_preview_error: None,
            ptt_button_held: false,
            local_processor_active: true,
            local_gate_open_override: None,
            mixer_tracks: default_mixer_tracks(),
            selected_mixer_track: 0,
            voice_ai: crate::voice_ai_ffi::default_voice_ai_backend(),
            live_streams_by_channel: HashMap::new(),
            live_config_by_channel: HashMap::new(),
            watched_stream_id: None,
            subscribed_stream_ids: Vec::new(),
            auto_watch_live: false,
            stream_audio_overrides: HashMap::new(),
            ephemeral_whip_session: None,
            live_error: None,
            session_scope_generation: 0,
            event_sequence_applied: 0,
            channel_read_cursors: HashMap::new(),
            channel_unread_counts: HashMap::new(),
            channel_mention_counts: HashMap::new(),
            channel_read_summaries: HashMap::new(),
            last_reported_channel_cursor: HashMap::new(),
            direct_self_cursors: HashMap::new(),
            direct_peer_receipts: HashMap::new(),
            direct_unread_counts: HashMap::new(),
            last_reported_direct_cursor: HashMap::new(),
            direct_messages_by_peer: HashMap::new(),
            direct_conversations: Vec::new(),
            direct_conversations_mutation_generation: 0,
            active_direct_target: None,
            dm_section_expanded: true,
            ignored_identities: HashSet::new(),
            pending_mention_notifications: Vec::new(),
            pending_message_alerts: Vec::new(),
            window_active: true,
            social_aliases: HashMap::new(),
            typing_tracker: TypingTracker::default(),
        }
    }

    pub fn voice_ai(&self) -> &dyn crate::voice_ai::VoiceAiBackend {
        self.voice_ai.as_ref()
    }
    pub fn voice_ai_mut(&mut self) -> &mut dyn crate::voice_ai::VoiceAiBackend {
        self.voice_ai.as_mut()
    }

    /// Returns a cloned API client for lock-free background HTTP requests.
    pub fn api_client(&self) -> Option<MumboApiClient> {
        self.api_client.clone()
    }

    /// Returns the monotonic connection epoch used to discard stale async results.
    pub fn connection_epoch(&self) -> u64 {
        self.connection_epoch
    }

    pub fn bookmarks(&self) -> &[ServerBookmark] {
        &self.bookmarks
    }

    pub fn active_bookmark(&self) -> Option<&ServerBookmark> {
        self.active_bookmark.as_ref()
    }

    pub fn server_info(&self) -> Option<&ServerInfo> {
        self.server_info.as_ref()
    }

    pub fn channels(&self) -> &[Channel] {
        &self.channels
    }

    /// Returns parsed E2EE/media-ACL capabilities for `channel_id`, or defaults.
    pub fn channel_capabilities(&self, channel_id: &str) -> ChannelCapabilities {
        self.channel_capabilities
            .get(channel_id)
            .cloned()
            .unwrap_or_default()
    }

    /// Returns display badges for `channel_id`.
    pub fn channel_badges(&self, channel_id: &str) -> Vec<ChannelBadge> {
        self.channel_capabilities
            .get(channel_id)
            .map(channel_badges)
            .unwrap_or_default()
    }

    /// Updates the optional per-channel E2EE/media-ACL capability map.
    pub fn set_channel_capabilities(&mut self, capabilities: HashMap<String, ChannelCapabilities>) {
        self.channel_capabilities = capabilities;
    }

    /// Returns parsed Voice/Stream media node bindings for `channel_id`.
    pub fn channel_node_routing(&self, channel_id: &str) -> ChannelNodeRouting {
        self.channel_node_routing
            .get(channel_id)
            .cloned()
            .unwrap_or_default()
    }

    /// Updates per-channel Voice/Stream media node bindings.
    pub fn set_channel_node_routing(&mut self, routing: HashMap<String, ChannelNodeRouting>) {
        self.channel_node_routing = routing;
    }

    /// Caches redacted admin media nodes fetched from `GET /api/v1/admin/nodes`.
    pub fn set_admin_media_nodes(&mut self, nodes: Vec<MediaNode>) {
        self.admin_media_nodes = nodes;
    }

    /// Returns cached redacted admin media nodes for channel node pickers.
    pub fn admin_media_nodes(&self) -> &[MediaNode] {
        &self.admin_media_nodes
    }

    /// Returns active join-token split-node routing metadata (strictly redacted; zero JWTs).
    pub fn active_node_routing(&self) -> &JoinTokenNodeRouting {
        &self.active_node_routing
    }

    /// Returns the last secondary stream-room role attempted or connected.
    pub fn active_stream_role(&self) -> Option<LiveStreamTokenRole> {
        self.active_stream_role
    }

    /// Returns the redacted non-destructive Node B stream-room error message, if any.
    pub fn split_stream_error(&self) -> Option<&str> {
        self.split_stream_error.as_deref()
    }

    /// Clears the transient Node B stream-room error banner.
    pub fn clear_split_stream_error(&mut self) {
        self.split_stream_error = None;
    }

    /// Returns whether an admin/moderator bearer token is available in memory for
    /// listing media nodes and updating channel node bindings.
    pub fn can_edit_media_nodes(&self) -> bool {
        self.admin_bearer_token.is_some()
    }

    fn active_routing_snapshot(&self) -> ActiveSplitRoutingSnapshot {
        let status = self.voice.stream_room_status();
        let stream_connected = matches!(status.state, mumbo_voice::VoiceConnectionState::Connected);
        let stream_split = self.active_node_routing.stream_split || status.stream_split;
        ActiveSplitRoutingSnapshot {
            voice_node_id: self.active_node_routing.voice_node_id.clone(),
            voice_node_region: self.active_node_routing.voice_node_region.clone(),
            stream_node_id: self
                .active_node_routing
                .stream_node_id
                .clone()
                .or(status.stream_node_id),
            stream_node_region: self
                .active_node_routing
                .stream_node_region
                .clone()
                .or(status.stream_node_region),
            stream_split,
            live_room_name: self
                .active_node_routing
                .live_room_name
                .clone()
                .or(status.room_name),
            stream_room_connected: stream_connected,
            stream_room_error: self.split_stream_error.clone().or(status.last_error),
        }
    }

    /// Updates per-channel `move` ACL flags decoded from `GET /api/v1/channels`.
    pub fn set_channel_move_permissions(&mut self, permissions: HashMap<String, bool>) {
        self.channel_move_permissions = permissions;
    }

    /// Returns whether the caller holds `move` ACL permission on `channel_id`.
    pub fn channel_can_move(&self, channel_id: &str) -> bool {
        self.channel_move_permissions
            .get(channel_id)
            .copied()
            .unwrap_or(false)
    }

    /// Stores an optional avatar URL slot for `identity` (`None` by default).
    pub fn set_participant_avatar_url(&mut self, identity: &str, avatar_url: Option<String>) {
        let key = identity.trim();
        if key.is_empty() {
            return;
        }
        let cleaned = avatar_url
            .map(|u| u.trim().to_string())
            .filter(|u| !u.is_empty());
        self.participant_avatar_urls
            .insert(key.to_string(), cleaned);
    }

    /// Returns the optional avatar URL for `identity`.
    pub fn participant_avatar_url(&self, identity: &str) -> Option<&str> {
        self.participant_avatar_urls
            .get(identity)
            .and_then(|u| u.as_deref())
    }

    /// Configures moderator fallback context for participant moves.
    /// The bearer token stays strictly in memory and is never copied to snapshots.
    pub fn set_moderator_move_context(
        &mut self,
        can_moderate: bool,
        admin_bearer_token: Option<String>,
    ) {
        self.can_moderate_participants = can_moderate;
        self.admin_bearer_token = admin_bearer_token
            .map(|t| t.trim().to_string())
            .filter(|t| !t.is_empty());
    }

    /// Returns whether moderator fallback moves are enabled for this session.
    pub fn can_moderate_participants(&self) -> bool {
        self.can_moderate_participants
    }

    /// Returns the in-memory admin bearer token for moderator move fallback, if set.
    pub fn admin_move_bearer_token(&self) -> Option<&str> {
        self.admin_bearer_token.as_deref()
    }

    pub fn channel_tree(&self) -> &[ChannelNode] {
        &self.channel_tree
    }

    pub fn flat_channels(&self) -> &[FlatChannelEntry] {
        &self.flat_channels
    }

    pub fn presence(&self) -> &[PresenceParticipant] {
        &self.presence
    }

    pub fn search_query(&self) -> &str {
        &self.search_query
    }

    pub fn selected_channel_id(&self) -> Option<&str> {
        self.selected_channel_id.as_deref()
    }

    pub fn active_channel_id(&self) -> Option<&str> {
        self.voice.active_channel_id()
    }

    pub fn voice_state(&self) -> &VoiceConnectionState {
        self.voice.connection_state()
    }

    pub fn is_voice_connected(&self) -> bool {
        matches!(
            self.voice.connection_state(),
            VoiceConnectionState::Connected { .. }
        )
    }

    pub fn server_capabilities(&self) -> &ServerCapabilities {
        &self.server_capabilities
    }

    pub fn attachment_retention_seconds(&self) -> Option<i64> {
        self.server_capabilities
            .retention_policy
            .as_ref()
            .map(|p| p.attachment_retention_seconds)
    }

    pub fn is_connected(&self) -> bool {
        self.is_connected
    }

    pub fn is_muted(&self) -> bool {
        self.voice.is_muted()
    }

    pub fn is_deafened(&self) -> bool {
        self.voice.is_deafened()
    }

    pub fn is_transmitting(&self) -> bool {
        self.voice.is_transmitting()
    }

    pub fn transmit_mode(&self) -> TransmitMode {
        self.transmit_mode
    }

    pub fn latency_ms(&self) -> Option<u64> {
        self.latency_ms
    }

    pub fn participants(&self) -> &[ParticipantState] {
        self.voice.participants()
    }

    pub fn take_latest_toast(&mut self) -> Option<ToastMessage> {
        self.latest_toast.take()
    }

    pub fn set_search_query(&mut self, query: impl Into<String>) {
        let next = query.into();
        if self.search_query != next {
            self.search_query = next;
            self.rebuild_filtered_tree();
        }
    }

    pub fn set_selected_channel_id(&mut self, channel_id: Option<String>) {
        if let Some(ref ch) = channel_id {
            if self.active_direct_target.is_none() {
                self.channel_mention_counts.remove(ch);
            }
        }
        self.selected_channel_id = channel_id;
    }

    /// Returns the monotonic mutation generation for the DM inbox so in-flight
    /// `GET /api/v1/direct-messages` responses never overwrite newer SSE/optimistic rows.
    pub fn direct_conversations_mutation_generation(&self) -> u64 {
        self.direct_conversations_mutation_generation
    }

    /// Returns the currently focused 1:1 DM target, if any.
    pub fn active_direct_target(&self) -> Option<&ActiveDirectTarget> {
        self.active_direct_target.as_ref()
    }

    /// Returns stored direct messages for `peer_identity` (strictly separated from channels).
    pub fn direct_messages_for_peer(&self, peer_identity: &str) -> &[ChannelMessage] {
        self.direct_messages_by_peer
            .get(peer_identity.trim())
            .map(Vec::as_slice)
            .unwrap_or(&[])
    }

    /// Returns active sorted DM conversations.
    pub fn direct_conversations(&self) -> &[DirectConversation] {
        &self.direct_conversations
    }

    /// Toggles sidebar DM inbox expansion state.
    pub fn set_dm_section_expanded(&mut self, expanded: bool) {
        self.dm_section_expanded = expanded;
    }

    /// Opens a dedicated 1:1 DM view for `peer_identity` without touching LiveKit voice.
    /// Rejects blank or self identities.
    pub fn open_direct_message(&mut self, peer_identity: &str, display_name: Option<&str>) -> bool {
        let peer = peer_identity.trim();
        if peer.is_empty() || self.local_identity() == Some(peer) {
            return false;
        }
        let resolved_name = display_name
            .map(str::trim)
            .filter(|s| !s.is_empty() && !s.starts_with("usr_"))
            .map(str::to_string)
            .or_else(|| {
                self.direct_conversations
                    .iter()
                    .find(|c| c.peer_identity == peer)
                    .and_then(|c| c.peer_display_name.clone())
                    .filter(|s| !s.trim().is_empty() && !s.trim().starts_with("usr_"))
            })
            .or_else(|| {
                self.presence
                    .iter()
                    .find(|p| p.identity == peer)
                    .map(|p| p.display_name.clone())
                    .filter(|s| !s.trim().is_empty() && !s.trim().starts_with("usr_"))
            })
            .unwrap_or_else(|| resolve_peer_display_label(None, peer).to_string());
        self.active_direct_target = Some(ActiveDirectTarget {
            identity: peer.to_string(),
            display_name: resolved_name,
        });
        let had_unread = self.direct_unread_counts.remove(peer).is_some();
        let mut cleared_conv_unread = false;
        if let Some(conv) = self
            .direct_conversations
            .iter_mut()
            .find(|c| c.peer_identity == peer)
        {
            if conv.unread_count > 0 {
                conv.unread_count = 0;
                cleared_conv_unread = true;
            }
        }
        if had_unread || cleared_conv_unread {
            self.direct_conversations_mutation_generation = self
                .direct_conversations_mutation_generation
                .wrapping_add(1);
        }
        true
    }

    /// Closes the dedicated 1:1 DM view and returns to the selected channel without
    /// touching LiveKit voice transport.
    pub fn close_direct_message(&mut self) {
        self.active_direct_target = None;
        if let Some(ch) = self.selected_channel_id.clone() {
            self.channel_mention_counts.remove(&ch);
        }
    }

    /// Adds or removes an identity from the local ignore list.
    pub fn set_identity_ignored(&mut self, identity: &str, ignored: bool) {
        let id = identity.trim();
        if id.is_empty() || self.local_identity() == Some(id) {
            return;
        }
        if ignored {
            self.ignored_identities.insert(id.to_string());
        } else {
            self.ignored_identities.remove(id);
        }
    }

    /// Returns whether `identity` is ignored locally.
    pub fn is_identity_ignored(&self, identity: &str) -> bool {
        self.ignored_identities.contains(identity.trim())
    }

    /// Returns the unread `@` mention count for `channel_id`.
    pub fn channel_mention_count(&self, channel_id: &str) -> u64 {
        self.channel_mention_counts
            .get(channel_id)
            .copied()
            .unwrap_or(0)
    }

    /// Drains queued mention notification events (already gated on `notify_chat_mention`
    /// and `!is_identity_ignored`).
    pub fn drain_mention_notifications(&mut self) -> Vec<MentionNotificationEvent> {
        std::mem::take(&mut self.pending_mention_notifications)
    }

    /// Records whether the main window has focus, so that the open conversation
    /// is being read.
    pub fn set_window_active(&mut self, active: bool) {
        self.window_active = active;
    }

    /// Drains the system notifications due for new mentions and direct messages.
    pub fn drain_message_alerts(&mut self) -> Vec<MessageAlert> {
        std::mem::take(&mut self.pending_message_alerts)
    }

    /// Returns whether a clicked notification can still be opened: its server is
    /// the connected one and, for a channel, the channel still exists.
    pub fn can_open_alert_target(&self, target: &MessageAlertTarget) -> bool {
        self.is_connected()
            && self.server_key() == target.server_key
            && (target.is_direct || self.channel_name(&target.conversation_id).is_some())
    }

    fn channel_name(&self, channel_id: &str) -> Option<&str> {
        self.channels
            .iter()
            .find(|channel| channel.id == channel_id)
            .map(|channel| channel.name.as_str())
    }

    /// Queues a system notification for a newly received live message if the
    /// rules in [`message_alerts`] call for one.
    fn queue_message_alert(
        &mut self,
        dto: &MessageDto,
        sender_name: &str,
        conversation_id: &str,
        is_direct: bool,
        is_mention: bool,
        is_conversation_open: bool,
    ) {
        let sender = dto.sender_identity.trim();
        let context = MessageAlertContext {
            notifications_enabled: self.audio_settings.notify_chat_mention,
            is_mention_or_direct: is_direct || is_mention,
            is_new_message: true,
            is_own_message: self.local_identity() == Some(sender),
            is_sender_ignored: self.is_identity_ignored(sender),
            is_conversation_open,
            is_window_active: self.window_active,
        };
        if !message_alerts::should_alert(context) {
            return;
        }
        let title = if is_direct {
            message_alerts::direct_title(sender_name)
        } else {
            message_alerts::mention_title(
                sender_name,
                dto.mention_all,
                self.channel_name(conversation_id),
            )
        };
        self.pending_message_alerts.push(MessageAlert {
            message_id: dto.id.trim().to_string(),
            target: MessageAlertTarget {
                server_key: self.server_key(),
                is_direct,
                conversation_id: conversation_id.to_string(),
            },
            title,
            body: message_alerts::body(
                &dto.body,
                !dto.attachment_ids.is_empty(),
                self.audio_settings.show_message_text_in_alerts,
            ),
        });
    }

    /// Sets or clears a local display-name alias for `identity`.
    pub fn set_social_alias(&mut self, identity: &str, alias: Option<&str>) {
        let id = identity.trim();
        if id.is_empty() {
            return;
        }
        match alias.map(str::trim).filter(|s| !s.is_empty()) {
            Some(clean) => {
                self.social_aliases
                    .insert(id.to_string(), clean.to_string());
            }
            None => {
                self.social_aliases.remove(id);
            }
        }
    }

    /// Prunes expired typing indicator entries relative to `now_ms`.
    /// Returns `true` if at least one entry was removed.
    pub fn prune_expired_typing(&mut self, now_ms: i64) -> bool {
        self.typing_tracker.prune_expired(now_ms) > 0
    }

    /// Applies a `typing_updated` SSE event deterministically relative to `now_ms`.
    ///
    /// Enforces fail-closed bidirectional DM privacy isolation, ignores self and
    /// `ignored_identities`, rejects blank/malformed scopes or channel IDs, and
    /// delegates TTL clamping / expiry rejection to `mumbo_core::TypingTracker`.
    /// Never logs DM typing events or peer identities.
    pub fn apply_typing_event_at(&mut self, event: &TypingUpdatedEvent, now_ms: i64) -> bool {
        let mut payload = event.typing.clone();
        let scope = payload.scope.trim().to_string();
        if scope != "channel" && scope != "direct" {
            return false;
        }
        let sender = payload.identity.trim().to_string();
        if sender.is_empty() {
            return false;
        }
        payload.scope = scope.clone();
        payload.identity = sender.clone();

        let local_id = match self
            .local_identity()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(id) => id.to_string(),
            None if scope == "direct" => return false,
            None => String::new(),
        };

        if scope == "channel" {
            let Some(ch) = payload
                .channel_id
                .as_deref()
                .or(event.channel_id.as_deref())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
            else {
                return false;
            };
            payload.channel_id = Some(ch);
        } else {
            let Some(peer) = payload
                .peer_identity
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
            else {
                return false;
            };
            if sender != local_id && peer != local_id {
                return false;
            }
            payload.peer_identity = Some(peer);
        }

        let changed =
            self.typing_tracker
                .apply_event(payload, &local_id, &self.ignored_identities, now_ms);
        if changed && scope == "channel" {
            self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
        }
        changed
    }

    /// Returns active non-self, non-ignored typers for `channel_id` at `now_ms`,
    /// with display names resolved via the 5-step fallback chain:
    /// `social_aliases -> payload display_name -> presence -> history -> identity`.
    pub fn active_typing_for_channel_at(
        &self,
        channel_id: &str,
        now_ms: i64,
    ) -> Vec<TypingUpdatedPayload> {
        let local_id = self.local_identity().unwrap_or("");
        let mut tracker = self.typing_tracker.clone();
        let mut active =
            tracker.active_for_channel(channel_id, local_id, &self.ignored_identities, now_ms);
        if active.is_empty() {
            return active;
        }
        let history_names = self.collect_channel_history_names(channel_id);
        let presence_names = self.collect_presence_names();
        for payload in &mut active {
            let resolved = resolve_reader_display_name(
                &payload.identity,
                payload.display_name.as_deref(),
                &self.social_aliases,
                &presence_names,
                &history_names,
            );
            payload.display_name = Some(resolved);
            if payload.has_avatar.is_none() {
                if let Some(cursor) = self
                    .channel_read_cursors
                    .get(channel_id)
                    .and_then(|list| list.iter().find(|c| c.identity.trim() == payload.identity))
                {
                    payload.has_avatar = cursor.has_avatar;
                    if payload.avatar_etag.is_none() {
                        payload.avatar_etag = cursor.avatar_etag.clone();
                    }
                }
            }
        }
        active
    }

    /// Returns active non-self, non-ignored typers for DM peer `peer_identity` at
    /// `now_ms`, with display names resolved via the 5-step fallback chain:
    /// `social_aliases -> payload display_name -> presence -> history -> identity`.
    pub fn active_typing_for_direct_at(
        &self,
        peer_identity: &str,
        now_ms: i64,
    ) -> Vec<TypingUpdatedPayload> {
        let local_id = self.local_identity().unwrap_or("");
        if local_id.is_empty() {
            return Vec::new();
        }
        let mut tracker = self.typing_tracker.clone();
        let mut active =
            tracker.active_for_direct(peer_identity, local_id, &self.ignored_identities, now_ms);
        if active.is_empty() {
            return active;
        }
        let history_names = self.collect_direct_history_names(peer_identity);
        let presence_names = self.collect_presence_names();
        for payload in &mut active {
            let resolved = resolve_reader_display_name(
                &payload.identity,
                payload.display_name.as_deref(),
                &self.social_aliases,
                &presence_names,
                &history_names,
            );
            payload.display_name = Some(resolved);
            if payload.has_avatar.is_none() {
                if let Some(receipt) = self.direct_peer_receipts.get(&payload.identity) {
                    payload.has_avatar = receipt.has_avatar;
                    if payload.avatar_etag.is_none() {
                        payload.avatar_etag = receipt.avatar_etag.clone();
                    }
                } else if let Some(conv) = self
                    .direct_conversations
                    .iter()
                    .find(|c| c.peer_identity == payload.identity)
                {
                    payload.has_avatar = conv.peer_has_avatar;
                    if payload.avatar_etag.is_none() {
                        payload.avatar_etag = conv.peer_avatar_etag.clone();
                    }
                }
            }
        }
        active
    }

    fn collect_presence_names(&self) -> HashMap<String, String> {
        let mut map = HashMap::new();
        for p in &self.presence {
            if let Some(name) = normalize_optional_string(Some(&p.display_name)) {
                map.insert(p.identity.trim().to_string(), name);
            }
        }
        map
    }

    fn collect_channel_history_names(&self, channel_id: &str) -> HashMap<String, String> {
        let mut map = HashMap::new();
        if let Some(msgs) = self.messages_by_channel.get(channel_id) {
            for msg in msgs {
                if let Some(name) = normalize_optional_string(Some(&msg.sender_display_name)) {
                    let id = msg.sender_identity.trim();
                    if !id.is_empty() {
                        map.insert(id.to_string(), name);
                    }
                }
            }
        }
        map
    }

    fn collect_direct_history_names(&self, peer_identity: &str) -> HashMap<String, String> {
        let mut map = HashMap::new();
        if let Some(msgs) = self.direct_messages_by_peer.get(peer_identity) {
            for msg in msgs {
                if let Some(name) = normalize_optional_string(Some(&msg.sender_display_name)) {
                    let id = msg.sender_identity.trim();
                    if !id.is_empty() {
                        map.insert(id.to_string(), name);
                    }
                }
            }
        }
        map
    }

    /// Clears all DM inbox/thread/focus/mention state on disconnect or server switch.
    pub fn clear_direct_and_mention_state(&mut self) {
        self.direct_messages_by_peer.clear();
        self.direct_conversations.clear();
        self.direct_conversations_mutation_generation = self
            .direct_conversations_mutation_generation
            .wrapping_add(1);
        self.active_direct_target = None;
        self.channel_mention_counts.clear();
        self.pending_mention_notifications.clear();
        self.pending_message_alerts.clear();
        self.typing_tracker.clear_all();
    }

    /// Merges an in-flight `GET /api/v1/direct-messages` snapshot only if no newer
    /// local SSE or optimistic DM mutation occurred since `request_generation`.
    pub fn apply_direct_conversations_snapshot(
        &mut self,
        mut conversations: Vec<DirectConversation>,
        request_generation: u64,
    ) -> bool {
        if request_generation != self.direct_conversations_mutation_generation {
            return false;
        }
        let active_peer = self
            .active_direct_target
            .as_ref()
            .map(|t| t.identity.as_str());
        let mut next_unread_counts = HashMap::new();
        for conv in &mut conversations {
            if active_peer == Some(conv.peer_identity.as_str()) {
                conv.unread_count = 0;
            } else if conv.unread_count > 0 {
                next_unread_counts.insert(conv.peer_identity.clone(), conv.unread_count as u64);
            }
        }
        sort_direct_conversations(&mut conversations);
        if self.direct_unread_counts == next_unread_counts
            && self.direct_conversations == conversations
        {
            return false;
        }
        self.direct_unread_counts = next_unread_counts;
        self.direct_conversations = conversations;
        self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
        true
    }

    fn upsert_direct_conversation_from_message(
        &mut self,
        peer_id: &str,
        msg: &ChannelMessage,
        created_at: &str,
        increment_unread: bool,
    ) {
        let preview = if !msg.body.trim().is_empty() {
            msg.body.trim().replace('\n', " ")
        } else if !msg.attachment_ids.is_empty() {
            "[Image]".to_string()
        } else {
            String::new()
        };
        let is_viewing = self
            .active_direct_target
            .as_ref()
            .is_some_and(|t| t.identity == peer_id);
        let peer_display = if !msg.is_local && !msg.sender_display_name.trim().is_empty() {
            Some(msg.sender_display_name.clone())
        } else {
            self.presence
                .iter()
                .find(|p| p.identity == peer_id)
                .map(|p| p.display_name.clone())
                .filter(|s| !s.trim().is_empty())
        };
        if let Some(existing) = self
            .direct_conversations
            .iter_mut()
            .find(|c| c.peer_identity == peer_id)
        {
            if let Some(d) = peer_display {
                existing.peer_display_name = Some(d);
            }
            if let Some(ref sid) = msg.server_id {
                existing.last_message_id = sid.clone();
            }
            if let Some(seq) = msg.seq {
                existing.last_message_seq = seq;
            }
            existing.last_message_preview = preview;
            existing.last_message_sender_identity = msg.sender_identity.clone();
            if !created_at.trim().is_empty() {
                existing.last_message_at = created_at.to_string();
            }
            if is_viewing {
                existing.unread_count = 0;
            } else if increment_unread {
                existing.unread_count = existing.unread_count.saturating_add(1);
            }
        } else {
            self.direct_conversations.push(DirectConversation {
                peer_identity: peer_id.to_string(),
                peer_display_name: peer_display,
                peer_has_avatar: None,
                peer_avatar_etag: None,
                last_message_id: msg.server_id.clone().unwrap_or_default(),
                last_message_seq: msg.seq.unwrap_or(0),
                last_message_preview: preview,
                last_message_sender_identity: msg.sender_identity.clone(),
                last_message_at: created_at.to_string(),
                unread_count: usize::from(increment_unread && !is_viewing),
            });
        }
        sort_direct_conversations(&mut self.direct_conversations);
    }

    fn refresh_direct_conversation_preview_if_latest(
        &mut self,
        peer_id: &str,
        msg: &ChannelMessage,
    ) {
        let Some(ref sid) = msg.server_id else {
            return;
        };
        let preview = if !msg.body.trim().is_empty() {
            msg.body.trim().replace('\n', " ")
        } else if !msg.attachment_ids.is_empty() {
            "[Image]".to_string()
        } else {
            String::new()
        };
        if let Some(existing) = self
            .direct_conversations
            .iter_mut()
            .find(|c| c.peer_identity == peer_id)
        {
            if !existing.last_message_id.is_empty() && existing.last_message_id == *sid {
                existing.last_message_preview = preview;
            }
        }
    }

    /// Upserts a direct message strictly into `direct_messages_by_peer[peer_identity]`,
    /// never touching `messages_by_channel`. Coerces `mention_all` to `false`.
    pub fn upsert_direct_message(
        &mut self,
        peer_identity: &str,
        dto: &MessageDto,
        increment_unread_if_background: bool,
    ) -> bool {
        let peer = peer_identity.trim();
        let server_id = dto.id.trim();
        if peer.is_empty() || server_id.is_empty() {
            return false;
        }
        let client_id = dto.client_msg_id.trim();
        let seq = (dto.seq > 0).then_some(dto.seq as u64);
        let valid_attachments: Vec<String> = dto
            .attachment_ids
            .iter()
            .filter(|id| is_valid_attachment_id(id))
            .take(MAX_ATTACHMENTS_PER_MESSAGE)
            .cloned()
            .collect();
        let local_id = self.local_identity().map(str::to_string);
        let is_local = local_id.as_deref() == Some(dto.sender_identity.trim());
        let display_name = if dto.sender_display_name.trim().is_empty() {
            dto.sender_identity.clone()
        } else {
            dto.sender_display_name.clone()
        };
        let ts_label = format_message_timestamp_label(&dto.created_at);

        let messages = self
            .direct_messages_by_peer
            .entry(peer.to_string())
            .or_default();
        if let Some(existing) = messages.iter_mut().find(|m| {
            m.server_id.as_deref() == Some(server_id)
                || (!client_id.is_empty() && m.client_msg_id.as_deref() == Some(client_id))
        }) {
            let mut updated = false;
            if existing.server_id.as_deref() != Some(server_id) {
                existing.server_id = Some(server_id.to_string());
                updated = true;
            }
            if !client_id.is_empty() && existing.client_msg_id.as_deref() != Some(client_id) {
                existing.client_msg_id = Some(client_id.to_string());
                updated = true;
            }
            if let Some(new_seq) = seq {
                if existing.seq.is_none_or(|cur| new_seq > cur) {
                    existing.seq = Some(new_seq);
                    updated = true;
                }
            }
            let is_deleted = dto.deleted_at.is_some();
            let next_body = if is_deleted {
                String::new()
            } else {
                dto.body.clone()
            };
            let next_attachments = if is_deleted {
                Vec::new()
            } else {
                valid_attachments
            };
            let next_mentions = if is_deleted {
                Vec::new()
            } else {
                dto.mention_identities.clone()
            };
            let next_reactions = if is_deleted {
                Vec::new()
            } else {
                dto.reactions.clone()
            };
            if existing.body != next_body {
                existing.body = next_body;
                updated = true;
            }
            if existing.attachment_ids != next_attachments {
                existing.attachment_ids = next_attachments;
                updated = true;
            }
            if existing.mention_identities != next_mentions {
                existing.mention_identities = next_mentions;
                updated = true;
            }
            if existing.reply_to_id != dto.reply_to_id {
                existing.reply_to_id = dto.reply_to_id.clone();
                updated = true;
            }
            if existing.edited_at != dto.edited_at {
                existing.edited_at = dto.edited_at.clone();
                updated = true;
            }
            if existing.deleted_at != dto.deleted_at {
                existing.deleted_at = dto.deleted_at.clone();
                updated = true;
            }
            if existing.reactions != next_reactions {
                existing.reactions = next_reactions;
                updated = true;
            }
            existing.mention_all = false;
            if updated {
                let cloned = existing.clone();
                self.direct_conversations_mutation_generation = self
                    .direct_conversations_mutation_generation
                    .wrapping_add(1);
                self.refresh_direct_conversation_preview_if_latest(peer, &cloned);
            }
            return updated;
        }

        let id = self.next_message_id;
        self.next_message_id = self.next_message_id.wrapping_add(1);
        let is_deleted = dto.deleted_at.is_some();
        let msg = ChannelMessage {
            id,
            server_id: Some(server_id.to_string()),
            client_msg_id: (!client_id.is_empty()).then(|| client_id.to_string()),
            seq,
            channel_id: String::new(),
            sender_identity: dto.sender_identity.clone(),
            sender_display_name: display_name,
            body: if is_deleted {
                String::new()
            } else {
                dto.body.clone()
            },
            timestamp_label: ts_label,
            is_local,
            is_system: false,
            is_direct: true,
            direct_peer: Some(peer.to_string()),
            attachment_ids: if is_deleted {
                Vec::new()
            } else {
                valid_attachments
            },
            mention_identities: if is_deleted {
                Vec::new()
            } else {
                dto.mention_identities.clone()
            },
            mention_all: false,
            reply_to_id: dto.reply_to_id.clone(),
            edited_at: dto.edited_at.clone(),
            deleted_at: dto.deleted_at.clone(),
            reactions: if is_deleted {
                Vec::new()
            } else {
                dto.reactions.clone()
            },
        };
        if let Some(new_seq) = seq {
            let insert_at = messages
                .iter()
                .position(|m| m.seq.is_some_and(|s| s > new_seq))
                .unwrap_or(messages.len());
            messages.insert(insert_at, msg.clone());
        } else {
            messages.push(msg.clone());
        }

        let is_viewing = self
            .active_direct_target
            .as_ref()
            .is_some_and(|t| t.identity == peer);
        let should_inc_unread = increment_unread_if_background
            && !is_local
            && !is_viewing
            && !self.ignored_identities.contains(dto.sender_identity.trim());
        if should_inc_unread {
            *self
                .direct_unread_counts
                .entry(peer.to_string())
                .or_insert(0) += 1;
        }
        self.direct_conversations_mutation_generation = self
            .direct_conversations_mutation_generation
            .wrapping_add(1);
        self.upsert_direct_conversation_from_message(
            peer,
            &msg,
            &dto.created_at,
            should_inc_unread,
        );
        if increment_unread_if_background {
            let sender_name = msg.sender_display_name;
            self.queue_message_alert(dto, &sender_name, peer, true, false, is_viewing);
        }
        true
    }

    /// Sends an optimistic local 1:1 DM into `direct_messages_by_peer[peer_identity]`.
    pub fn send_local_direct_message(
        &mut self,
        peer_identity: &str,
        body: impl Into<String>,
        attachment_ids: Vec<String>,
        mention_identities: Vec<String>,
        client_msg_id: Option<String>,
    ) -> Option<ChannelMessage> {
        self.send_local_direct_message_with_reply(
            peer_identity,
            body,
            attachment_ids,
            mention_identities,
            client_msg_id,
            None,
        )
    }

    /// Sends an optimistic local 1:1 DM with optional `reply_to_id`.
    pub fn send_local_direct_message_with_reply(
        &mut self,
        peer_identity: &str,
        body: impl Into<String>,
        attachment_ids: Vec<String>,
        mention_identities: Vec<String>,
        client_msg_id: Option<String>,
        reply_to_id: Option<String>,
    ) -> Option<ChannelMessage> {
        let peer = peer_identity.trim();
        let text = body.into();
        let trimmed = text.trim();
        let valid_attachments: Vec<String> = attachment_ids
            .into_iter()
            .filter(|id| is_valid_attachment_id(id))
            .take(MAX_ATTACHMENTS_PER_MESSAGE)
            .collect();
        if peer.is_empty() || (trimmed.is_empty() && valid_attachments.is_empty()) {
            return None;
        }
        let (identity, display_name) = self.local_sender_identity_and_display_name();
        let id = self.next_message_id;
        self.next_message_id = self.next_message_id.wrapping_add(1);
        let msg = ChannelMessage {
            id,
            server_id: None,
            client_msg_id: client_msg_id
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty()),
            seq: None,
            channel_id: String::new(),
            sender_identity: identity,
            sender_display_name: display_name,
            body: trimmed.to_string(),
            timestamp_label: current_clock_label(),
            is_local: true,
            is_system: false,
            is_direct: true,
            direct_peer: Some(peer.to_string()),
            attachment_ids: valid_attachments,
            mention_identities,
            mention_all: false,
            reply_to_id: reply_to_id
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty()),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        };
        self.direct_messages_by_peer
            .entry(peer.to_string())
            .or_default()
            .push(msg.clone());
        self.direct_conversations_mutation_generation = self
            .direct_conversations_mutation_generation
            .wrapping_add(1);
        self.upsert_direct_conversation_from_message(peer, &msg, "", false);
        Some(msg)
    }

    pub fn set_transmit_mode(&mut self, mode: TransmitMode) {
        self.transmit_mode = mode;
        if !mode.is_push_to_talk() {
            let _ = self.force_release_ptt(PttReleaseReason::ModeChanged);
        } else {
            self.ptt_button_held = false;
        }
        self.sync_local_speaking_context();
    }

    pub fn workspace_page(&self) -> WorkspacePage {
        self.workspace_page
    }

    pub fn preferences_tab(&self) -> Option<PreferencesTab> {
        self.preferences_tab
    }

    pub fn is_local_mic_preview_active(&self) -> bool {
        self.voice.is_local_mic_preview_active()
    }

    pub fn local_mic_preview_level(&self) -> f32 {
        self.voice.local_mic_preview_level()
    }

    pub fn local_audio_level(&self) -> f32 {
        self.voice.local_audio_level()
    }

    pub fn local_input_monitor_level(&self) -> f32 {
        self.voice.local_input_monitor_level()
    }

    pub fn local_input_monitor_dbfs(&self) -> f32 {
        self.voice.local_input_monitor_dbfs()
    }

    /// Returns the monotonic scope generation bumped on connect/disconnect/token rotation.
    pub fn session_scope_generation(&self) -> u64 {
        self.session_scope_generation
    }

    /// Returns the monotonic count of applied SSE state events (including `read_cursor_updated`).
    pub fn event_sequence_applied(&self) -> u64 {
        self.event_sequence_applied
    }

    /// Returns the normalized current server URL key (`""` when disconnected).
    pub fn server_key(&self) -> String {
        self.active_bookmark
            .as_ref()
            .map(|b| normalize_server_key(&b.base_url))
            .unwrap_or_default()
    }

    /// Replaces the credential storage backend (e.g. for fault-injection tests)
    /// and clears any prior fallback notice.
    pub fn set_credential_store(&mut self, store: Arc<dyn SecureCredentialStore>) {
        self.credential_store = store;
        self.credential_store_fallback_notice = None;
        self.auth_generation = self.auth_generation.wrapping_add(1);
    }

    /// Sets an explicit fallback notice (e.g. in tests simulating missing keyring).
    pub fn set_credential_store_fallback_notice(&mut self, notice: Option<String>) {
        self.credential_store_fallback_notice = notice;
    }

    /// Returns the non-blocking fallback notice when persistent keyring is unavailable.
    pub fn credential_store_fallback_notice(&self) -> Option<&str> {
        self.credential_store_fallback_notice.as_deref()
    }

    /// Configures the on-disk `bookmarks.json` path (non-secret metadata only).
    pub fn set_bookmarks_path(&mut self, path: Option<PathBuf>) {
        self.bookmarks_path = path;
    }

    /// Configures the on-disk `audio_preferences.json` path (strictly non-secret
    /// downlink mode and per-`(server, remote_user)` preferences).
    pub fn set_audio_preferences_path(&mut self, path: Option<PathBuf>) {
        self.audio_preferences_path = path;
    }

    /// Loads strictly non-secret downlink audio mode and per-`(server, remote_user)`
    /// volume/mute/manual-split preferences from `audio_preferences_path`.
    pub fn load_audio_preferences_from_disk(&mut self) -> Result<(), BookmarkImportError> {
        let Some(path) = self.audio_preferences_path.clone() else {
            return Ok(());
        };
        let (mode, by_server) = load_audio_preferences_from_path(&path)?;
        self.audio_settings.preferred_downlink_audio_mode = mode;
        self.persisted_user_audio_by_server = by_server;
        let key = self.server_key();
        if !key.is_empty() {
            self.user_audio_settings = self
                .persisted_user_audio_by_server
                .get(&key)
                .cloned()
                .unwrap_or_default();
        }
        Ok(())
    }

    fn persist_audio_preferences_if_configured(&self) {
        let Some(ref path) = self.audio_preferences_path else {
            return;
        };
        if let Err(err) = save_audio_preferences_to_path(
            path,
            self.audio_settings.preferred_downlink_audio_mode,
            &self.persisted_user_audio_by_server,
        ) {
            eprintln!("mumbo-linux: failed to persist audio preferences: {err}");
        }
    }

    /// Loads bookmarks and non-secret `account_password_owners` from `bookmarks_path`.
    pub fn load_bookmarks_from_disk(&mut self) -> Result<(), BookmarkImportError> {
        let Some(path) = self.bookmarks_path.clone() else {
            return Ok(());
        };
        let (bookmarks, owners) = load_bookmarks_from_path(&path)?;
        self.bookmarks = bookmarks;
        self.account_password_owners = owners;
        Ok(())
    }

    fn persist_bookmarks_if_configured(&self) {
        let Some(ref path) = self.bookmarks_path else {
            return;
        };
        if let Err(err) =
            save_bookmarks_to_path(path, &self.bookmarks, &self.account_password_owners)
        {
            eprintln!("mumbo-linux: failed to persist bookmarks metadata: {err}");
        }
    }

    /// Overrides the unix-ms clock used for token refresh window checks (tests).
    pub fn set_now_provider(&mut self, provider: Arc<dyn Fn() -> i64 + Send + Sync>) {
        self.now_provider = provider;
    }

    /// Current unix timestamp in milliseconds from the configured clock.
    pub fn now_unix_ms(&self) -> i64 {
        (self.now_provider)()
    }

    /// Advances and returns the monotonic connect attempt generation.
    pub fn begin_connect_attempt(&mut self) -> u64 {
        self.connect_generation = self.connect_generation.wrapping_add(1);
        if self.connect_generation == 0 {
            self.connect_generation = 1;
        }
        self.connect_generation
    }

    /// Returns `true` only when `generation` matches the latest connect attempt
    /// and has not been invalidated by Disconnect, Sign Out, or a newer Connect.
    pub fn is_connect_attempt_current(&self, generation: u64) -> bool {
        generation != 0 && self.connect_generation == generation
    }

    /// Returns the non-secret owner username bound to `server_url`'s remembered password.
    pub fn remembered_password_owner(&self, server_url: &str) -> Option<&str> {
        let canonical = normalize_server_url(server_url).ok()?;
        self.account_password_owners
            .get(&canonical)
            .map(String::as_str)
            .filter(|s| !s.is_empty())
    }

    /// Returns `true` when `server_url` has a remembered password (and when
    /// `expected_username` is provided, fails closed unless the stored owner matches).
    pub fn has_remembered_password_for(
        &self,
        server_url: &str,
        expected_username: Option<&str>,
    ) -> bool {
        let Ok(canonical) = normalize_server_url(server_url) else {
            return false;
        };
        if !self.remembered_password_urls.contains(&canonical) {
            return false;
        }
        let Some(expected) = expected_username else {
            return true;
        };
        let norm_expected = normalized_username(expected);
        if norm_expected.is_empty() {
            return false;
        }
        self.account_password_owners
            .get(&canonical)
            .is_some_and(|owner| normalized_username(owner) == norm_expected)
    }

    /// Returns `true` when any bookmark (other than `exclude_bookmark_id`) opts into
    /// remembering the password for `(canonical_url, normalized_username)`.
    fn has_other_opted_in_bookmark(
        &self,
        canonical_url: &str,
        owner_username: Option<&str>,
        exclude_bookmark_id: Option<&str>,
    ) -> bool {
        let norm_owner = owner_username
            .map(normalized_username)
            .filter(|s| !s.is_empty());
        self.bookmarks.iter().any(|bm| {
            if exclude_bookmark_id == Some(bm.id.as_str()) {
                return false;
            }
            if bm.auth_mode != BookmarkAuthMode::Account || !bm.remember_password {
                return false;
            }
            let Ok(bm_canonical) = normalize_server_url(&bm.base_url) else {
                return false;
            };
            if bm_canonical != canonical_url {
                return false;
            }
            match norm_owner.as_deref() {
                Some(owner) => bm.effective_username().as_deref() == Some(owner),
                None => true,
            }
        })
    }

    /// Returns `true` when `server_url` has either a matching opted-in bookmark
    /// or a remembered-password owner binding matching `username` (when provided).
    /// Fails closed when `username` is missing or differs from the stored owner.
    pub fn is_remember_password_opted_in(&self, server_url: &str, username: Option<&str>) -> bool {
        let Ok(canonical) = normalize_server_url(server_url) else {
            return false;
        };
        if self.has_other_opted_in_bookmark(&canonical, username, None) {
            return true;
        }
        match username.map(normalized_username).filter(|s| !s.is_empty()) {
            Some(norm_user) => self
                .account_password_owners
                .get(&canonical)
                .is_some_and(|owner| normalized_username(owner) == norm_user),
            None => self.account_password_owners.contains_key(&canonical),
        }
    }

    /// Persists or clears the remembered password choice emitted by `AccountAuthSheet`.
    /// When `remember` is `true`, binds the password to `(canonical_url, normalized_username)`.
    /// When `remember` is `false` and `explicitly_unchecked` is `true`, clears the saved slot
    /// and matching bookmark flags for that owner; otherwise performs ref-counted cleanup.
    pub fn apply_account_auth_password_preference(
        &mut self,
        server_url: &str,
        username: &str,
        password: &str,
        remember: bool,
        explicitly_unchecked: bool,
    ) -> Option<String> {
        let norm_user = normalized_username(username);
        if norm_user.is_empty() {
            return None;
        }
        let Ok(canonical) = normalize_server_url(server_url) else {
            return None;
        };
        if remember {
            if password.is_empty() {
                return None;
            }
            if let Err(err) =
                self.save_remembered_account_password(&canonical, &norm_user, password)
            {
                return Some(credential_save_failure_notice(&err));
            }
            return None;
        }
        if explicitly_unchecked {
            if self.remembered_password_owner(&canonical) == Some(norm_user.as_str()) {
                let _ = self.credential_store.delete_account_password(&canonical);
                self.account_password_owners.remove(&canonical);
                self.remembered_password_urls.remove(&canonical);
                for bm in self
                    .bookmarks
                    .iter_mut()
                    .chain(self.recent_bookmarks.iter_mut())
                {
                    if normalize_server_url(&bm.base_url).ok().as_deref()
                        == Some(canonical.as_str())
                        && bm.effective_username().as_deref() == Some(norm_user.as_str())
                    {
                        bm.remember_password = false;
                    }
                }
                self.persist_bookmarks_if_configured();
            }
            return None;
        }
        let _ = self.delete_account_password_if_unreferenced(&canonical, Some(&norm_user), None);
        None
    }

    /// Returns `true` when `server_url` has a cached non-guest session or a bound
    /// remembered password matching `expected_username` (fails closed on mismatch).
    pub fn has_stored_auth_or_password_for(
        &self,
        server_url: &str,
        expected_username: Option<&str>,
    ) -> bool {
        let Ok(canonical) = normalize_server_url(server_url) else {
            return false;
        };
        if self.has_remembered_password_for(&canonical, expected_username) {
            return true;
        }
        let Some(summary) = self.hydrated_identities.get(&canonical) else {
            return false;
        };
        if summary.is_guest {
            return false;
        }
        match expected_username {
            Some(expected) => {
                let norm = normalized_username(expected);
                !norm.is_empty()
                    && summary
                        .username
                        .as_deref()
                        .map(normalized_username)
                        .is_some_and(|u| u == norm)
            }
            None => true,
        }
    }

    /// Saves a remembered account password strictly inside `credential_store` and
    /// records its non-secret `(canonical_url -> normalized_username)` owner binding.
    pub fn save_remembered_account_password(
        &mut self,
        server_url: &str,
        username: &str,
        password: &str,
    ) -> Result<(), CredentialStoreError> {
        let canonical =
            normalize_server_url(server_url).map_err(CredentialStoreError::InvalidServerUrl)?;
        let norm_user = normalized_username(username);
        if norm_user.is_empty() || password.is_empty() {
            return Ok(());
        }
        self.credential_store
            .save_account_password(&canonical, password)?;
        self.account_password_owners
            .insert(canonical.clone(), norm_user);
        self.remembered_password_urls.insert(canonical);
        self.persist_bookmarks_if_configured();
        Ok(())
    }

    /// Loads a remembered password ONLY if `expected_username` matches the stored owner
    /// (fails closed when owner metadata is missing or differs).
    pub fn load_bound_account_password(
        &self,
        server_url: &str,
        expected_username: &str,
    ) -> Result<Option<String>, CredentialStoreError> {
        let canonical =
            normalize_server_url(server_url).map_err(CredentialStoreError::InvalidServerUrl)?;
        let norm_expected = normalized_username(expected_username);
        if norm_expected.is_empty() {
            return Ok(None);
        }
        let owner = self
            .account_password_owners
            .get(&canonical)
            .map(|s| normalized_username(s));
        if owner.as_deref() != Some(norm_expected.as_str()) {
            return Ok(None);
        }
        self.credential_store.load_account_password(&canonical)
    }

    /// Deletes the saved `account_password` for `server_url` only if no other
    /// opted-in bookmark references the same `(canonical_url, owner_username)`.
    /// When `username` is provided and does not match the stored owner, does NOT
    /// delete another user's saved password.
    pub fn delete_account_password_if_unreferenced(
        &mut self,
        server_url: &str,
        username: Option<&str>,
        exclude_bookmark_id: Option<&str>,
    ) -> Result<bool, CredentialStoreError> {
        let canonical =
            normalize_server_url(server_url).map_err(CredentialStoreError::InvalidServerUrl)?;
        let owner = self
            .account_password_owners
            .get(&canonical)
            .map(|s| normalized_username(s))
            .filter(|s| !s.is_empty());
        if let Some(req_user) = username.map(normalized_username).filter(|s| !s.is_empty()) {
            if owner.as_deref() != Some(req_user.as_str()) {
                return Ok(false);
            }
        }
        if self.has_other_opted_in_bookmark(&canonical, owner.as_deref(), exclude_bookmark_id) {
            return Ok(false);
        }
        self.credential_store.delete_account_password(&canonical)?;
        self.account_password_owners.remove(&canonical);
        self.remembered_password_urls.remove(&canonical);
        self.persist_bookmarks_if_configured();
        Ok(true)
    }

    /// Unconditionally clears saved password, owner metadata, and bookmark
    /// `remember_password` flags for `server_url` (used strictly on explicit Sign Out).
    fn delete_account_password_unconditional(
        &mut self,
        server_url: &str,
    ) -> Result<(), CredentialStoreError> {
        let canonical =
            normalize_server_url(server_url).map_err(CredentialStoreError::InvalidServerUrl)?;
        self.credential_store.delete_account_password(&canonical)?;
        self.account_password_owners.remove(&canonical);
        self.remembered_password_urls.remove(&canonical);
        for bm in self
            .bookmarks
            .iter_mut()
            .chain(self.recent_bookmarks.iter_mut())
        {
            if normalize_server_url(&bm.base_url).ok().as_deref() == Some(canonical.as_str()) {
                bm.remember_password = false;
            }
        }
        self.persist_bookmarks_if_configured();
        Ok(())
    }

    /// Returns secret-free hydrated identity summaries keyed by canonical server URL.
    pub fn hydrated_identities(&self) -> &HashMap<String, ResolvedIdentitySummary> {
        &self.hydrated_identities
    }

    /// Returns canonical URLs whose startup hydration encountered a locked keyring.
    pub fn hydrated_locked_urls(&self) -> &HashSet<String> {
        &self.hydrated_locked_urls
    }

    /// Passively hydrates secret-free saved identity badges and remembered-password
    /// presence flags for known bookmark/recent/owner URLs (zero network calls,
    /// zero mic/audio init, zero auth prompts).
    pub fn hydrate_saved_identities(&mut self) {
        let mut urls: Vec<String> = Vec::new();
        let mut seen = HashSet::new();
        let mut push_url = |raw: &str| {
            if let Ok(canonical) = normalize_server_url(raw) {
                if seen.insert(canonical.clone()) {
                    urls.push(canonical);
                }
            }
        };
        for bm in &self.bookmarks {
            push_url(&bm.base_url);
        }
        for bm in &self.recent_bookmarks {
            push_url(&bm.base_url);
        }
        for url in self.account_password_owners.keys() {
            push_url(url);
        }

        for canonical in urls {
            match self.credential_store.load_auth_session(&canonical) {
                Ok(Some(session)) => {
                    let summary = session.redacted_summary(true, false);
                    self.hydrated_identities.insert(canonical.clone(), summary);
                    self.hydrated_locked_urls.remove(&canonical);
                }
                Ok(None) => {
                    self.hydrated_identities.remove(&canonical);
                    self.hydrated_locked_urls.remove(&canonical);
                }
                Err(err) if err.is_transient_lock() => {
                    self.hydrated_locked_urls.insert(canonical.clone());
                }
                Err(_) => {}
            }
            match self.credential_store.has_account_password(&canonical) {
                Ok(true) => {
                    self.remembered_password_urls.insert(canonical);
                }
                Ok(false) => {
                    self.remembered_password_urls.remove(&canonical);
                }
                Err(err) if err.is_transient_lock() => {
                    self.hydrated_locked_urls.insert(canonical);
                }
                Err(_) => {}
            }
        }
    }

    /// Returns a cloned handle to the configured credential store.
    pub fn credential_store(&self) -> Arc<dyn SecureCredentialStore> {
        Arc::clone(&self.credential_store)
    }

    /// Returns the strictly secret-free active account summary, if any.
    pub fn auth_summary(&self) -> Option<&ResolvedIdentitySummary> {
        self.active_auth_summary.as_ref()
    }

    /// Returns the server-confirmed join token identity, if a join token is active.
    pub fn active_join_token_identity(&self) -> Option<&str> {
        self.active_join_token_identity
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
    }

    /// Returns `true` when authenticated as a non-guest server account.
    pub fn is_signed_in_account(&self) -> bool {
        self.active_auth_summary
            .as_ref()
            .is_some_and(|s| !s.is_guest)
    }

    /// Returns `true` when the credential store is transiently locked for a cached identity.
    pub fn is_credential_store_locked(&self) -> bool {
        self.active_auth_summary
            .as_ref()
            .is_some_and(|s| s.is_credential_store_locked)
    }

    /// Returns whether DM send recently hit HTTP `403 account_required`.
    pub fn direct_message_requires_account(&self) -> bool {
        self.direct_message_requires_account
    }

    /// Updates the `direct_message_requires_account` flag.
    pub fn set_direct_message_requires_account(&mut self, required: bool) {
        self.direct_message_requires_account = required;
    }

    /// Captures the full stale-response guard for an outgoing async auth request.
    pub fn capture_auth_scope(&self) -> AuthScopeGuard {
        AuthScopeGuard {
            epoch: self.connection_epoch,
            scope_gen: self.session_scope_generation,
            auth_gen: self.auth_generation,
            server_key: self.server_key(),
        }
    }

    /// Returns `true` only when connection epoch, session scope, auth generation,
    /// and canonical server URL all still match `scope`.
    pub fn is_auth_scope_current(&self, scope: &AuthScopeGuard) -> bool {
        self.is_connected
            && self.connection_epoch == scope.epoch
            && self.session_scope_generation == scope.scope_gen
            && self.auth_generation == scope.auth_gen
            && !scope.server_key.is_empty()
            && self.server_key() == scope.server_key
    }

    /// Returns the authoritative local identity:
    /// 1. Server-confirmed `active_join_token_identity` (bound to `active_join_token`)
    /// 2. Signed-in (or lock-preserved) account `user_id`
    /// 3. Guest `active_bookmark.identity`
    pub fn effective_local_identity(&self) -> Option<&str> {
        if let Some(id) = self.active_join_token_identity() {
            return Some(id);
        }
        if let Some(ref summary) = self.active_auth_summary {
            let id = summary.user_id.trim();
            if !summary.is_guest && !id.is_empty() {
                return Some(id);
            }
        }
        self.active_bookmark
            .as_ref()
            .map(|b| b.identity.trim())
            .filter(|s| !s.is_empty())
    }

    /// Returns the authoritative local display name matching [`effective_local_identity`].
    /// Never leaks raw `usr_...` account IDs when a display name or username is available,
    /// falling back to `"Member"` for non-guest accounts.
    pub fn effective_local_display_name(&self) -> Option<&str> {
        if let Some(ref summary) = self.active_auth_summary {
            if !summary.is_guest {
                return Some(summary.preferred_display_label());
            }
        }
        if let Some(bookmark) = self.active_bookmark.as_ref() {
            if bookmark.auth_mode == BookmarkAuthMode::Account {
                return Some(preferred_display_label_parts(
                    Some(&bookmark.display_name),
                    bookmark.saved_username.as_deref(),
                    Some(&bookmark.identity),
                    false,
                ));
            }
            let name = bookmark.display_name.trim();
            if !name.is_empty() && !name.starts_with("usr_") {
                return Some(name);
            }
            let id = bookmark.identity.trim();
            if !id.is_empty() {
                return Some(id);
            }
        }
        if let Some(ref summary) = self.active_auth_summary {
            return Some(summary.preferred_display_label());
        }
        self.effective_local_identity()
    }

    fn local_sender_identity_and_display_name(&self) -> (String, String) {
        match self.effective_local_identity() {
            Some(id) => {
                let fallback = if self.is_signed_in_account() || id.starts_with("usr_") {
                    "Member"
                } else {
                    id
                };
                let display = self
                    .effective_local_display_name()
                    .filter(|s| {
                        !s.is_empty() && (!self.is_signed_in_account() || !s.starts_with("usr_"))
                    })
                    .unwrap_or(fallback);
                (id.to_string(), display.to_string())
            }
            None => ("local".to_string(), "You".to_string()),
        }
    }

    /// Returns the current local identity (trimmed), delegating to [`effective_local_identity`].
    pub fn local_identity(&self) -> Option<&str> {
        self.effective_local_identity()
    }

    /// Loads the stored auth session for the active server without downgrading on lock.
    pub fn load_stored_auth_session(
        &self,
    ) -> Result<Option<StoredAuthSession>, CredentialStoreError> {
        let Some(base_url) = self.active_bookmark.as_ref().map(|b| b.base_url.as_str()) else {
            return Ok(None);
        };
        self.credential_store.load_auth_session(base_url)
    }

    /// Loads the active server's access token from the credential store, propagating
    /// [`CredentialStoreError::InteractionNotAllowed`] so callers never downgrade to Guest.
    pub fn current_auth_access_token(&self) -> Result<Option<String>, CredentialStoreError> {
        let Some(session) = self.load_stored_auth_session()? else {
            return Ok(None);
        };
        Ok(session
            .access_token
            .map(|t| t.trim().to_string())
            .filter(|t| !t.is_empty()))
    }

    /// Resolves any stored credentials for the active server without downgrading on lock.
    pub fn resolve_stored_auth_for_active_server(&mut self) {
        let Some(base_url) = self.active_bookmark.as_ref().map(|b| b.base_url.clone()) else {
            self.active_auth_summary = None;
            return;
        };
        match self
            .resolved_identity_cache
            .resolve_for_reconnect(&base_url, self.credential_store.as_ref())
        {
            IdentityResolutionOutcome::Resolved { summary, .. } => {
                self.active_auth_summary = Some(summary);
            }
            IdentityResolutionOutcome::DeferredLocked { cached_identity } => {
                self.active_auth_summary = cached_identity;
            }
            IdentityResolutionOutcome::PreservedCached { summary } => {
                self.active_auth_summary = Some(summary);
            }
            IdentityResolutionOutcome::None => {
                self.active_auth_summary = None;
            }
            IdentityResolutionOutcome::Failed {
                cached_identity, ..
            } => {
                self.active_auth_summary = cached_identity;
            }
        }
    }

    /// Marks the active server's cached identity as transiently locked without downgrading.
    pub fn mark_credential_store_locked(&mut self, scope: &AuthScopeGuard) -> bool {
        if !self.is_auth_scope_current(scope) {
            return false;
        }
        let Some(base_url) = self.active_bookmark.as_ref().map(|b| b.base_url.clone()) else {
            return false;
        };
        self.resolved_identity_cache.set_locked(&base_url, true);
        if let Some(ref mut summary) = self.active_auth_summary {
            summary.is_credential_store_locked = true;
        }
        self.auth_generation = self.auth_generation.wrapping_add(1);
        true
    }

    /// Commits a newly authenticated session if `scope` is still current.
    ///
    /// Clears any stale Guest join token binding immediately (bumping
    /// `session_scope_generation`) so callers never reuse an old Guest token for
    /// DMs, and returns `Some(channel_id)` when the user is currently in a voice
    /// channel that must be immediately re-minted with `Authorization: Bearer`.
    pub fn apply_auth_session(
        &mut self,
        scope: &AuthScopeGuard,
        resp: &AuthSessionResponse,
    ) -> Result<Option<String>, CredentialStoreError> {
        if !self.is_auth_scope_current(scope) {
            return Ok(None);
        }
        let Some(base_url) = self.active_bookmark.as_ref().map(|b| b.base_url.clone()) else {
            return Ok(None);
        };
        let canonical_url =
            normalize_server_url(&base_url).unwrap_or_else(|_| normalize_server_key(&base_url));
        let stored = StoredAuthSession {
            canonical_server_url: canonical_url.clone(),
            user: resp.user.clone(),
            refresh_token: resp.refresh_token.clone(),
            refresh_expires_at: resp.refresh_expires_at.clone(),
            access_token: Some(resp.access_token.clone()),
            access_expires_at: Some(resp.access_expires_at.clone()),
            family_id: resp.family_id.clone(),
            auth_method: resp.auth_method.clone(),
            roles: Vec::new(),
            updated_at: resp.user.last_seen_at.clone(),
        };
        let (has_stored_creds, is_locked) = match self.credential_store.save_auth_session(&stored) {
            Ok(()) => (true, false),
            Err(err) => {
                self.push_toast(
                    "Session saved in memory only",
                    credential_save_failure_notice(&err),
                    ToastSeverity::Warning,
                );
                (false, err.is_transient_lock())
            }
        };
        let summary = stored.redacted_summary(has_stored_creds, is_locked);
        self.resolved_identity_cache.store(summary.clone());
        if has_stored_creds {
            self.hydrated_identities
                .insert(canonical_url, summary.clone());
        }
        self.active_auth_summary = Some(summary);
        self.direct_message_requires_account = false;
        self.auth_generation = self.auth_generation.wrapping_add(1);
        let remint_channel = self.voice.active_channel_id().map(str::to_string);
        let had_token = self.active_join_token.is_some();
        self.clear_active_join_token();
        if !had_token {
            self.session_scope_generation = self.session_scope_generation.wrapping_add(1);
        }
        Ok(remint_channel)
    }

    /// Commits validated `GET /api/v1/auth/me` metadata when `scope` is still current.
    pub fn apply_auth_me(
        &mut self,
        scope: &AuthScopeGuard,
        me: &AuthMeResponse,
    ) -> Result<bool, CredentialStoreError> {
        if !self.is_auth_scope_current(scope) {
            return Ok(false);
        }
        let Some(base_url) = self.active_bookmark.as_ref().map(|b| b.base_url.clone()) else {
            return Ok(false);
        };
        let canonical_url =
            normalize_server_url(&base_url).unwrap_or_else(|_| normalize_server_key(&base_url));
        let summary = ResolvedIdentitySummary {
            canonical_server_url: canonical_url.clone(),
            user_id: me.user.user_id.clone(),
            display_name: me.user.display_name.clone(),
            username: me.user.username.clone(),
            provider: me.user.provider,
            auth_method: me.auth_method.clone(),
            roles: self
                .active_auth_summary
                .as_ref()
                .map(|s| s.roles.clone())
                .unwrap_or_default(),
            is_guest: me.user.provider == mumbo_core::AuthIdentityProvider::Guest,
            has_stored_credentials: self
                .active_auth_summary
                .as_ref()
                .is_none_or(|s| s.has_stored_credentials),
            is_credential_store_locked: false,
        };
        self.resolved_identity_cache.store(summary.clone());
        if summary.has_stored_credentials {
            self.hydrated_identities
                .insert(canonical_url, summary.clone());
        }
        self.active_auth_summary = Some(summary);
        self.auth_generation = self.auth_generation.wrapping_add(1);
        Ok(true)
    }

    /// Persists rotated tokens returned by `POST /api/v1/auth/refresh` when `scope` is current.
    /// On `InteractionNotAllowed`, preserves the cached identity marked locked without downgrading.
    pub fn apply_refreshed_auth_session(
        &mut self,
        scope: &AuthScopeGuard,
        resp: &AuthSessionResponse,
    ) -> Result<bool, CredentialStoreError> {
        if !self.is_auth_scope_current(scope) {
            return Ok(false);
        }
        let Some(base_url) = self.active_bookmark.as_ref().map(|b| b.base_url.clone()) else {
            return Ok(false);
        };
        let canonical_url =
            normalize_server_url(&base_url).unwrap_or_else(|_| normalize_server_key(&base_url));
        let stored = StoredAuthSession {
            canonical_server_url: canonical_url.clone(),
            user: resp.user.clone(),
            refresh_token: resp.refresh_token.clone(),
            refresh_expires_at: resp.refresh_expires_at.clone(),
            access_token: Some(resp.access_token.clone()),
            access_expires_at: Some(resp.access_expires_at.clone()),
            family_id: resp.family_id.clone(),
            auth_method: resp.auth_method.clone(),
            roles: self
                .active_auth_summary
                .as_ref()
                .map(|s| s.roles.clone())
                .unwrap_or_default(),
            updated_at: resp.user.last_seen_at.clone(),
        };
        if let Err(err) = self.credential_store.save_auth_session(&stored) {
            if err.is_transient_lock() {
                self.mark_credential_store_locked(scope);
            }
            return Err(err);
        }
        let summary = stored.redacted_summary(true, false);
        self.resolved_identity_cache.store(summary.clone());
        self.hydrated_identities
            .insert(canonical_url, summary.clone());
        self.active_auth_summary = Some(summary);
        self.auth_generation = self.auth_generation.wrapping_add(1);
        Ok(true)
    }

    /// Applies a Bearer-authenticated join token minted right after sign-in,
    /// forcing a clean voice transport reconnect (never warm-switching a Guest room).
    pub fn apply_post_auth_join_token(
        &mut self,
        scope: &AuthScopeGuard,
        channel_id: &str,
        token: &JoinTokenResponse,
        routing: &JoinTokenNodeRouting,
        server_timing: TokenServerTiming,
        token_mint_ms: u64,
    ) -> Result<bool, SessionError> {
        if !self.is_auth_scope_current(scope) {
            return Ok(false);
        }
        self.invalidate_switch_for_teardown();
        self.reset_audio_mix_room_state();
        self.voice.reset_audio_mix();
        let _ = self.voice.disconnect();
        let gen = self.begin_channel_switch(channel_id);
        self.record_server_timing(server_timing, token_mint_ms);
        self.apply_join_token_with_routing_for_generation(gen, channel_id, token, routing)
    }

    /// Clears stale Guest join token and voice bindings when post-sign-in re-mint fails,
    /// keeping the newly signed-in account summary intact so callers never reuse the old Guest token.
    pub fn clear_stale_session_after_remint_failure(&mut self, scope: &AuthScopeGuard) -> bool {
        if !self.is_auth_scope_current(scope) {
            return false;
        }
        self.stop_live_media_and_wipe_whip();
        self.active_node_routing = JoinTokenNodeRouting::default();
        let _ = self.stop_loopback();
        self.force_stop_local_mic_preview();
        let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
        self.invalidate_switch_for_teardown();
        self.reset_audio_mix_room_state();
        self.voice.reset_audio_mix();
        let _ = self.voice.disconnect();
        self.auth_generation = self.auth_generation.wrapping_add(1);
        true
    }

    /// Clears a permanently revoked/expired stored session when `scope` is still current.
    pub fn apply_revoked_auth_session(&mut self, scope: &AuthScopeGuard) -> bool {
        if !self.is_auth_scope_current(scope) {
            return false;
        }
        if let Some(base_url) = self.active_bookmark.as_ref().map(|b| b.base_url.clone()) {
            let _ = self.credential_store.delete_auth_session(&base_url);
            self.resolved_identity_cache.remove(&base_url);
            if let Ok(canonical) = normalize_server_url(&base_url) {
                self.hydrated_identities.remove(&canonical);
                self.hydrated_locked_urls.remove(&canonical);
            }
        }
        self.active_auth_summary = None;
        self.auth_generation = self.auth_generation.wrapping_add(1);
        self.session_scope_generation = self.session_scope_generation.wrapping_add(1);
        self.push_toast(
            "Session expired",
            "Your session has expired. Please sign in again.",
            ToastSeverity::Warning,
        );
        true
    }

    /// Completes explicit user Sign Out when `scope` is still current, wiping stored
    /// auth session AND saved account password, clearing join tokens/DMs, and disconnecting voice.
    pub fn apply_logout(&mut self, scope: &AuthScopeGuard) -> Result<bool, CredentialStoreError> {
        if !self.is_auth_scope_current(scope) {
            return Ok(false);
        }
        self.connect_generation = self.connect_generation.wrapping_add(1);
        if let Some(base_url) = self.active_bookmark.as_ref().map(|b| b.base_url.clone()) {
            self.credential_store.delete_auth_session(&base_url)?;
            self.delete_account_password_unconditional(&base_url)?;
            self.resolved_identity_cache.remove(&base_url);
            if let Ok(canonical) = normalize_server_url(&base_url) {
                self.hydrated_identities.remove(&canonical);
                self.hydrated_locked_urls.remove(&canonical);
            }
        }
        self.stop_live_media_and_wipe_whip();
        self.active_node_routing = JoinTokenNodeRouting::default();
        let _ = self.stop_loopback();
        self.force_stop_local_mic_preview();
        let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
        self.invalidate_switch_for_teardown();
        self.reset_audio_mix_room_state();
        self.voice.reset_audio_mix();
        let _ = self.voice.disconnect();
        self.remote_user_effects.clear();
        self.clear_read_receipt_state();
        self.clear_direct_and_mention_state();
        self.typing_tracker.clear_all();
        self.active_auth_summary = None;
        self.direct_message_requires_account = false;
        self.auth_generation = self.auth_generation.wrapping_add(1);
        self.session_scope_generation = self.session_scope_generation.wrapping_add(1);
        self.push_toast(
            "Signed out",
            "Signed out and cleared saved credentials.",
            ToastSeverity::Info,
        );
        Ok(true)
    }

    /// Explicit Sign Out for a saved Welcome Hub server (when not currently connected).
    /// Wipes stored auth session, remembered password, owner metadata, and bookmark flags.
    pub fn apply_logout_for_server(
        &mut self,
        server_url: &str,
    ) -> Result<(), CredentialStoreError> {
        let canonical =
            normalize_server_url(server_url).map_err(CredentialStoreError::InvalidServerUrl)?;
        self.connect_generation = self.connect_generation.wrapping_add(1);
        self.credential_store.delete_auth_session(&canonical)?;
        self.delete_account_password_unconditional(&canonical)?;
        self.resolved_identity_cache.remove(&canonical);
        self.hydrated_identities.remove(&canonical);
        self.hydrated_locked_urls.remove(&canonical);
        if self
            .active_bookmark
            .as_ref()
            .and_then(|b| normalize_server_url(&b.base_url).ok())
            .as_deref()
            == Some(canonical.as_str())
        {
            self.active_auth_summary = None;
            self.auth_generation = self.auth_generation.wrapping_add(1);
        }
        self.push_toast(
            "Signed out",
            "Signed out and cleared saved credentials.",
            ToastSeverity::Info,
        );
        Ok(())
    }

    /// Clears all channel and DM read-receipt caches and cursor state.
    pub fn clear_read_receipt_state(&mut self) {
        self.channel_read_cursors.clear();
        self.channel_unread_counts.clear();
        self.channel_read_summaries.clear();
        self.last_reported_channel_cursor.clear();
        self.direct_self_cursors.clear();
        self.direct_peer_receipts.clear();
        self.direct_unread_counts.clear();
        self.last_reported_direct_cursor.clear();
    }

    /// Returns unread count for `channel_id`.
    pub fn channel_unread_count(&self, channel_id: &str) -> u64 {
        self.channel_unread_counts
            .get(channel_id)
            .copied()
            .unwrap_or(0)
    }

    /// Returns unread count for DM `peer_identity`.
    pub fn direct_unread_count(&self, peer_identity: &str) -> u64 {
        self.direct_unread_counts
            .get(peer_identity)
            .copied()
            .unwrap_or(0)
    }

    /// Counts distinct non-self readers whose cursor covers `(message_id, message_seq)`.
    pub fn channel_read_cursor_summary(
        &self,
        channel_id: &str,
        message_id: &str,
        message_seq: Option<u64>,
    ) -> usize {
        let Some(cursors) = self.channel_read_cursors.get(channel_id) else {
            return 0;
        };
        let excluded = self.local_identity();
        let mut readers = HashSet::new();
        for cursor in cursors {
            let reader = cursor.identity.trim();
            if reader.is_empty() || Some(reader) == excluded {
                continue;
            }
            if read_cursor_covers_message(
                &cursor.last_read_message_id,
                cursor.last_read_seq,
                message_id,
                message_seq,
            ) {
                readers.insert(reader);
            }
        }
        readers.len()
    }

    /// Returns stored DM peer receipt (which strictly omits `unread_count`).
    pub fn direct_peer_receipt(&self, peer_identity: &str) -> Option<&PeerReadReceipt> {
        self.direct_peer_receipts.get(peer_identity)
    }

    /// Returns whether a channel read-cursor PUT should be sent (strictly advancing & non-duplicate).
    pub fn should_report_channel_read_cursor(
        &self,
        channel_id: &str,
        message_id: &str,
        message_seq: Option<u64>,
    ) -> bool {
        let cur = self.last_reported_channel_cursor.get(channel_id);
        read_cursor_should_advance(
            cur.map(|(id, _)| id.as_str()),
            cur.and_then(|(_, s)| *s),
            message_id,
            message_seq,
        )
    }

    /// Records the last reported channel read cursor monotonically.
    pub fn record_reported_channel_read_cursor(
        &mut self,
        channel_id: &str,
        message_id: &str,
        message_seq: Option<u64>,
    ) {
        if self.should_report_channel_read_cursor(channel_id, message_id, message_seq) {
            self.last_reported_channel_cursor.insert(
                channel_id.to_string(),
                (message_id.to_string(), message_seq),
            );
        }
    }

    /// Applies optional unread summaries from `GET /api/v1/channels` (Bearer-auth only).
    /// Guards writes strictly on initial or non-regressing advancing cursors.
    pub fn apply_channel_read_summaries(
        &mut self,
        summaries: &HashMap<String, ChannelReadSummary>,
    ) {
        let local_id = self.local_identity().map(str::to_string);
        for (channel_id, summary) in summaries {
            let prev = self.channel_read_summaries.get(channel_id);
            let known_self_cursor = local_id.as_deref().and_then(|lid| {
                self.channel_read_cursors
                    .get(channel_id)
                    .and_then(|list| list.iter().find(|c| c.identity.trim() == lid))
            });
            let should_write_unread = match summary
                .last_read_message_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            {
                Some(new_id) => {
                    if let Some(sc) = known_self_cursor {
                        let candidate_seq =
                            self.messages_by_channel.get(channel_id).and_then(|msgs| {
                                msgs.iter()
                                    .find(|m| m.server_id.as_deref() == Some(new_id))
                                    .and_then(|m| m.seq)
                            });
                        read_cursor_should_advance(
                            Some(&sc.last_read_message_id),
                            sc.last_read_seq,
                            new_id,
                            candidate_seq,
                        )
                    } else if let Some(old) = prev {
                        let old_id = old.last_read_message_id.as_deref().map(str::trim);
                        old_id.is_none() || old_id != Some(new_id)
                    } else {
                        true
                    }
                }
                None => {
                    known_self_cursor.is_none() && prev.is_none_or(|o| o.unread_count.is_none())
                }
            };
            if should_write_unread {
                if let Some(count) = summary.unread_count {
                    if count == 0 {
                        self.channel_unread_counts.remove(channel_id);
                    } else {
                        self.channel_unread_counts.insert(channel_id.clone(), count);
                    }
                }
                self.channel_read_summaries
                    .insert(channel_id.clone(), summary.clone());
            }
        }
    }

    /// Applies a single `ReadCursor` into `channel_read_cursors` monotonically.
    /// Preserves existing profile metadata when omitted and clears `avatar_etag`
    /// when `has_avatar == Some(false)`. Updates `channel_unread_counts` only when
    /// `is_self` and the cursor advances.
    pub fn apply_channel_read_cursor(&mut self, cursor: &ReadCursor) -> bool {
        let ch = cursor.channel_id.trim();
        let reader = cursor.identity.trim();
        let msg_id = cursor.last_read_message_id.trim();
        if ch.is_empty() || reader.is_empty() || msg_id.is_empty() {
            return false;
        }
        let is_self = self.local_identity() == Some(reader);
        let list = self.channel_read_cursors.entry(ch.to_string()).or_default();
        let mut changed = false;
        let mut advanced = false;
        if let Some(existing) = list.iter_mut().find(|c| c.identity.trim() == reader) {
            if read_cursor_should_advance(
                Some(&existing.last_read_message_id),
                existing.last_read_seq,
                msg_id,
                cursor.last_read_seq,
            ) {
                existing.last_read_message_id = msg_id.to_string();
                existing.last_read_seq = cursor.last_read_seq;
                existing.unread_count = cursor.unread_count;
                if !cursor.updated_at.trim().is_empty() {
                    existing.updated_at = cursor.updated_at.clone();
                }
                let _ = merge_reader_profile_metadata(
                    &mut existing.display_name,
                    &mut existing.has_avatar,
                    &mut existing.avatar_etag,
                    cursor.display_name.as_deref(),
                    cursor.has_avatar,
                    cursor.avatar_etag.as_deref(),
                );
                changed = true;
                advanced = true;
            } else if read_cursor_is_same_position(
                &existing.last_read_message_id,
                existing.last_read_seq,
                msg_id,
                cursor.last_read_seq,
            ) {
                changed = merge_reader_profile_metadata(
                    &mut existing.display_name,
                    &mut existing.has_avatar,
                    &mut existing.avatar_etag,
                    cursor.display_name.as_deref(),
                    cursor.has_avatar,
                    cursor.avatar_etag.as_deref(),
                );
            }
        } else {
            let mut normalized = cursor.clone();
            normalized.display_name = None;
            normalized.has_avatar = None;
            normalized.avatar_etag = None;
            let _ = merge_reader_profile_metadata(
                &mut normalized.display_name,
                &mut normalized.has_avatar,
                &mut normalized.avatar_etag,
                cursor.display_name.as_deref(),
                cursor.has_avatar,
                cursor.avatar_etag.as_deref(),
            );
            list.push(normalized);
            changed = true;
            advanced = true;
        }
        if is_self {
            if advanced {
                if cursor.unread_count == 0 {
                    self.channel_unread_counts.remove(ch);
                } else {
                    self.channel_unread_counts.insert(
                        ch.to_string(),
                        u64::try_from(cursor.unread_count).unwrap_or(u64::MAX),
                    );
                }
            }
            // Always record self cursor monotonically (even if `changed == false`)
            // so a replayed/SSE-first cursor never leaves `last_reported` behind.
            self.record_reported_channel_read_cursor(ch, msg_id, cursor.last_read_seq);
        }
        if changed {
            self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
        }
        changed
    }

    /// Applies a `GET /api/v1/channels/{id}/read-cursors` response monotonically.
    pub fn apply_channel_read_cursors_response(
        &mut self,
        resp: &ChannelReadCursorsResponse,
    ) -> bool {
        let mut changed = false;
        for cursor in &resp.read_cursors {
            if cursor.channel_id.trim().is_empty() {
                continue;
            }
            if self.apply_channel_read_cursor(cursor) {
                changed = true;
            }
        }
        changed
    }

    /// Applies a `GET/PUT /api/v1/direct-messages/{identity}/read-cursor` response
    /// with fail-closed local identity validation.
    pub fn apply_direct_read_cursor_response(&mut self, resp: &DirectReadCursorResponse) -> bool {
        let Some(local_id) = self.local_identity().map(str::to_string) else {
            return false;
        };
        if resp.self_cursor.identity.trim() != local_id {
            return false;
        }
        let peer = resp.peer_identity.trim();
        if peer.is_empty() || resp.self_cursor.peer_identity.trim() != peer {
            return false;
        }
        self.apply_direct_cursors_inner(peer, Some(&resp.self_cursor), resp.peer_cursor.as_ref())
    }

    /// Applies a `GET /api/v1/direct-messages/{identity}` response's messages and
    /// read cursors with fail-closed local identity validation.
    pub fn apply_direct_history(
        &mut self,
        peer_identity: &str,
        resp: &DirectMessageListResponse,
    ) -> bool {
        let Some(local_id) = self.local_identity().map(str::to_string) else {
            return false;
        };
        let peer = peer_identity.trim();
        if peer.is_empty() || peer == local_id {
            return false;
        }
        let mut changed = false;
        for dto in &resp.messages {
            let sender = dto.sender_identity.trim();
            let recip = dto
                .recipient_identity
                .as_deref()
                .map(str::trim)
                .unwrap_or("");
            if dto.scope != crate::attachments::MessageScope::Direct {
                continue;
            }
            if !((sender == local_id && recip == peer) || (sender == peer && recip == local_id)) {
                continue;
            }
            if self.upsert_direct_message(peer, dto, false) {
                changed = true;
            }
        }
        let valid_self = resp
            .self_cursor
            .as_ref()
            .filter(|c| c.identity.trim() == local_id && c.peer_identity.trim() == peer);
        let valid_peer = resp
            .peer_cursor
            .as_ref()
            .filter(|p| p.identity.trim() == peer);
        if self.apply_direct_cursors_inner(peer, valid_self, valid_peer) {
            changed = true;
        }
        changed
    }

    fn apply_direct_cursors_inner(
        &mut self,
        peer: &str,
        self_cursor: Option<&DirectReadCursor>,
        peer_cursor: Option<&PeerReadReceipt>,
    ) -> bool {
        let mut changed = false;
        if let Some(sc) = self_cursor {
            let existing = self.direct_self_cursors.get(peer);
            let should_update = existing.is_none()
                || read_cursor_should_advance(
                    existing.map(|e| e.last_read_message_id.as_str()),
                    existing.and_then(|e| e.last_read_seq),
                    &sc.last_read_message_id,
                    sc.last_read_seq,
                );
            if should_update {
                self.direct_self_cursors
                    .insert(peer.to_string(), sc.clone());
                if sc.unread_count == 0 {
                    self.direct_unread_counts.remove(peer);
                } else {
                    self.direct_unread_counts
                        .insert(peer.to_string(), sc.unread_count);
                }
                if !sc.last_read_message_id.trim().is_empty() {
                    let cur = self.last_reported_direct_cursor.get(peer);
                    if read_cursor_should_advance(
                        cur.map(|(id, _)| id.as_str()),
                        cur.and_then(|(_, s)| *s),
                        &sc.last_read_message_id,
                        sc.last_read_seq,
                    ) {
                        self.last_reported_direct_cursor.insert(
                            peer.to_string(),
                            (sc.last_read_message_id.clone(), sc.last_read_seq),
                        );
                    }
                }
                changed = true;
            }
        }
        if let Some(pc) = peer_cursor {
            if !pc.last_read_message_id.trim().is_empty() {
                if let Some(existing) = self.direct_peer_receipts.get_mut(peer) {
                    if read_cursor_should_advance(
                        Some(existing.last_read_message_id.as_str()),
                        existing.last_read_seq,
                        &pc.last_read_message_id,
                        pc.last_read_seq,
                    ) {
                        existing.last_read_message_id = pc.last_read_message_id.clone();
                        existing.last_read_seq = pc.last_read_seq;
                        if pc
                            .updated_at
                            .as_deref()
                            .is_some_and(|s| !s.trim().is_empty())
                        {
                            existing.updated_at = pc.updated_at.clone();
                        }
                        let _ = merge_reader_profile_metadata(
                            &mut existing.display_name,
                            &mut existing.has_avatar,
                            &mut existing.avatar_etag,
                            pc.display_name.as_deref(),
                            pc.has_avatar,
                            pc.avatar_etag.as_deref(),
                        );
                        changed = true;
                    } else if read_cursor_is_same_position(
                        &existing.last_read_message_id,
                        existing.last_read_seq,
                        &pc.last_read_message_id,
                        pc.last_read_seq,
                    ) && merge_reader_profile_metadata(
                        &mut existing.display_name,
                        &mut existing.has_avatar,
                        &mut existing.avatar_etag,
                        pc.display_name.as_deref(),
                        pc.has_avatar,
                        pc.avatar_etag.as_deref(),
                    ) {
                        changed = true;
                    }
                } else {
                    let mut normalized = pc.clone();
                    normalized.display_name = None;
                    normalized.has_avatar = None;
                    normalized.avatar_etag = None;
                    let _ = merge_reader_profile_metadata(
                        &mut normalized.display_name,
                        &mut normalized.has_avatar,
                        &mut normalized.avatar_etag,
                        pc.display_name.as_deref(),
                        pc.has_avatar,
                        pc.avatar_etag.as_deref(),
                    );
                    self.direct_peer_receipts
                        .insert(peer.to_string(), normalized);
                    changed = true;
                }
            }
        }
        changed
    }

    /// Merges a `GET /api/v1/channels/{id}/messages` page into the channel timeline
    /// with `id` / `client_msg_id` deduplication, and applies optional read cursors.
    pub fn apply_channel_history(
        &mut self,
        channel_id: &str,
        response: &MessageListResponse,
    ) -> bool {
        let mut changed = false;
        for dto in &response.messages {
            if self.upsert_server_message(channel_id, dto, false) {
                changed = true;
            }
        }
        if let Some(ref rc) = response.read_cursor {
            if self.apply_channel_read_cursor(rc) {
                changed = true;
            }
        }
        if let Some(ref list) = response.read_cursors {
            for rc in list {
                if self.apply_channel_read_cursor(rc) {
                    changed = true;
                }
            }
        }
        if changed {
            self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
        }
        changed
    }

    /// Upserts a server-authoritative [`MessageDto`] into `channel_id`, deduplicating
    /// strictly by `server_id` and non-empty `client_msg_id`.
    pub fn upsert_server_message(
        &mut self,
        channel_id: &str,
        dto: &MessageDto,
        increment_unread_if_background: bool,
    ) -> bool {
        let ch = channel_id.trim();
        let server_id = dto.id.trim();
        if ch.is_empty() || server_id.is_empty() {
            return false;
        }
        // Fail-closed timeline isolation: direct messages NEVER enter `messages_by_channel`.
        if dto.scope == crate::attachments::MessageScope::Direct
            || dto
                .recipient_identity
                .as_deref()
                .is_some_and(|r| !r.trim().is_empty())
        {
            return false;
        }
        let client_id = dto.client_msg_id.trim();
        let seq = (dto.seq > 0).then_some(dto.seq as u64);
        let valid_attachments: Vec<String> = dto
            .attachment_ids
            .iter()
            .filter(|id| is_valid_attachment_id(id))
            .take(MAX_ATTACHMENTS_PER_MESSAGE)
            .cloned()
            .collect();
        let local_id = self.local_identity().map(str::to_string);
        let is_local = local_id.as_deref() == Some(dto.sender_identity.trim());
        let display_name = if dto.sender_display_name.trim().is_empty() {
            dto.sender_identity.clone()
        } else {
            dto.sender_display_name.clone()
        };
        let ts_label = format_message_timestamp_label(&dto.created_at);

        let messages = self.messages_by_channel.entry(ch.to_string()).or_default();
        if let Some(existing) = messages.iter_mut().find(|m| {
            m.server_id.as_deref() == Some(server_id)
                || (!client_id.is_empty() && m.client_msg_id.as_deref() == Some(client_id))
        }) {
            let mut updated = false;
            if existing.server_id.as_deref() != Some(server_id) {
                existing.server_id = Some(server_id.to_string());
                updated = true;
            }
            if !client_id.is_empty() && existing.client_msg_id.as_deref() != Some(client_id) {
                existing.client_msg_id = Some(client_id.to_string());
                updated = true;
            }
            if let Some(new_seq) = seq {
                if existing.seq.is_none_or(|cur| new_seq > cur) {
                    existing.seq = Some(new_seq);
                    updated = true;
                }
            }
            let is_deleted = dto.deleted_at.is_some();
            let next_body = if is_deleted {
                String::new()
            } else {
                dto.body.clone()
            };
            let next_attachments = if is_deleted {
                Vec::new()
            } else {
                valid_attachments
            };
            let next_mentions = if is_deleted {
                Vec::new()
            } else {
                dto.mention_identities.clone()
            };
            let next_mention_all = !is_deleted && dto.mention_all;
            let next_reactions = if is_deleted {
                Vec::new()
            } else {
                dto.reactions.clone()
            };
            if existing.body != next_body {
                existing.body = next_body;
                updated = true;
            }
            if existing.attachment_ids != next_attachments {
                existing.attachment_ids = next_attachments;
                updated = true;
            }
            if existing.sender_display_name != display_name {
                existing.sender_display_name = display_name;
                updated = true;
            }
            if existing.mention_identities != next_mentions {
                existing.mention_identities = next_mentions;
                updated = true;
            }
            if existing.mention_all != next_mention_all {
                existing.mention_all = next_mention_all;
                updated = true;
            }
            if existing.reply_to_id != dto.reply_to_id {
                existing.reply_to_id = dto.reply_to_id.clone();
                updated = true;
            }
            if existing.edited_at != dto.edited_at {
                existing.edited_at = dto.edited_at.clone();
                updated = true;
            }
            if existing.deleted_at != dto.deleted_at {
                existing.deleted_at = dto.deleted_at.clone();
                updated = true;
            }
            if existing.reactions != next_reactions {
                existing.reactions = next_reactions;
                updated = true;
            }
            return updated;
        }

        let id = self.next_message_id;
        self.next_message_id = self.next_message_id.wrapping_add(1);
        let is_deleted = dto.deleted_at.is_some();
        let msg = ChannelMessage {
            id,
            server_id: Some(server_id.to_string()),
            client_msg_id: (!client_id.is_empty()).then(|| client_id.to_string()),
            seq,
            channel_id: ch.to_string(),
            sender_identity: dto.sender_identity.clone(),
            sender_display_name: display_name.clone(),
            body: if is_deleted {
                String::new()
            } else {
                dto.body.clone()
            },
            timestamp_label: ts_label,
            is_local,
            is_system: false,
            is_direct: false,
            direct_peer: None,
            attachment_ids: if is_deleted {
                Vec::new()
            } else {
                valid_attachments
            },
            mention_identities: if is_deleted {
                Vec::new()
            } else {
                dto.mention_identities.clone()
            },
            mention_all: !is_deleted && dto.mention_all,
            reply_to_id: dto.reply_to_id.clone(),
            edited_at: dto.edited_at.clone(),
            deleted_at: dto.deleted_at.clone(),
            reactions: if is_deleted {
                Vec::new()
            } else {
                dto.reactions.clone()
            },
        };
        if let Some(new_seq) = seq {
            let insert_at = messages
                .iter()
                .position(|m| m.seq.is_some_and(|s| s > new_seq))
                .unwrap_or(messages.len());
            messages.insert(insert_at, msg);
        } else {
            messages.push(msg);
        }

        let sender_ignored = self.ignored_identities.contains(dto.sender_identity.trim());
        let is_viewing_channel =
            self.selected_channel_id.as_deref() == Some(ch) && self.active_direct_target.is_none();
        if increment_unread_if_background && !is_local && !sender_ignored {
            if !is_viewing_channel {
                *self
                    .channel_unread_counts
                    .entry(ch.to_string())
                    .or_insert(0) += 1;
            }
            if let Some(ref local_id_str) = local_id {
                let core_msg = dto.to_core_chat_message();
                if is_message_mentioning_user(&core_msg, local_id_str) {
                    if !is_viewing_channel {
                        *self
                            .channel_mention_counts
                            .entry(ch.to_string())
                            .or_insert(0) += 1;
                    }
                    self.queue_message_alert(
                        dto,
                        &display_name,
                        ch,
                        false,
                        true,
                        is_viewing_channel,
                    );
                    if self.audio_settings.notify_chat_mention {
                        self.pending_mention_notifications
                            .push(MentionNotificationEvent {
                                channel_id: ch.to_string(),
                                message_id: server_id.to_string(),
                                sender_display_name: display_name,
                                is_mention_all: dto.mention_all,
                            });
                    }
                }
            }
        }
        true
    }

    pub fn mic_preview_error(&self) -> Option<&str> {
        self.mic_preview_error.as_deref()
    }

    /// Acquires a zero-uplink local microphone preview lease.
    pub fn acquire_local_mic_preview(&mut self) -> bool {
        match self.voice.start_local_mic_preview() {
            Ok(started) => {
                self.mic_preview_error = None;
                started
            }
            Err(err) => {
                self.mic_preview_error = Some(err.to_string());
                false
            }
        }
    }

    /// Releases a zero-uplink local microphone preview lease.
    pub fn release_local_mic_preview(&mut self) -> bool {
        match self.voice.stop_local_mic_preview() {
            Ok(stopped) => {
                if !self.voice.is_local_mic_preview_active() {
                    self.mic_preview_error = None;
                }
                stopped
            }
            Err(err) => {
                self.mic_preview_error = Some(err.to_string());
                false
            }
        }
    }

    /// Forces all active local mic preview leases closed (e.g. teardown or voice connect).
    pub fn force_stop_local_mic_preview(&mut self) -> bool {
        let stopped = self.voice.force_stop_local_mic_preview();
        self.mic_preview_error = None;
        stopped
    }

    /// Opens the unified Preferences window on `tab`, acquiring the local mic
    /// preview lease if and only if entering [`PreferencesTab::Audio`].
    pub fn open_preferences(&mut self, tab: PreferencesTab) {
        let prev = self.preferences_tab;
        self.preferences_tab = Some(tab);
        if prev != Some(PreferencesTab::Audio) && tab == PreferencesTab::Audio {
            self.acquire_local_mic_preview();
        } else if prev == Some(PreferencesTab::Audio) && tab != PreferencesTab::Audio {
            self.release_local_mic_preview();
        }
    }

    /// Updates the active Preferences tab, acquiring or releasing the local mic
    /// preview lease strictly on transitions into/out of [`PreferencesTab::Audio`].
    pub fn set_preferences_tab(&mut self, tab: PreferencesTab) {
        self.open_preferences(tab);
    }

    /// Closes the unified Preferences window and releases its mic preview lease if held.
    pub fn close_preferences(&mut self) {
        if self.preferences_tab.take() == Some(PreferencesTab::Audio) {
            self.release_local_mic_preview();
        }
    }

    /// Opens the standalone Audio Mixer workspace page and acquires a local mic preview lease.
    pub fn open_audio_mixer(&mut self) {
        if self.workspace_page != WorkspacePage::AudioMixer {
            self.workspace_page = WorkspacePage::AudioMixer;
            self.acquire_local_mic_preview();
        }
    }

    /// Leaves the standalone Audio Mixer workspace page and releases its local mic preview lease.
    pub fn close_audio_mixer(&mut self) {
        if self.workspace_page == WorkspacePage::AudioMixer {
            self.workspace_page = WorkspacePage::Channels;
            self.release_local_mic_preview();
        }
    }

    /// Toggles between [`WorkspacePage::Channels`] and [`WorkspacePage::AudioMixer`].
    pub fn toggle_audio_mixer(&mut self) {
        if self.workspace_page == WorkspacePage::AudioMixer {
            self.close_audio_mixer();
        } else {
            self.open_audio_mixer();
        }
    }

    /// Updates the active workspace page with balanced local mic preview lease transitions.
    pub fn set_workspace_page(&mut self, page: WorkspacePage) {
        match page {
            WorkspacePage::Channels => self.close_audio_mixer(),
            WorkspacePage::AudioMixer => self.open_audio_mixer(),
        }
    }

    pub fn mixer_tracks(&self) -> &[MixerTrackState] {
        &self.mixer_tracks
    }

    pub fn selected_mixer_track(&self) -> usize {
        self.selected_mixer_track
    }

    pub fn select_mixer_track(&mut self, index: usize) {
        if index < self.mixer_tracks.len() {
            self.selected_mixer_track = index;
        }
    }

    pub fn set_mixer_track_gain(&mut self, index: usize, gain: f64) -> f64 {
        let clamped = if gain.is_finite() {
            gain.clamp(0.0, 2.0)
        } else {
            1.0
        };
        if let Some(track) = self.mixer_tracks.get_mut(index) {
            track.gain = clamped;
        }
        clamped
    }

    pub fn set_mixer_track_muted(&mut self, index: usize, muted: bool) {
        if let Some(track) = self.mixer_tracks.get_mut(index) {
            track.muted = muted;
        }
    }

    pub fn set_mixer_track_bypassed(&mut self, index: usize, bypassed: bool) {
        if let Some(track) = self.mixer_tracks.get_mut(index) {
            track.bypassed = bypassed;
        }
    }

    /// Overrides post-VAD gate state for deterministic local speaking resolution.
    pub fn set_local_gate_state(&mut self, processor_active: bool, gate_open: bool) {
        self.local_processor_active = processor_active;
        self.local_gate_open_override = Some(gate_open);
        self.sync_local_speaking_context();
    }

    /// Returns whether PTT is actively held via hotkey or on-screen hold button.
    pub fn is_ptt_active(&self) -> bool {
        self.ptt_controller.is_active() || self.ptt_button_held
    }

    fn sync_local_speaking_context(&mut self) {
        let gate_open = self
            .local_gate_open_override
            .unwrap_or(self.voice.is_transmitting());
        self.voice.set_local_speaking_context(
            self.transmit_mode,
            self.is_ptt_active(),
            self.local_processor_active,
            gate_open,
        );
    }

    pub fn ptt_backend(&self) -> PttBackend {
        self.ptt_controller.backend()
    }

    pub fn ptt_hotkey(&self) -> &GlobalHotkeyBinding {
        self.ptt_controller.binding()
    }

    pub fn set_ptt_backend(&mut self, backend: PttBackend) {
        self.ptt_controller.set_backend(backend);
    }

    /// Probes the current desktop session for Wayland XDG GlobalShortcuts portal
    /// or X11 fallback, degrading cleanly to window-focus fallback.
    pub fn probe_ptt_backend(&mut self) -> PttBackend {
        let backend = probe_current_ptt_backend();
        self.ptt_controller.set_backend(backend);
        backend
    }

    /// Handles a PTT press or release event from the active global or focus fallback source.
    pub fn handle_ptt_key_event(
        &mut self,
        source: PttSource,
        pressed: bool,
    ) -> Result<(), SessionError> {
        if pressed {
            let can_transmit = self.transmit_mode.is_push_to_talk()
                && matches!(
                    self.voice.connection_state(),
                    VoiceConnectionState::Connected { .. }
                )
                && !self.voice.is_muted()
                && !self.voice.is_deafened();
            if !can_transmit {
                return Ok(());
            }
            if self.ptt_controller.on_key_down(source, Instant::now())
                == PttAction::StartTransmitting
            {
                self.voice.set_transmitting(true)?;
                self.sync_local_speaking_context();
            }
        } else if matches!(
            self.ptt_controller.on_key_up(source),
            PttAction::StopTransmitting(_)
        ) {
            self.voice.set_transmitting(false)?;
            self.sync_local_speaking_context();
        }
        Ok(())
    }

    /// Releases PTT if active via window-focus fallback when the window loses focus.
    /// Global Wayland portal and X11 holds stay active across focus changes.
    pub fn handle_window_focus_lost(&mut self) -> Result<(), SessionError> {
        if matches!(
            self.ptt_controller.on_focus_lost(),
            PttAction::StopTransmitting(_)
        ) {
            self.voice.set_transmitting(false)?;
            self.sync_local_speaking_context();
        }
        Ok(())
    }

    /// Evaluates the stuck-key failsafe timer and releases PTT if overdue.
    pub fn check_ptt_failsafe(&mut self) -> Result<bool, SessionError> {
        if matches!(
            self.ptt_controller.evaluate_failsafe(Instant::now()),
            PttAction::StopTransmitting(_)
        ) {
            self.voice.set_transmitting(false)?;
            self.sync_local_speaking_context();
            return Ok(true);
        }
        Ok(false)
    }

    /// Forces PTT release immediately (disconnect, leave, mode change, mute, or teardown).
    pub fn force_release_ptt(&mut self, reason: PttReleaseReason) -> Result<(), SessionError> {
        self.ptt_button_held = false;
        let released = matches!(
            self.ptt_controller.force_release(reason),
            PttAction::StopTransmitting(_)
        );
        if released || self.voice.is_transmitting() {
            self.voice.set_transmitting(false)?;
        }
        self.sync_local_speaking_context();
        Ok(())
    }

    pub fn audio_settings(&self) -> &AudioSettings {
        &self.audio_settings
    }

    pub fn audio_settings_mut(&mut self) -> &mut AudioSettings {
        &mut self.audio_settings
    }

    /// Enumerates audio devices lazily from the active voice transport.
    pub fn list_audio_devices(&self) -> AudioDeviceList {
        self.voice.list_audio_devices()
    }

    /// Selects the preferred audio input device without opening the microphone
    /// when disconnected. Passing `None`, empty, or [`SYSTEM_DEFAULT_DEVICE_ID`]
    /// follows the OS system default automatically.
    pub fn set_input_device(&mut self, device_id: Option<String>) -> Result<(), SessionError> {
        let normalized = if is_system_default_selection(device_id.as_deref()) {
            None
        } else {
            device_id
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        };
        self.voice.set_input_device(normalized.as_deref())?;
        self.audio_settings.selected_input_id = normalized;
        Ok(())
    }

    /// Selects the preferred audio output device. Passing `None`, empty, or
    /// [`SYSTEM_DEFAULT_DEVICE_ID`] follows the OS system default automatically.
    pub fn set_output_device(&mut self, device_id: Option<String>) -> Result<(), SessionError> {
        let normalized = if is_system_default_selection(device_id.as_deref()) {
            None
        } else {
            device_id
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        };
        self.voice.set_output_device(normalized.as_deref())?;
        self.audio_settings.selected_output_id = normalized;
        Ok(())
    }

    /// Enumerates devices and falls back cleanly to System Default (`None`) if
    /// a previously selected input or output device has been unplugged.
    pub fn reconcile_audio_devices(&mut self) -> AudioDeviceList {
        let list = self.voice.list_audio_devices();
        let next_input = resolve_selected_device_id(
            self.audio_settings.selected_input_id.as_deref(),
            &list.inputs,
        );
        if next_input != self.audio_settings.selected_input_id {
            self.audio_settings.selected_input_id = None;
            let _ = self.voice.set_input_device(None);
        }
        let next_output = resolve_selected_device_id(
            self.audio_settings.selected_output_id.as_deref(),
            &list.outputs,
        );
        if next_output != self.audio_settings.selected_output_id {
            self.audio_settings.selected_output_id = None;
            let _ = self.voice.set_output_device(None);
        }
        list
    }

    fn sync_audio_quality_to_transport(&mut self) -> Result<(), SessionError> {
        self.voice.set_audio_role(self.audio_settings.audio_role)?;
        self.voice.set_audio_quality(
            Some(self.audio_settings.audio_bitrate_bps),
            self.audio_settings.hi_res_audio,
            self.audio_settings.auto_gain_control,
        )?;
        Ok(())
    }

    /// Selects the desktop audio session role (`NonDuckingMedia` or
    /// `SystemCallMode`) and forwards it to the active voice transport.
    pub fn set_audio_role(&mut self, role: AudioRole) -> Result<(), SessionError> {
        self.voice.set_audio_role(role)?;
        self.audio_settings.audio_role = role;
        Ok(())
    }

    /// Clamps and persists the target Opus bitrate (bps) and forwards it to the
    /// active voice transport.
    pub fn set_audio_bitrate_bps(&mut self, bps: u64) -> Result<u64, SessionError> {
        let clamped = self.audio_settings.set_audio_bitrate_bps(bps);
        self.sync_audio_quality_to_transport()?;
        Ok(clamped)
    }

    /// Toggles Hi-Res Audio mode (`48 kHz` stereo, DTX off, RED/FEC on, bypasses
    /// AEC/NS/post-VAD AGC) and forwards it to the active voice transport.
    pub fn set_hi_res_audio(&mut self, enabled: bool) -> Result<(), SessionError> {
        self.audio_settings.hi_res_audio = enabled;
        self.voice_ai
            .set_hi_res_bypass(mumbo_voice::AudioProfile::Voice, enabled);
        self.sync_audio_quality_to_transport()?;
        Ok(())
    }

    /// Toggles speech-only post-VAD Auto Gain Control and forwards it to the
    /// active voice transport. Automatically bypassed when Hi-Res Audio is on.
    pub fn set_auto_gain_control(&mut self, enabled: bool) -> Result<(), SessionError> {
        self.audio_settings.auto_gain_control = enabled;
        self.sync_audio_quality_to_transport()?;
        Ok(())
    }

    /// Returns the user's preferred downlink audio mode (`Mixed` by default).
    pub fn preferred_downlink_audio_mode(&self) -> DownlinkAudioMode {
        self.audio_settings.preferred_downlink_audio_mode
    }

    /// Updates the user's preferred downlink audio mode and triggers a live
    /// in-room `Mixed <-> Direct` hot-switch when connected to a compatible
    /// non-E2EE voice channel (zero reconnect, zero token re-mint).
    pub fn set_preferred_downlink_audio_mode(&mut self, mode: DownlinkAudioMode) {
        let now_ms = self.audio_mix_now_ms();
        self.set_preferred_downlink_audio_mode_at(mode, now_ms);
    }

    /// Deterministic clock-injected variant of [`Self::set_preferred_downlink_audio_mode`].
    pub fn set_preferred_downlink_audio_mode_at(&mut self, mode: DownlinkAudioMode, now_ms: u64) {
        self.audio_settings.preferred_downlink_audio_mode = mode;
        self.persist_audio_preferences_if_configured();

        if !self.is_voice_connected() {
            return;
        }
        if self.audio_mix_is_e2ee_channel || !self.audio_mix_server_supported_for_room {
            return;
        }
        if mode == DownlinkAudioMode::Mixed
            && !self.audio_mix_mixer_healthy
            && self.voice.audio_mix_status().reason == AudioMixReason::MixerUnavailable
        {
            return;
        }

        let current_effective = self.voice.audio_mix_status().effective_mode;
        match mode {
            DownlinkAudioMode::Mixed => {
                if current_effective != DownlinkAudioMode::Mixed {
                    self.audio_mix_mode_switch_in_flight = true;
                }
            }
            DownlinkAudioMode::Direct => {
                self.audio_mix_mode_switch_in_flight = false;
                self.audio_mix_pending_splits.clear();
                self.audio_mix_failed_speakers.clear();
                self.audio_mix_next_ack_poll_ms = None;
            }
        }
        if self
            .voice
            .push_audio_mix_event_at(AudioMixEvent::SetMode { mode }, now_ms)
            .is_ok()
        {
            self.process_drained_audio_mix_actions(
                now_ms,
                true,
                BTreeSet::new(),
                mode == DownlinkAudioMode::Mixed,
            );
        }
    }

    pub fn user_audio_setting(&self, identity: &str) -> UserAudioSetting {
        self.user_audio_settings
            .get(identity)
            .copied()
            .unwrap_or_default()
    }

    fn sync_persisted_user_audio_for_active_server(&mut self) {
        let key = self.server_key();
        if !key.is_empty() {
            if self.user_audio_settings.is_empty() {
                self.persisted_user_audio_by_server.remove(&key);
            } else {
                self.persisted_user_audio_by_server
                    .insert(key, self.user_audio_settings.clone());
            }
        }
        self.persist_audio_preferences_if_configured();
    }

    fn is_remote_human_speaker(&self, identity: &str) -> bool {
        if validate_speaker_identity(identity).is_err() {
            return false;
        }
        if is_hidden_mixer_participant(identity, DEFAULT_MIXER_IDENTITY) {
            return false;
        }
        if self.effective_local_identity() == Some(identity)
            || self.active_join_token_identity.as_deref() == Some(identity)
        {
            return false;
        }
        true
    }

    fn audio_mix_now_ms(&self) -> u64 {
        self.audio_mix_origin.elapsed().as_millis() as u64
    }

    /// Updates a participant's volume (`0.0..=3.0`) with magnetic snapping around
    /// `100%`, persisted per `(server, remote_user)` and debounced (`~50 ms`) to
    /// the server when routed through `Server Mix`.
    pub fn set_user_volume(&mut self, identity: &str, raw_volume: f64) -> f64 {
        let now_ms = self.audio_mix_now_ms();
        self.set_user_volume_at(identity, raw_volume, now_ms)
    }

    /// Deterministic clock-injected variant of [`Self::set_user_volume`].
    pub fn set_user_volume_at(&mut self, identity: &str, raw_volume: f64, now_ms: u64) -> f64 {
        let snapped = snap_user_volume(raw_volume);
        let entry = self
            .user_audio_settings
            .entry(identity.to_string())
            .or_default();
        entry.volume = snapped;
        if entry.is_default() {
            self.user_audio_settings.remove(identity);
        }
        self.sync_persisted_user_audio_for_active_server();

        if self.is_voice_connected()
            && self.is_remote_human_speaker(identity)
            && self
                .voice
                .push_audio_mix_event_at(
                    AudioMixEvent::SetSpeakerVolume {
                        identity: identity.to_string(),
                        volume: snapped as f32,
                    },
                    now_ms,
                )
                .is_ok()
        {
            self.record_audio_mix_coordinator_speaker(identity);
            self.process_drained_audio_mix_actions(now_ms, false, BTreeSet::new(), false);
        }
        snapped
    }

    /// Updates a participant's mute override keyed by stable `identity`, persisted
    /// per `(server, remote_user)` and debounced (`~50 ms`) to the server when in
    /// `Server Mix`.
    pub fn set_user_muted(&mut self, identity: &str, muted: bool) {
        let now_ms = self.audio_mix_now_ms();
        self.set_user_muted_at(identity, muted, now_ms);
    }

    /// Deterministic clock-injected variant of [`Self::set_user_muted`].
    pub fn set_user_muted_at(&mut self, identity: &str, muted: bool, now_ms: u64) {
        let entry = self
            .user_audio_settings
            .entry(identity.to_string())
            .or_default();
        entry.muted = muted;
        if entry.is_default() {
            self.user_audio_settings.remove(identity);
        }
        self.sync_persisted_user_audio_for_active_server();

        if self.is_voice_connected()
            && self.is_remote_human_speaker(identity)
            && self
                .voice
                .push_audio_mix_event_at(
                    AudioMixEvent::SetSpeakerMuted {
                        identity: identity.to_string(),
                        muted,
                    },
                    now_ms,
                )
                .is_ok()
        {
            self.record_audio_mix_coordinator_speaker(identity);
            self.process_drained_audio_mix_actions(now_ms, false, BTreeSet::new(), false);
        }
    }

    /// Updates a remote participant's persisted manual split override
    /// (`Independent Track` vs `Server Mix`) for the active server and initiates
    /// an immediate anti-double-audio split-out or re-fold handshake when in voice.
    pub fn set_user_manual_split(&mut self, identity: &str, manual_split: bool) {
        let now_ms = self.audio_mix_now_ms();
        self.set_user_manual_split_at(identity, manual_split, now_ms);
    }

    /// Deterministic clock-injected variant of [`Self::set_user_manual_split`].
    pub fn set_user_manual_split_at(&mut self, identity: &str, manual_split: bool, now_ms: u64) {
        if !self.is_remote_human_speaker(identity) {
            return;
        }
        let had_failed = self.audio_mix_failed_speakers.remove(identity).is_some();
        let prev_manual = self.user_audio_setting(identity).manual_split;
        let has_fx = self.has_enabled_remote_user_effects(identity);
        let prev_desired = prev_manual || has_fx;
        let next_desired = manual_split || has_fx;

        let entry = self
            .user_audio_settings
            .entry(identity.to_string())
            .or_default();
        entry.manual_split = manual_split;
        if entry.is_default() {
            self.user_audio_settings.remove(identity);
        }
        self.sync_persisted_user_audio_for_active_server();

        self.reconcile_speaker_split_transition(
            identity,
            prev_desired,
            next_desired,
            had_failed,
            now_ms,
        );
    }

    /// Restores a participant's volume (`100%`), mute (`false`), and manual split
    /// (`false`) to defaults, re-folding when no enabled local effects remain.
    pub fn reset_user_audio_setting(&mut self, identity: &str) {
        let now_ms = self.audio_mix_now_ms();
        self.reset_user_audio_setting_at(identity, now_ms);
    }

    /// Deterministic clock-injected variant of [`Self::reset_user_audio_setting`].
    pub fn reset_user_audio_setting_at(&mut self, identity: &str, now_ms: u64) {
        let prev = self.user_audio_setting(identity);
        let has_fx = self.has_enabled_remote_user_effects(identity);
        let prev_desired = prev.manual_split || has_fx;
        self.user_audio_settings.remove(identity);
        self.audio_mix_failed_speakers.remove(identity);
        self.sync_persisted_user_audio_for_active_server();

        if self.is_voice_connected() && self.is_remote_human_speaker(identity) {
            if prev.muted {
                let _ = self.voice.push_audio_mix_event_at(
                    AudioMixEvent::SetSpeakerMuted {
                        identity: identity.to_string(),
                        muted: false,
                    },
                    now_ms,
                );
                self.process_drained_audio_mix_actions(now_ms, false, BTreeSet::new(), false);
            }
            if (prev.volume - 1.0).abs() > f64::EPSILON {
                let _ = self.voice.push_audio_mix_event_at(
                    AudioMixEvent::SetSpeakerVolume {
                        identity: identity.to_string(),
                        volume: 1.0,
                    },
                    now_ms,
                );
                self.process_drained_audio_mix_actions(now_ms, false, BTreeSet::new(), false);
            }
            self.reconcile_speaker_split_transition(identity, prev_desired, has_fx, false, now_ms);
        }
    }

    /// Resets all active-channel audio-mix preferences via
    /// `DELETE /api/v1/channels/{id}/audio-mix/preferences` (strictly unsubscribing
    /// split raw tracks before queuing the DELETE to prevent double audio).
    pub fn reset_channel_audio_mix_preferences(&mut self) {
        let now_ms = self.audio_mix_now_ms();
        self.reset_channel_audio_mix_preferences_at(now_ms);
    }

    /// Deterministic clock-injected variant of [`Self::reset_channel_audio_mix_preferences`].
    pub fn reset_channel_audio_mix_preferences_at(&mut self, now_ms: u64) {
        let mut fx_bypassed_ids: BTreeSet<String> = BTreeSet::new();
        for (track_key, effects) in &mut self.remote_user_effects {
            let had_enabled = effects.iter().any(|fx| fx.enabled);
            for fx in effects.iter_mut() {
                fx.enabled = false;
            }
            if had_enabled {
                if let Some(id) = parse_remote_user_track_key(track_key) {
                    fx_bypassed_ids.insert(id.to_string());
                }
            }
        }
        if self.is_voice_connected() {
            let mut split_ids: BTreeSet<String> = self
                .voice
                .audio_mix_status()
                .split_identities
                .into_iter()
                .chain(self.audio_mix_pending_splits.iter().cloned())
                .collect();
            for id in &fx_bypassed_ids {
                if self.audio_mix_coordinator_speakers.contains(id) {
                    split_ids.insert(id.clone());
                }
            }
            for id in &self.audio_mix_coordinator_speakers {
                if self
                    .user_audio_settings
                    .get(id)
                    .is_some_and(|s| s.manual_split)
                {
                    split_ids.insert(id.clone());
                }
            }
            // Only reset speakers actually tracked in the active room's coordinator
            // (never off-room cross-channel entries from `user_audio_settings`) so
            // `AudioMixCoordinator::sanitize_and_merge_speakers` never fills its
            // 128-speaker cap with off-room defaults or truncates in-room speakers.
            let mut reset_speakers: BTreeMap<String, SpeakerMixPreference> = BTreeMap::new();
            for id in self
                .audio_mix_coordinator_speakers
                .iter()
                .chain(split_ids.iter())
            {
                reset_speakers.insert(id.clone(), SpeakerMixPreference::default());
            }
            // Anti-double-audio: unconditionally refold (drop raw direct track
            // subscriptions for) EVERY split speaker before queuing `DELETE`, so the
            // server re-adding them to `mumbo-mix:<self>` can never produce double audio.
            for id in split_ids {
                let _ = self
                    .voice
                    .push_audio_mix_event_at(AudioMixEvent::RequestRefold { identity: id }, now_ms);
            }
            if !reset_speakers.is_empty() {
                let _ = self.voice.push_audio_mix_event_at(
                    AudioMixEvent::HydrateSpeakerPreferences {
                        speakers: reset_speakers,
                    },
                    now_ms,
                );
            }
            for action in self.voice.drain_audio_mix_actions() {
                if let AudioMixAction::ApplyLocalGain { identity, gain } = action {
                    let _ = self.voice.set_remote_speaker_local_gain(&identity, gain);
                }
            }
        }
        self.user_audio_settings.clear();
        self.sync_persisted_user_audio_for_active_server();
        self.audio_mix_pending_splits.clear();
        self.audio_mix_failed_speakers.clear();
        self.audio_mix_pending_push = None;
        if self.is_voice_connected() && self.audio_mix_server_supported_for_room {
            self.audio_mix_pending_delete = true;
        }
    }

    fn record_audio_mix_coordinator_speaker(&mut self, identity: &str) {
        if self.audio_mix_coordinator_speakers.contains(identity)
            || self.audio_mix_coordinator_speakers.len() < MAX_SPEAKER_PREFERENCES
        {
            self.audio_mix_coordinator_speakers
                .insert(identity.to_string());
        }
    }

    /// Returns local audio effects configured on `remoteUser:<identity>`.
    pub fn remote_user_effects(&self, identity: &str) -> &[RemoteUserEffect] {
        let key = remote_user_track_key(identity);
        self.remote_user_effects
            .get(&key)
            .map(Vec::as_slice)
            .unwrap_or(&[])
    }

    /// Returns `true` when at least one enabled local effect exists on `remoteUser:<identity>`.
    pub fn has_enabled_remote_user_effects(&self, identity: &str) -> bool {
        self.remote_user_effects(identity)
            .iter()
            .any(|fx| fx.enabled)
    }

    /// Adds a local effect to `remoteUser:<identity>`. Adding an enabled effect
    /// automatically splits that speaker out from `Server Mix`.
    pub fn add_remote_user_effect(
        &mut self,
        identity: &str,
        name: impl Into<String>,
        enabled: bool,
    ) -> String {
        let now_ms = self.audio_mix_now_ms();
        self.add_remote_user_effect_at(identity, name, enabled, now_ms)
    }

    /// Deterministic clock-injected variant of [`Self::add_remote_user_effect`].
    pub fn add_remote_user_effect_at(
        &mut self,
        identity: &str,
        name: impl Into<String>,
        enabled: bool,
        now_ms: u64,
    ) -> String {
        let clean_id = parse_remote_user_track_key(identity).unwrap_or(identity.trim());
        let key = remote_user_track_key(clean_id);
        let prev_desired = self.user_audio_setting(clean_id).manual_split
            || self.has_enabled_remote_user_effects(clean_id);
        let fx_id = format!("fx-{}", self.next_remote_effect_id);
        self.next_remote_effect_id = self.next_remote_effect_id.wrapping_add(1);
        let label = name.into();
        let effect_name = if label.trim().is_empty() {
            "Vocal EQ".to_string()
        } else {
            label.trim().to_string()
        };
        self.remote_user_effects
            .entry(key)
            .or_default()
            .push(RemoteUserEffect {
                id: fx_id.clone(),
                name: effect_name,
                enabled,
            });
        let next_desired = self.user_audio_setting(clean_id).manual_split
            || self.has_enabled_remote_user_effects(clean_id);
        self.reconcile_speaker_split_transition(
            clean_id,
            prev_desired,
            next_desired,
            false,
            now_ms,
        );
        fx_id
    }

    /// Enables or bypasses an existing local effect on `remoteUser:<identity>`.
    /// Automatically splits on first enabled effect and auto re-folds when the
    /// last enabled effect is bypassed while manual split is off.
    pub fn set_remote_user_effect_enabled(
        &mut self,
        identity: &str,
        effect_id: &str,
        enabled: bool,
    ) -> bool {
        let now_ms = self.audio_mix_now_ms();
        self.set_remote_user_effect_enabled_at(identity, effect_id, enabled, now_ms)
    }

    /// Deterministic clock-injected variant of [`Self::set_remote_user_effect_enabled`].
    pub fn set_remote_user_effect_enabled_at(
        &mut self,
        identity: &str,
        effect_id: &str,
        enabled: bool,
        now_ms: u64,
    ) -> bool {
        let clean_id = parse_remote_user_track_key(identity).unwrap_or(identity.trim());
        let key = remote_user_track_key(clean_id);
        let prev_desired = self.user_audio_setting(clean_id).manual_split
            || self.has_enabled_remote_user_effects(clean_id);
        let mut found = false;
        if let Some(list) = self.remote_user_effects.get_mut(&key) {
            if let Some(fx) = list.iter_mut().find(|fx| fx.id == effect_id) {
                fx.enabled = enabled;
                found = true;
            }
        }
        if !found {
            return false;
        }
        let next_desired = self.user_audio_setting(clean_id).manual_split
            || self.has_enabled_remote_user_effects(clean_id);
        self.reconcile_speaker_split_transition(
            clean_id,
            prev_desired,
            next_desired,
            false,
            now_ms,
        );
        true
    }

    /// Removes a local effect from `remoteUser:<identity>`, auto re-folding into
    /// `Server Mix` when no enabled effects remain and manual split is off.
    pub fn remove_remote_user_effect(&mut self, identity: &str, effect_id: &str) -> bool {
        let now_ms = self.audio_mix_now_ms();
        self.remove_remote_user_effect_at(identity, effect_id, now_ms)
    }

    /// Deterministic clock-injected variant of [`Self::remove_remote_user_effect`].
    pub fn remove_remote_user_effect_at(
        &mut self,
        identity: &str,
        effect_id: &str,
        now_ms: u64,
    ) -> bool {
        let clean_id = parse_remote_user_track_key(identity).unwrap_or(identity.trim());
        let key = remote_user_track_key(clean_id);
        let prev_desired = self.user_audio_setting(clean_id).manual_split
            || self.has_enabled_remote_user_effects(clean_id);
        let removed = if let Some(list) = self.remote_user_effects.get_mut(&key) {
            let before = list.len();
            list.retain(|fx| fx.id != effect_id);
            let changed = list.len() != before;
            if list.is_empty() {
                self.remote_user_effects.remove(&key);
            }
            changed
        } else {
            false
        };
        if !removed {
            return false;
        }
        let next_desired = self.user_audio_setting(clean_id).manual_split
            || self.has_enabled_remote_user_effects(clean_id);
        self.reconcile_speaker_split_transition(
            clean_id,
            prev_desired,
            next_desired,
            false,
            now_ms,
        );
        true
    }

    /// Clears all local effects on `remoteUser:<identity>`, auto re-folding when
    /// manual split is off.
    pub fn clear_remote_user_effects(&mut self, identity: &str) {
        let now_ms = self.audio_mix_now_ms();
        self.clear_remote_user_effects_at(identity, now_ms);
    }

    /// Deterministic clock-injected variant of [`Self::clear_remote_user_effects`].
    pub fn clear_remote_user_effects_at(&mut self, identity: &str, now_ms: u64) {
        let clean_id = parse_remote_user_track_key(identity).unwrap_or(identity.trim());
        let key = remote_user_track_key(clean_id);
        let prev_desired = self.user_audio_setting(clean_id).manual_split
            || self.has_enabled_remote_user_effects(clean_id);
        self.remote_user_effects.remove(&key);
        let next_desired = self.user_audio_setting(clean_id).manual_split;
        self.reconcile_speaker_split_transition(
            clean_id,
            prev_desired,
            next_desired,
            false,
            now_ms,
        );
    }

    fn reconcile_speaker_split_transition(
        &mut self,
        identity: &str,
        prev_desired: bool,
        next_desired: bool,
        force_retry: bool,
        now_ms: u64,
    ) {
        if !self.is_voice_connected() || !self.is_remote_human_speaker(identity) {
            return;
        }
        let status = self.voice.audio_mix_status();
        let already_split = status.split_identities.iter().any(|s| s == identity);
        if next_desired && (!prev_desired || force_retry || !already_split) {
            if self
                .voice
                .push_audio_mix_event_at(
                    AudioMixEvent::RequestSplit {
                        identity: identity.to_string(),
                    },
                    now_ms,
                )
                .is_ok()
            {
                let mut targets = BTreeSet::new();
                targets.insert(identity.to_string());
                let accepted = self.process_drained_audio_mix_actions(now_ms, true, targets, false);
                if status.effective_mode == DownlinkAudioMode::Direct {
                    self.record_audio_mix_coordinator_speaker(identity);
                } else if status.effective_mode == DownlinkAudioMode::Mixed {
                    if accepted.contains(identity) {
                        self.record_audio_mix_coordinator_speaker(identity);
                        self.audio_mix_failed_speakers.remove(identity);
                        self.audio_mix_pending_splits.insert(identity.to_string());
                    } else if !already_split && !self.audio_mix_pending_splits.contains(identity) {
                        self.audio_mix_failed_speakers.insert(
                            identity.to_string(),
                            format!(
                                "Cannot split speaker: limit of {MAX_SPEAKER_PREFERENCES} per-speaker preferences reached."
                            ),
                        );
                    }
                }
            }
        } else if !next_desired && (prev_desired || already_split) {
            self.audio_mix_pending_splits.remove(identity);
            self.audio_mix_failed_speakers.remove(identity);
            if self
                .voice
                .push_audio_mix_event_at(
                    AudioMixEvent::RequestRefold {
                        identity: identity.to_string(),
                    },
                    now_ms,
                )
                .is_ok()
            {
                let _ =
                    self.process_drained_audio_mix_actions(now_ms, true, BTreeSet::new(), false);
            }
        }
    }

    fn reset_audio_mix_room_state(&mut self) {
        self.audio_mix_session_gen = self.audio_mix_session_gen.wrapping_add(1);
        self.audio_mix_room_active = false;
        self.audio_mix_is_e2ee_channel = false;
        self.audio_mix_server_supported_for_room = false;
        self.audio_mix_mixer_healthy = true;
        self.audio_mix_mode_switch_in_flight = false;
        self.audio_mix_sample_rate_hz = DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ;
        self.audio_mix_channels = DEFAULT_AUDIO_MIX_CHANNELS;
        self.audio_mix_pending_splits.clear();
        self.audio_mix_failed_speakers.clear();
        self.audio_mix_pending_push = None;
        self.audio_mix_pending_delete = false;
        self.audio_mix_network_in_flight = false;
        self.audio_mix_pending_server_revisions.clear();
        self.audio_mix_next_ack_poll_ms = None;
        self.audio_mix_known_remote_participants.clear();
        self.audio_mix_coordinator_speakers.clear();
        self.audio_mix_last_ack_timeout_count = 0;
    }

    fn build_hydrated_speaker_preferences(
        &self,
        channel_id: &str,
        own_identity: &str,
    ) -> BTreeMap<String, SpeakerMixPreference> {
        let mut out = BTreeMap::new();
        let mut active_room_ids: BTreeSet<String> = self
            .voice
            .participants()
            .iter()
            .filter(|p| !p.is_local)
            .map(|p| p.identity.clone())
            .collect();
        for p in &self.presence {
            if p.channel_id == channel_id && p.identity != own_identity {
                active_room_ids.insert(p.identity.clone());
            }
        }

        let mut candidate_ids = BTreeSet::new();
        for id in self.user_audio_settings.keys() {
            candidate_ids.insert(id.clone());
        }
        for (track_key, effects) in &self.remote_user_effects {
            if effects.iter().any(|fx| fx.enabled) {
                if let Some(id) = parse_remote_user_track_key(track_key) {
                    candidate_ids.insert(id.to_string());
                }
            }
        }

        // Prioritize active-room participants (from voice + channel presence) and
        // explicit split speakers so off-room pure-volume entries from other
        // channels never exhaust the 128-speaker coordinator cap on join.
        // Late-joining speakers with persisted volume/mute hydrate in `tick_audio_mix_at`.
        let mut prioritized: Vec<(u8, String, SpeakerMixPreference)> = Vec::new();
        for id in candidate_ids {
            if id == own_identity
                || validate_speaker_identity(&id).is_err()
                || is_hidden_mixer_participant(&id, DEFAULT_MIXER_IDENTITY)
            {
                continue;
            }
            let setting = self.user_audio_setting(&id);
            let split = setting.manual_split || self.has_enabled_remote_user_effects(&id);
            if setting.is_default() && !split {
                continue;
            }
            let in_room = active_room_ids.contains(&id);
            if !in_room && !split {
                continue;
            }
            let pref = SpeakerMixPreference {
                volume: clamp_speaker_volume(setting.volume as f32),
                muted: setting.muted,
                split,
            };
            let tier = match (in_room, split) {
                (true, true) => 0,
                (true, false) => 1,
                (false, true) => 2,
                (false, false) => 3,
            };
            prioritized.push((tier, id, pref));
        }
        prioritized.sort_by(|a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
        for (_, id, pref) in prioritized.into_iter().take(MAX_SPEAKER_PREFERENCES) {
            out.insert(id, pref);
        }
        out
    }

    fn configure_audio_mix_for_active_room(&mut self, channel_id: &str, token: &JoinTokenResponse) {
        self.reset_audio_mix_room_state();
        let now_ms = self.audio_mix_now_ms();
        let channel_e2ee = token.e2ee_enabled
            || (!token.e2ee_mode.trim().is_empty() && token.e2ee_mode.trim() != "none")
            || self
                .channel_capabilities
                .get(channel_id)
                .is_some_and(|c| c.e2ee_enabled)
            || token
                .audio_mix
                .as_ref()
                .is_some_and(|m| m.reason == AudioMixReason::E2ee);
        let server_supports = self.server_capabilities.supports_server_audio_mix()
            || self
                .server_info
                .as_ref()
                .and_then(|i| i.capabilities.as_ref())
                .is_some_and(|c| c.server_audio_mix)
            || token.audio_mix.is_some();

        let token_config = match token.audio_mix.clone() {
            Some(mut cfg) => {
                if cfg.mixer_identity.trim().is_empty() {
                    cfg.mixer_identity = DEFAULT_MIXER_IDENTITY.to_string();
                }
                if cfg.mix_track_name.is_empty() && !token.identity.trim().is_empty() {
                    cfg.mix_track_name = mix_track_name_for(token.identity.trim());
                }
                if cfg.sample_rate_hz == 0 {
                    cfg.sample_rate_hz = DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ;
                }
                if cfg.channels == 0 {
                    cfg.channels = DEFAULT_AUDIO_MIX_CHANNELS;
                }
                cfg
            }
            None => TokenAudioMixConfig {
                mode: DownlinkAudioMode::Direct,
                reason: if channel_e2ee {
                    AudioMixReason::E2ee
                } else {
                    AudioMixReason::Default
                },
                mixer_identity: DEFAULT_MIXER_IDENTITY.to_string(),
                mix_track_name: String::new(),
                sample_rate_hz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
                channels: DEFAULT_AUDIO_MIX_CHANNELS,
            },
        };

        self.audio_mix_room_active = true;
        self.audio_mix_is_e2ee_channel = channel_e2ee;
        self.audio_mix_server_supported_for_room = server_supports && !channel_e2ee;
        self.audio_mix_mixer_healthy = token_config.reason != AudioMixReason::MixerUnavailable;
        self.audio_mix_sample_rate_hz = token_config.sample_rate_hz;
        self.audio_mix_channels = token_config.channels;

        let speakers = self.build_hydrated_speaker_preferences(channel_id, &token.identity);
        let hydrated_keys: Vec<String> = speakers.keys().cloned().collect();
        let split_targets: BTreeSet<String> = speakers
            .iter()
            .filter(|&(_, p)| p.split)
            .map(|(id, _)| id.clone())
            .collect();

        let config = AudioMixSessionConfig {
            token_config,
            e2ee_active: channel_e2ee,
            has_e2ee_key: channel_e2ee,
            own_identity: Some(token.identity.clone()),
            server_audio_mix_supported: Some(server_supports && !channel_e2ee),
            speakers,
        };
        if self.voice.configure_audio_mix(config).is_ok() {
            for key in hydrated_keys {
                self.record_audio_mix_coordinator_speaker(&key);
            }
            let effective_mixed =
                self.voice.audio_mix_status().effective_mode == DownlinkAudioMode::Mixed;
            let accepted =
                self.process_drained_audio_mix_actions(now_ms, true, split_targets, false);
            if effective_mixed {
                for id in accepted {
                    if self.voice.participants().iter().any(|p| p.identity == id) {
                        self.audio_mix_pending_splits.insert(id);
                    }
                }
            }
        }
        self.audio_mix_last_ack_timeout_count = self.voice.audio_mix_ack_timeout_count();
    }

    fn process_drained_audio_mix_actions(
        &mut self,
        now_ms: u64,
        immediate_push: bool,
        split_targets: BTreeSet<String>,
        is_mode_switch: bool,
    ) -> BTreeSet<String> {
        let mut accepted_splits = BTreeSet::new();
        let actions = self.voice.drain_audio_mix_actions();
        for action in actions {
            match action {
                AudioMixAction::PushPreferences {
                    revision,
                    mode,
                    speakers,
                } => {
                    self.audio_mix_coordinator_speakers = speakers.keys().cloned().collect();
                    let due_at_ms = if immediate_push {
                        0
                    } else {
                        now_ms.saturating_add(AUDIO_MIX_PREF_DEBOUNCE_MS)
                    };
                    let mut merged_targets: BTreeSet<String> = split_targets
                        .iter()
                        .filter(|id| speakers.get(id.as_str()).is_some_and(|pref| pref.split))
                        .cloned()
                        .collect();
                    accepted_splits.extend(merged_targets.iter().cloned());
                    let mut merged_mode_switch = is_mode_switch;
                    let mut effective_due = due_at_ms;
                    if let Some(prev) = self.audio_mix_pending_push.take() {
                        merged_targets.extend(prev.split_targets);
                        if mode == DownlinkAudioMode::Mixed {
                            merged_mode_switch |= prev.is_mode_switch;
                        }
                        if !immediate_push && prev.due_at_ms <= now_ms {
                            effective_due = prev.due_at_ms;
                        }
                    }
                    self.audio_mix_pending_delete = false;
                    self.audio_mix_pending_push = Some(PendingAudioMixPush {
                        local_revision: revision,
                        mode,
                        speakers,
                        split_targets: merged_targets,
                        is_mode_switch: merged_mode_switch,
                        due_at_ms: effective_due,
                    });
                }
                AudioMixAction::ApplyLocalGain { identity, gain } => {
                    let _ = self.voice.set_remote_speaker_local_gain(&identity, gain);
                }
                AudioMixAction::SubscribeDirect { identity } => {
                    self.audio_mix_pending_splits.remove(&identity);
                }
                AudioMixAction::UnsubscribeDirect { identity } => {
                    self.audio_mix_pending_splits.remove(&identity);
                }
                AudioMixAction::FallbackToDirect { reason } => {
                    self.audio_mix_mode_switch_in_flight = false;
                    self.audio_mix_pending_splits.clear();
                    self.audio_mix_next_ack_poll_ms = None;
                    if reason == AudioMixReason::E2ee {
                        self.audio_mix_is_e2ee_channel = true;
                    } else if reason == AudioMixReason::MixerUnavailable {
                        self.audio_mix_mixer_healthy = false;
                    }
                }
                AudioMixAction::ReturnToMixed => {
                    self.audio_mix_mode_switch_in_flight = false;
                    self.audio_mix_mixer_healthy = true;
                }
                AudioMixAction::SubscribeMix | AudioMixAction::UnsubscribeMix => {}
            }
        }
        // Check if coordinator exited pending mode switch cleanly (e.g. grace timeout).
        let status = self.voice.audio_mix_status();
        if status.effective_mode == DownlinkAudioMode::Mixed {
            self.audio_mix_mode_switch_in_flight = false;
            self.audio_mix_mixer_healthy = true;
            for split_id in &status.split_identities {
                self.audio_mix_pending_splits.remove(split_id);
            }
        } else if self.audio_mix_mode_switch_in_flight
            && status.reason == AudioMixReason::MixerUnavailable
        {
            self.audio_mix_mode_switch_in_flight = false;
            self.audio_mix_mixer_healthy = false;
        }
        accepted_splits
    }

    /// Advances the audio-mix coordinator timer (`Tick`), reconciles late-joining
    /// persisted-split participants, and drains any transport-emitted actions.
    pub fn tick_audio_mix(&mut self) {
        let now_ms = self.audio_mix_now_ms();
        self.tick_audio_mix_at(now_ms);
    }

    /// Deterministic clock-injected variant of [`Self::tick_audio_mix`].
    pub fn tick_audio_mix_at(&mut self, now_ms: u64) {
        if !self.is_voice_connected() {
            return;
        }

        // First drain any actions already emitted by async transport events
        // (e.g., RemoteParticipantJoined, MixerPresence, MixTrackSubscribed).
        self.process_drained_audio_mix_actions(now_ms, true, BTreeSet::new(), false);

        // Hydrate any newly arrived remote participants whose persisted per-server
        // split preference or enabled local effects require split-out.
        let current_remotes: BTreeSet<String> = self
            .voice
            .participants()
            .iter()
            .filter(|p| !p.is_local && self.is_remote_human_speaker(&p.identity))
            .map(|p| p.identity.clone())
            .collect();
        let newly_joined: Vec<String> = current_remotes
            .difference(&self.audio_mix_known_remote_participants)
            .cloned()
            .collect();
        let departed: Vec<String> = self
            .audio_mix_known_remote_participants
            .difference(&current_remotes)
            .cloned()
            .collect();
        for id in departed {
            self.audio_mix_pending_splits.remove(&id);
            self.audio_mix_failed_speakers.remove(&id);
        }
        self.audio_mix_known_remote_participants = current_remotes;

        if !newly_joined.is_empty() {
            let status = self.voice.audio_mix_status();
            let mut late_hydrate = BTreeMap::new();
            let mut late_split_targets = BTreeSet::new();
            for id in newly_joined {
                let setting = self.user_audio_setting(&id);
                let wants_split = setting.manual_split || self.has_enabled_remote_user_effects(&id);
                if status.effective_mode == DownlinkAudioMode::Mixed {
                    let needs_split = wants_split
                        && !status.split_identities.iter().any(|s| s == &id)
                        && !self.audio_mix_pending_splits.contains(&id);
                    if needs_split {
                        late_split_targets.insert(id.clone());
                    }
                    if needs_split || !setting.is_default() {
                        late_hydrate.insert(
                            id,
                            SpeakerMixPreference {
                                volume: clamp_speaker_volume(setting.volume as f32),
                                muted: setting.muted,
                                split: wants_split,
                            },
                        );
                    }
                } else if !setting.is_default() || wants_split {
                    let gain = if setting.muted {
                        0.0
                    } else {
                        clamp_speaker_volume(setting.volume as f32)
                    };
                    let _ = self.voice.set_remote_speaker_local_gain(&id, gain);
                    // Also hydrate coordinator `speaker_prefs` in Direct mode (emits no PUT)
                    // so a subsequent live `Direct -> Mixed` hot-switch preserves this
                    // late-joined speaker's persisted mute/volume/split preferences.
                    late_hydrate.insert(
                        id,
                        SpeakerMixPreference {
                            volume: clamp_speaker_volume(setting.volume as f32),
                            muted: setting.muted,
                            split: wants_split,
                        },
                    );
                }
            }
            if !late_hydrate.is_empty() {
                let late_keys: Vec<String> = late_hydrate.keys().cloned().collect();
                if self
                    .voice
                    .push_audio_mix_event_at(
                        AudioMixEvent::HydrateSpeakerPreferences {
                            speakers: late_hydrate,
                        },
                        now_ms,
                    )
                    .is_ok()
                {
                    for key in late_keys {
                        self.record_audio_mix_coordinator_speaker(&key);
                    }
                    let accepted = self.process_drained_audio_mix_actions(
                        now_ms,
                        true,
                        late_split_targets.clone(),
                        false,
                    );
                    for id in late_split_targets {
                        if accepted.contains(&id) {
                            self.audio_mix_failed_speakers.remove(&id);
                            self.audio_mix_pending_splits.insert(id);
                        } else {
                            self.audio_mix_failed_speakers.insert(
                                id,
                                format!(
                                    "Cannot split speaker: limit of {MAX_SPEAKER_PREFERENCES} per-speaker preferences reached."
                                ),
                            );
                        }
                    }
                }
            }
        }

        // Advance coordinator monotonic timers (per-speaker split ACK timeout,
        // 3s startup/mode-switch grace, 10s return-to-mixed stability).
        let _ = self
            .voice
            .push_audio_mix_event_at(AudioMixEvent::Tick, now_ms);
        self.process_drained_audio_mix_actions(now_ms, true, BTreeSet::new(), false);

        let timeout_count = self.voice.audio_mix_ack_timeout_count();
        if timeout_count > self.audio_mix_last_ack_timeout_count {
            self.audio_mix_last_ack_timeout_count = timeout_count;
            let status = self.voice.audio_mix_status();
            for id in &status.split_identities {
                self.audio_mix_pending_splits.remove(id);
            }
        }
    }

    /// Returns at most one due off-lock HTTP operation (`PUT`, `GET`, or `DELETE`
    /// `/api/v1/channels/{id}/audio-mix/preferences`) when ready.
    pub fn take_due_audio_mix_network_work(&mut self) -> Option<AudioMixNetworkWork> {
        let now_ms = self.audio_mix_now_ms();
        self.take_due_audio_mix_network_work_at(now_ms)
    }

    /// Deterministic clock-injected variant of [`Self::take_due_audio_mix_network_work`].
    pub fn take_due_audio_mix_network_work_at(
        &mut self,
        now_ms: u64,
    ) -> Option<AudioMixNetworkWork> {
        if self.audio_mix_network_in_flight
            || !self.is_voice_connected()
            || !self.audio_mix_server_supported_for_room
        {
            return None;
        }
        let client = self.api_client.clone()?;
        let channel_id = self.voice.active_channel_id()?.to_string();
        let join_token = self.active_join_token.clone()?;
        let session_gen = self.audio_mix_session_gen;
        let epoch = self.connection_epoch;

        if self.audio_mix_pending_delete {
            self.audio_mix_pending_delete = false;
            self.audio_mix_network_in_flight = true;
            return Some(AudioMixNetworkWork::Delete {
                session_gen,
                epoch,
                channel_id,
                client,
                join_token,
            });
        }

        if let Some(pending) = self.audio_mix_pending_push.as_ref() {
            if now_ms >= pending.due_at_ms {
                let push = self.audio_mix_pending_push.take()?;
                self.audio_mix_network_in_flight = true;
                return Some(AudioMixNetworkWork::Put {
                    session_gen,
                    epoch,
                    channel_id,
                    local_revision: push.local_revision,
                    mode: push.mode,
                    speakers: push.speakers,
                    split_targets: push.split_targets,
                    is_mode_switch: push.is_mode_switch,
                    client,
                    join_token,
                });
            }
            return None;
        }

        let awaiting_ack = !self.audio_mix_pending_server_revisions.is_empty()
            && (!self.audio_mix_pending_splits.is_empty()
                || self.audio_mix_mode_switch_in_flight
                || self.voice.audio_mix_status().pending_revision.is_some());
        if awaiting_ack {
            if let Some(poll_due) = self.audio_mix_next_ack_poll_ms {
                if now_ms >= poll_due {
                    self.audio_mix_next_ack_poll_ms = None;
                    self.audio_mix_network_in_flight = true;
                    return Some(AudioMixNetworkWork::GetAck {
                        session_gen,
                        epoch,
                        channel_id,
                        client,
                        join_token,
                    });
                }
            }
        }
        None
    }

    /// Commits a completed off-lock audio-mix HTTP outcome only if the session
    /// generation and connection epoch still match the active room.
    pub fn apply_audio_mix_network_outcome(&mut self, outcome: AudioMixNetworkOutcome) -> bool {
        let now_ms = self.audio_mix_now_ms();
        self.apply_audio_mix_network_outcome_at(outcome, now_ms)
    }

    /// Deterministic clock-injected variant of [`Self::apply_audio_mix_network_outcome`].
    pub fn apply_audio_mix_network_outcome_at(
        &mut self,
        outcome: AudioMixNetworkOutcome,
        now_ms: u64,
    ) -> bool {
        let (session_gen, epoch) = match &outcome {
            AudioMixNetworkOutcome::Put {
                session_gen, epoch, ..
            }
            | AudioMixNetworkOutcome::GetAck {
                session_gen, epoch, ..
            }
            | AudioMixNetworkOutcome::Delete {
                session_gen, epoch, ..
            } => (*session_gen, *epoch),
        };
        if session_gen != self.audio_mix_session_gen || epoch != self.connection_epoch {
            return false;
        }
        self.audio_mix_network_in_flight = false;

        match outcome {
            AudioMixNetworkOutcome::Put {
                local_revision,
                split_targets,
                is_mode_switch,
                result,
                http_status,
                error_code,
                ..
            } => match result {
                Ok(prefs) => {
                    for id in &split_targets {
                        self.audio_mix_failed_speakers.remove(id);
                    }
                    let server_rev = if prefs.revision > 0 {
                        prefs.revision
                    } else {
                        local_revision
                    };
                    self.audio_mix_pending_server_revisions
                        .push((local_revision, server_rev));
                    self.reconcile_server_audio_mix_preferences(&prefs, now_ms);
                }
                Err(err_msg) => {
                    if http_status == Some(409)
                        && error_code.as_deref() == Some("e2ee_mix_forbidden")
                    {
                        self.audio_mix_is_e2ee_channel = true;
                        self.audio_mix_server_supported_for_room = false;
                        self.audio_mix_mode_switch_in_flight = false;
                        self.audio_mix_pending_splits.clear();
                        let _ = self.voice.push_audio_mix_event_at(
                            AudioMixEvent::SetMode {
                                mode: DownlinkAudioMode::Direct,
                            },
                            now_ms,
                        );
                        let _ = self.voice.drain_audio_mix_actions();
                        return true;
                    }
                    if matches!(http_status, Some(404 | 501))
                        && error_code.as_deref() != Some("channel_not_found")
                    {
                        // Legacy server lacking audio-mix endpoint: degrade quietly.
                        self.audio_mix_server_supported_for_room = false;
                        self.audio_mix_mode_switch_in_flight = false;
                        self.audio_mix_pending_splits.clear();
                        return true;
                    }
                    if is_mode_switch {
                        // Direct -> Mixed hot-switch transient PUT failure: roll back
                        // coordinator & preferred mode to Direct (ClientOverride) so
                        // the 3s grace timer does not mis-trigger `MixerUnavailable`
                        // and the user can retry `Switch to Server Mixed` immediately.
                        self.audio_mix_mode_switch_in_flight = false;
                        self.audio_mix_next_ack_poll_ms = None;
                        self.audio_settings.preferred_downlink_audio_mode =
                            DownlinkAudioMode::Direct;
                        self.persist_audio_preferences_if_configured();
                        if self
                            .voice
                            .push_audio_mix_event_at(
                                AudioMixEvent::SetMode {
                                    mode: DownlinkAudioMode::Direct,
                                },
                                now_ms,
                            )
                            .is_ok()
                        {
                            for action in self.voice.drain_audio_mix_actions() {
                                if let AudioMixAction::ApplyLocalGain { identity, gain } = action {
                                    let _ =
                                        self.voice.set_remote_speaker_local_gain(&identity, gain);
                                }
                            }
                        }
                        if !self.audio_mix_is_e2ee_channel
                            && self.voice.audio_mix_status().reason
                                == AudioMixReason::ClientOverride
                        {
                            self.audio_mix_mixer_healthy = true;
                        }
                        if let Some(pending) = self.audio_mix_pending_push.as_mut() {
                            if pending.mode == DownlinkAudioMode::Mixed {
                                pending.mode = DownlinkAudioMode::Direct;
                                pending.is_mode_switch = false;
                            }
                        }
                        return true;
                    }
                    if !split_targets.is_empty() {
                        // Scoped single-speaker failure isolation: NEVER drop the room
                        // to Direct and NEVER subscribe raw tracks prematurely!
                        let confirmed_splits = self.voice.audio_mix_status().split_identities;
                        for speaker_id in split_targets {
                            self.audio_mix_pending_splits.remove(&speaker_id);
                            self.audio_mix_failed_speakers
                                .insert(speaker_id.clone(), err_msg.clone());
                            if !confirmed_splits.iter().any(|s| s == &speaker_id) {
                                let _ = self.voice.push_audio_mix_event_at(
                                    AudioMixEvent::RequestRefold {
                                        identity: speaker_id,
                                    },
                                    now_ms,
                                );
                                let _ = self.voice.drain_audio_mix_actions();
                            }
                        }
                    }
                }
            },
            AudioMixNetworkOutcome::GetAck {
                result,
                http_status,
                ..
            } => match result {
                Ok(prefs) => {
                    self.reconcile_server_audio_mix_preferences(&prefs, now_ms);
                }
                Err(_) => {
                    if matches!(http_status, Some(404 | 501)) {
                        self.audio_mix_server_supported_for_room = false;
                        self.audio_mix_next_ack_poll_ms = None;
                        self.audio_mix_mode_switch_in_flight = false;
                    } else if !self.audio_mix_pending_server_revisions.is_empty() {
                        self.audio_mix_next_ack_poll_ms =
                            Some(now_ms.saturating_add(AUDIO_MIX_ACK_POLL_INTERVAL_MS));
                    }
                }
            },
            AudioMixNetworkOutcome::Delete { result, .. } => {
                if let Ok(prefs) = result {
                    self.reconcile_server_audio_mix_preferences(&prefs, now_ms);
                }
            }
        }
        true
    }

    fn reconcile_server_audio_mix_preferences(&mut self, prefs: &AudioMixPreferences, now_ms: u64) {
        if prefs.reason == AudioMixReason::E2ee {
            self.audio_mix_is_e2ee_channel = true;
            self.audio_mix_mode_switch_in_flight = false;
            self.audio_mix_pending_splits.clear();
            self.audio_mix_next_ack_poll_ms = None;
            return;
        }
        if prefs.reason == AudioMixReason::MixerUnavailable
            && prefs.sync_state == AudioMixSyncState::Unavailable
        {
            self.audio_mix_mixer_healthy = false;
        } else if prefs.sync_state == AudioMixSyncState::Applied {
            self.audio_mix_mixer_healthy = true;
        }

        // Map server `applied_revision` back to local coordinator revisions so a
        // high pre-existing server revision on reconnect NEVER prematurely ACKs a
        // newly queued local revision.
        let mut highest_acked_local: Option<u64> = None;
        self.audio_mix_pending_server_revisions
            .retain(|&(local_rev, server_rev)| {
                if prefs.applied_revision >= server_rev
                    || (prefs.sync_state == AudioMixSyncState::Applied
                        && prefs.revision >= server_rev
                        && prefs.applied_revision >= prefs.revision)
                {
                    highest_acked_local =
                        Some(highest_acked_local.map_or(local_rev, |prev| prev.max(local_rev)));
                    false
                } else {
                    true
                }
            });

        if let Some(acked_local) = highest_acked_local {
            let _ = self.voice.push_audio_mix_event_at(
                AudioMixEvent::PreferencesAcked {
                    applied_revision: acked_local,
                },
                now_ms,
            );
            self.process_drained_audio_mix_actions(now_ms, true, BTreeSet::new(), false);
        }

        let still_waiting = !self.audio_mix_pending_server_revisions.is_empty()
            && (!self.audio_mix_pending_splits.is_empty()
                || self.audio_mix_mode_switch_in_flight
                || self.voice.audio_mix_status().pending_revision.is_some());
        if still_waiting {
            self.audio_mix_next_ack_poll_ms =
                Some(now_ms.saturating_add(AUDIO_MIX_ACK_POLL_INTERVAL_MS));
        } else {
            self.audio_mix_next_ack_poll_ms = None;
        }
    }

    /// Synchronously executes one due audio-mix HTTP operation at `now_ms`
    /// (deterministic helper for offline integration tests).
    pub fn flush_due_audio_mix_network_work_at(&mut self, now_ms: u64) -> bool {
        let Some(work) = self.take_due_audio_mix_network_work_at(now_ms) else {
            return false;
        };
        let outcome = work.execute();
        self.apply_audio_mix_network_outcome_at(outcome, now_ms)
    }

    /// Returns `true` when the active voice join token is approaching expiry
    /// and should be refreshed with the user's latest `preferred_audio_mix_mode`.
    pub fn should_refresh_join_token(&self) -> bool {
        if !self.is_voice_connected()
            || self.active_join_token_refresh_in_flight
            || self.switch_status.phase.is_in_flight()
        {
            return false;
        }
        let Some(expires_at_ms) = self.active_join_token_expires_at_ms else {
            return false;
        };
        let now_ms = (self.now_provider)();
        if self
            .active_join_token_refresh_retry_after_ms
            .is_some_and(|retry_at| now_ms < retry_at)
        {
            return false;
        }
        expires_at_ms.saturating_sub(now_ms) <= JOIN_TOKEN_REFRESH_LEAD_MS
    }

    /// Builds a [`JoinTokenRefreshWork`] dynamically reading the user's LATEST
    /// `preferred_downlink_audio_mode` right at dispatch time (never frozen
    /// before sleeping).
    pub fn take_due_join_token_refresh(&mut self) -> Option<JoinTokenRefreshWork> {
        if !self.should_refresh_join_token() {
            return None;
        }
        let client = self.api_client.clone()?;
        let channel_id = self.voice.active_channel_id()?.to_string();
        let (identity, display_name) = self.local_sender_identity_and_display_name();
        let auth_bearer = self.current_auth_access_token().ok().flatten();
        let preferred_audio_mix_mode = self.audio_settings.preferred_downlink_audio_mode;
        self.active_join_token_refresh_in_flight = true;
        Some(JoinTokenRefreshWork {
            epoch: self.connection_epoch,
            scope_gen: self.session_scope_generation,
            channel_id,
            client,
            request: RefreshJoinTokenRequest {
                identity,
                display_name,
                metadata: String::new(),
                password: None,
                previous_token: self.active_join_token.clone(),
                preferred_audio_mix_mode,
            },
            auth_bearer,
        })
    }

    /// Applies a refreshed join token only if the epoch, scope, and active
    /// channel still match.
    pub fn apply_refreshed_join_token(
        &mut self,
        epoch: u64,
        scope_gen: u64,
        channel_id: &str,
        token: &JoinTokenResponse,
    ) -> bool {
        self.active_join_token_refresh_in_flight = false;
        if epoch != self.connection_epoch
            || scope_gen != self.session_scope_generation
            || self.voice.active_channel_id() != Some(channel_id)
        {
            return false;
        }
        if let Some(mut old) = self.active_join_token.take() {
            mumbo_voice::zeroize_string(&mut old);
        }
        self.active_join_token = Some(token.token.clone());
        self.active_join_token_expires_at_ms = parse_rfc3339_millis(&token.expires_at);
        self.active_join_token_refresh_failures = 0;
        self.active_join_token_refresh_retry_after_ms = None;
        if let Some(ref mix) = token.audio_mix {
            if mix.reason == AudioMixReason::E2ee {
                self.audio_mix_is_e2ee_channel = true;
                self.audio_mix_server_supported_for_room = false;
            } else if mix.reason == AudioMixReason::MixerUnavailable {
                self.audio_mix_mixer_healthy = false;
            }
        }
        true
    }

    /// Clears the in-flight join-token refresh guard after a failed refresh attempt
    /// and applies escalating cooldown backoff (5s -> 10s -> 30s) so the 50 ms
    /// UI poll loop never hammers `/token/refresh`.
    pub fn fail_join_token_refresh(&mut self, epoch: u64, scope_gen: u64) {
        const BACKOFF_MS: [i64; 3] = [5_000, 10_000, 30_000];
        if epoch == self.connection_epoch && scope_gen == self.session_scope_generation {
            self.active_join_token_refresh_in_flight = false;
            let idx = (self.active_join_token_refresh_failures as usize).min(BACKOFF_MS.len() - 1);
            let delay_ms = BACKOFF_MS[idx];
            self.active_join_token_refresh_failures =
                self.active_join_token_refresh_failures.saturating_add(1);
            self.active_join_token_refresh_retry_after_ms =
                Some((self.now_provider)().saturating_add(delay_ms));
        }
    }

    /// Computes a strictly redacted [`DownlinkAudioStatusSnapshot`] for UI rendering.
    pub fn downlink_audio_status(&self) -> DownlinkAudioStatusSnapshot {
        let raw = self.voice.audio_mix_status();
        let in_voice = self.is_voice_connected();
        let server_supports = self.server_capabilities.supports_server_audio_mix()
            || self
                .server_info
                .as_ref()
                .and_then(|i| i.capabilities.as_ref())
                .is_some_and(|c| c.server_audio_mix)
            || self.audio_mix_server_supported_for_room;
        let active_ch_e2ee = self.audio_mix_is_e2ee_channel
            || self
                .voice
                .active_channel_id()
                .and_then(|id| self.channel_capabilities.get(id))
                .is_some_and(|c| c.e2ee_enabled)
            || raw.reason == AudioMixReason::E2ee;
        let split_identities: BTreeSet<String> = raw.split_identities.into_iter().collect();
        let remote_human_count = self
            .voice
            .participants()
            .iter()
            .filter(|p| {
                !p.is_local && !is_hidden_mixer_participant(&p.identity, DEFAULT_MIXER_IDENTITY)
            })
            .count();
        let (mixed_track_count, split_track_count, direct_track_count, total_active_audio_tracks) =
            if !in_voice {
                (0, 0, 0, 0)
            } else if raw.effective_mode == DownlinkAudioMode::Mixed {
                let mix_count = 1usize;
                let splits = split_identities.len();
                (mix_count, splits, 0, mix_count + splits)
            } else {
                let direct_count = self
                    .voice
                    .subscribed_direct_track_count()
                    .max(remote_human_count);
                (0, 0, direct_count, direct_count)
            };

        DownlinkAudioStatusSnapshot {
            requested_mode: if in_voice {
                raw.requested_mode
            } else {
                self.audio_settings.preferred_downlink_audio_mode
            },
            effective_mode: if in_voice {
                raw.effective_mode
            } else {
                DownlinkAudioMode::Direct
            },
            reason: if active_ch_e2ee {
                AudioMixReason::E2ee
            } else {
                raw.reason
            },
            server_supports_audio_mix: server_supports,
            is_e2ee_channel: active_ch_e2ee,
            is_mixer_healthy: self.audio_mix_mixer_healthy
                && raw.reason != AudioMixReason::MixerUnavailable,
            is_mode_switch_in_flight: self.audio_mix_mode_switch_in_flight,
            split_identities,
            pending_split_identities: self.audio_mix_pending_splits.clone(),
            failed_split_errors: self.audio_mix_failed_speakers.clone(),
            mixed_track_count,
            split_track_count,
            direct_track_count,
            total_active_audio_tracks,
            sample_rate_hz: self.audio_mix_sample_rate_hz,
            channels: self.audio_mix_channels,
            applied_revision: raw.applied_revision,
            pending_revision: raw.pending_revision,
        }
    }

    /// Builds the ordered list of remote human mixer tracks (strictly excluding
    /// local user and hidden `mumbo-mixer`).
    pub fn remote_mixer_tracks(&self) -> Vec<RemoteMixerTrackState> {
        let status = self.downlink_audio_status();
        let mut tracks: Vec<RemoteMixerTrackState> = self
            .voice
            .participants()
            .iter()
            .filter(|p| {
                !p.is_local && !is_hidden_mixer_participant(&p.identity, DEFAULT_MIXER_IDENTITY)
            })
            .map(|p| {
                let setting = self.user_audio_setting(&p.identity);
                let effects = self.remote_user_effects(&p.identity).to_vec();
                let enabled_effect_count = effects.iter().filter(|fx| fx.enabled).count();
                let display_name = self
                    .social_aliases
                    .get(&p.identity)
                    .filter(|s| !s.trim().is_empty())
                    .cloned()
                    .or_else(|| (!p.display_name.trim().is_empty()).then(|| p.display_name.clone()))
                    .unwrap_or_else(|| p.identity.clone());
                RemoteMixerTrackState {
                    track_key: remote_user_track_key(&p.identity),
                    identity: p.identity.clone(),
                    display_name,
                    volume: setting.volume,
                    muted: setting.muted,
                    manual_split: setting.manual_split,
                    effects,
                    enabled_effect_count,
                    is_split: status.split_identities.contains(&p.identity),
                    is_pending: status.pending_split_identities.contains(&p.identity),
                    scoped_error: status.failed_split_errors.get(&p.identity).cloned(),
                    is_speaking: p.is_speaking,
                }
            })
            .collect();
        tracks.sort_by(|a, b| {
            a.display_name
                .to_ascii_lowercase()
                .cmp(&b.display_name.to_ascii_lowercase())
                .then_with(|| a.identity.cmp(&b.identity))
        });
        tracks
    }

    /// Resolves the Preferences -> Audio `Downlink Audio Mode` picker state.
    pub fn downlink_audio_picker_state(&self) -> DownlinkAudioPickerState {
        let status = self.downlink_audio_status();
        DownlinkAudioPickerState::resolve(
            self.audio_settings.preferred_downlink_audio_mode,
            &status,
            self.is_connected,
            self.is_voice_connected(),
            status.server_supports_audio_mix,
            status.is_e2ee_channel,
        )
    }

    /// Resolves the per-user Popover / Audio Mixer control state for `identity`.
    pub fn per_user_audio_mix_control_state(&self, identity: &str) -> PerUserAudioMixControlState {
        let status = self.downlink_audio_status();
        let setting = self.user_audio_setting(identity);
        PerUserAudioMixControlState::resolve(
            identity,
            &status,
            self.audio_settings.preferred_downlink_audio_mode,
            self.is_connected,
            self.is_voice_connected(),
            status.server_supports_audio_mix,
            status.is_e2ee_channel,
            setting.manual_split,
            self.has_enabled_remote_user_effects(identity),
        )
    }

    pub fn recent_bookmarks(&self) -> &[ServerBookmark] {
        &self.recent_bookmarks
    }

    /// Appends a deduplicated system notice to `channel_id` (consecutive
    /// identical notices are collapsed per `screens-catalog.md` §5).
    pub fn append_system_message(&mut self, channel_id: &str, body: impl Into<String>) {
        let text = body.into();
        let trimmed = text.trim();
        if trimmed.is_empty() || channel_id.is_empty() {
            return;
        }
        let messages = self
            .messages_by_channel
            .entry(channel_id.to_string())
            .or_default();
        if messages
            .last()
            .is_some_and(|m| m.is_system && m.body == trimmed)
        {
            return;
        }
        let id = self.next_message_id;
        self.next_message_id = self.next_message_id.wrapping_add(1);
        messages.push(ChannelMessage {
            id,
            server_id: None,
            client_msg_id: None,
            seq: None,
            channel_id: channel_id.to_string(),
            sender_identity: "system".to_string(),
            sender_display_name: "System".to_string(),
            body: trimmed.to_string(),
            timestamp_label: current_clock_label(),
            is_local: false,
            is_system: true,
            is_direct: false,
            direct_peer: None,
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: false,
            reply_to_id: None,
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        });
    }

    /// Sends an optimistic local message into `channel_id`'s workspace stream.
    pub fn send_local_message(
        &mut self,
        channel_id: &str,
        body: impl Into<String>,
    ) -> Option<ChannelMessage> {
        self.send_local_message_with_attachments(channel_id, body, Vec::new())
    }

    /// Sends an optimistic local message with optional validated attachment IDs
    /// (allowing an empty text body when at least one attachment is present).
    pub fn send_local_message_with_attachments(
        &mut self,
        channel_id: &str,
        body: impl Into<String>,
        attachment_ids: Vec<String>,
    ) -> Option<ChannelMessage> {
        self.send_local_message_with_attachments_and_client_id(
            channel_id,
            body,
            attachment_ids,
            None,
        )
    }

    /// Sends an optimistic local message tagged with an explicit `client_msg_id`
    /// so subsequent server echoes / SSE `message_created` frames deduplicate cleanly.
    pub fn send_local_message_with_attachments_and_client_id(
        &mut self,
        channel_id: &str,
        body: impl Into<String>,
        attachment_ids: Vec<String>,
        client_msg_id: Option<String>,
    ) -> Option<ChannelMessage> {
        self.send_local_message_full(
            channel_id,
            body,
            attachment_ids,
            Vec::new(),
            false,
            client_msg_id,
        )
    }

    /// Sends an optimistic local channel message including optional mention metadata.
    pub fn send_local_message_full(
        &mut self,
        channel_id: &str,
        body: impl Into<String>,
        attachment_ids: Vec<String>,
        mention_identities: Vec<String>,
        mention_all: bool,
        client_msg_id: Option<String>,
    ) -> Option<ChannelMessage> {
        self.send_local_message_with_reply(
            channel_id,
            body,
            attachment_ids,
            mention_identities,
            mention_all,
            client_msg_id,
            None,
        )
    }

    /// Sends an optimistic local channel message with optional `reply_to_id`.
    #[allow(clippy::too_many_arguments)]
    pub fn send_local_message_with_reply(
        &mut self,
        channel_id: &str,
        body: impl Into<String>,
        attachment_ids: Vec<String>,
        mention_identities: Vec<String>,
        mention_all: bool,
        client_msg_id: Option<String>,
        reply_to_id: Option<String>,
    ) -> Option<ChannelMessage> {
        let text = body.into();
        let trimmed = text.trim();
        let valid_attachments: Vec<String> = attachment_ids
            .into_iter()
            .filter(|id| is_valid_attachment_id(id))
            .take(MAX_ATTACHMENTS_PER_MESSAGE)
            .collect();
        if (trimmed.is_empty() && valid_attachments.is_empty()) || channel_id.is_empty() {
            return None;
        }
        let (identity, display_name) = self.local_sender_identity_and_display_name();
        let id = self.next_message_id;
        self.next_message_id = self.next_message_id.wrapping_add(1);
        let msg = ChannelMessage {
            id,
            server_id: None,
            client_msg_id: client_msg_id
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty()),
            seq: None,
            channel_id: channel_id.to_string(),
            sender_identity: identity,
            sender_display_name: display_name,
            body: trimmed.to_string(),
            timestamp_label: current_clock_label(),
            is_local: true,
            is_system: false,
            is_direct: false,
            direct_peer: None,
            attachment_ids: valid_attachments,
            mention_identities,
            mention_all,
            reply_to_id: reply_to_id
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty()),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        };
        self.messages_by_channel
            .entry(channel_id.to_string())
            .or_default()
            .push(msg.clone());
        Some(msg)
    }

    /// Optimistically edits an author-owned, non-system, non-deleted server message
    /// in place and returns its exact previous snapshot for rollback on `PATCH` failure.
    ///
    /// Returns `None` if the target is missing, ineligible (not owned by the local
    /// identity, system, deleted, or lacks a server message ID), empty without
    /// attachments, or unchanged after trimming.
    pub fn begin_local_edit(
        &mut self,
        is_direct: bool,
        target_id: &str,
        message_id: &str,
        new_body: &str,
        mention_identities: Option<Vec<String>>,
        mention_all: Option<bool>,
    ) -> Option<ChannelMessage> {
        let target = target_id.trim();
        let msg_id = message_id.trim();
        if target.is_empty() || msg_id.is_empty() {
            return None;
        }
        let local_id = self
            .local_identity()
            .map(str::trim)
            .filter(|s| !s.is_empty())?
            .to_string();
        let trimmed_body = new_body.trim();
        let next_mention_all = if is_direct { Some(false) } else { mention_all };

        let list = if is_direct {
            self.direct_messages_by_peer.get_mut(target)?
        } else {
            self.messages_by_channel.get_mut(target)?
        };
        let msg = list
            .iter_mut()
            .find(|m| m.server_id.as_deref() == Some(msg_id))?;
        if msg.is_system
            || msg.deleted_at.is_some()
            || msg.sender_identity.trim() != local_id
            || msg.server_id.as_deref().is_none_or(|s| s.trim().is_empty())
        {
            return None;
        }
        if trimmed_body.is_empty() && msg.attachment_ids.is_empty() {
            return None;
        }

        let body_changed = msg.body.trim() != trimmed_body;
        let mentions_changed = mention_identities
            .as_ref()
            .is_some_and(|next| next != &msg.mention_identities);
        let mention_all_changed = next_mention_all.is_some_and(|next| next != msg.mention_all);
        if !body_changed && !mentions_changed && !mention_all_changed {
            return None;
        }

        let previous = msg.clone();
        msg.body = trimmed_body.to_string();
        if let Some(next_mentions) = mention_identities {
            msg.mention_identities = next_mentions;
        }
        if is_direct {
            msg.mention_all = false;
        } else if let Some(next_all) = next_mention_all {
            msg.mention_all = next_all;
        }
        let updated_clone = msg.clone();
        if is_direct {
            self.direct_conversations_mutation_generation = self
                .direct_conversations_mutation_generation
                .wrapping_add(1);
            self.refresh_direct_conversation_preview_if_latest(target, &updated_clone);
        }
        self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
        Some(previous)
    }

    /// Applies the server-authoritative `PATCH` response for an edited message and
    /// bumps `event_sequence_applied` so the timeline re-renders `(edited)` captions.
    pub fn confirm_local_edit(
        &mut self,
        is_direct: bool,
        target_id: &str,
        dto: &MessageDto,
    ) -> bool {
        let changed = if is_direct {
            self.upsert_direct_message(target_id, dto, false)
        } else {
            self.upsert_server_message(target_id, dto, false)
        };
        if changed {
            self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
        }
        changed
    }

    /// Restores the exact snapshot captured by [`Self::begin_local_edit`] when a
    /// `PATCH` edit request fails.
    pub fn rollback_local_edit(&mut self, previous: ChannelMessage) -> bool {
        let is_direct = previous.is_direct;
        let peer_owned = previous.direct_peer.clone();
        let target_key = if is_direct {
            peer_owned.as_deref().unwrap_or("")
        } else {
            previous.channel_id.as_str()
        };
        if target_key.trim().is_empty() {
            return false;
        }
        let list = if is_direct {
            self.direct_messages_by_peer.get_mut(target_key)
        } else {
            self.messages_by_channel.get_mut(target_key)
        };
        let Some(list) = list else {
            return false;
        };
        let Some(slot) = list.iter_mut().find(|m| {
            (previous.server_id.is_some() && m.server_id == previous.server_id)
                || m.id == previous.id
        }) else {
            return false;
        };
        *slot = previous.clone();
        if is_direct {
            self.direct_conversations_mutation_generation = self
                .direct_conversations_mutation_generation
                .wrapping_add(1);
            self.refresh_direct_conversation_preview_if_latest(target_key, &previous);
        }
        self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
        true
    }

    /// Optimistically toggles `emoji` on a persisted channel or DM message,
    /// returning `(adding, previous_reactions)` for API dispatch & rollback.
    pub fn begin_local_reaction_toggle(
        &mut self,
        is_direct: bool,
        target_id: &str,
        message_id: &str,
        emoji: &str,
    ) -> Option<(bool, Vec<ReactionSummary>)> {
        let target = target_id.trim();
        let msg_id = message_id.trim();
        let trimmed_emoji = emoji.trim();
        if target.is_empty()
            || msg_id.is_empty()
            || trimmed_emoji.is_empty()
            || trimmed_emoji.len() > crate::api::MAX_REACTION_EMOJI_BYTES
        {
            return None;
        }
        let list = if is_direct {
            self.direct_messages_by_peer.get_mut(target)?
        } else {
            self.messages_by_channel.get_mut(target)?
        };
        let msg = list
            .iter_mut()
            .find(|m| m.server_id.as_deref() == Some(msg_id))?;
        if msg.is_system || msg.deleted_at.is_some() {
            return None;
        }

        let previous = msg.reactions.clone();
        let adding = if let Some(pos) = msg.reactions.iter().position(|r| r.emoji == trimmed_emoji)
        {
            if msg.reactions[pos].reacted_by_me {
                if msg.reactions[pos].count <= 1 {
                    msg.reactions.remove(pos);
                } else {
                    msg.reactions[pos].count -= 1;
                    msg.reactions[pos].reacted_by_me = false;
                }
                false
            } else {
                msg.reactions[pos].count = msg.reactions[pos].count.saturating_add(1);
                msg.reactions[pos].reacted_by_me = true;
                true
            }
        } else {
            if msg.reactions.len() >= 20 {
                return None;
            }
            msg.reactions.push(ReactionSummary {
                emoji: trimmed_emoji.to_string(),
                count: 1,
                reacted_by_me: true,
            });
            true
        };
        self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
        Some((adding, previous))
    }

    /// Reconciles server-authoritative reaction summaries returned by `PUT`/`DELETE`.
    pub fn confirm_local_reaction(
        &mut self,
        is_direct: bool,
        target_id: &str,
        message_id: &str,
        reactions: Vec<ReactionSummary>,
    ) -> bool {
        let target = target_id.trim();
        let msg_id = message_id.trim();
        let list = if is_direct {
            self.direct_messages_by_peer.get_mut(target)
        } else {
            self.messages_by_channel.get_mut(target)
        };
        let Some(msg) = list.and_then(|l| {
            l.iter_mut()
                .find(|m| m.server_id.as_deref() == Some(msg_id))
        }) else {
            return false;
        };
        if msg.deleted_at.is_some() {
            return false;
        }
        if msg.reactions != reactions {
            msg.reactions = reactions;
            self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
            return true;
        }
        false
    }

    /// Restores `previous` reaction summaries when a reaction request fails.
    pub fn rollback_local_reaction(
        &mut self,
        is_direct: bool,
        target_id: &str,
        message_id: &str,
        previous: Vec<ReactionSummary>,
    ) -> bool {
        self.confirm_local_reaction(is_direct, target_id, message_id, previous)
    }

    /// Optimistically tombstones an eligible channel or DM message, returning
    /// its exact previous snapshot for rollback on `DELETE` failure.
    pub fn begin_local_delete(
        &mut self,
        is_direct: bool,
        target_id: &str,
        message_id: &str,
    ) -> Option<ChannelMessage> {
        let target = target_id.trim();
        let msg_id = message_id.trim();
        if target.is_empty() || msg_id.is_empty() {
            return None;
        }
        let local_id = self
            .local_identity()
            .map(str::trim)
            .filter(|s| !s.is_empty())?
            .to_string();
        let can_mod = self.can_moderate_participants;
        let list = if is_direct {
            self.direct_messages_by_peer.get_mut(target)?
        } else {
            self.messages_by_channel.get_mut(target)?
        };
        let msg = list
            .iter_mut()
            .find(|m| m.server_id.as_deref() == Some(msg_id))?;
        if msg.is_system || msg.deleted_at.is_some() {
            return None;
        }
        let is_author = msg.sender_identity.trim() == local_id;
        if is_direct {
            if !is_author {
                return None;
            }
        } else if !is_author && !can_mod {
            return None;
        }
        let previous = msg.clone();
        msg.body.clear();
        msg.attachment_ids.clear();
        msg.mention_identities.clear();
        msg.mention_all = false;
        msg.reactions.clear();
        msg.edited_at = None;
        msg.deleted_at = Some("pending".to_string());
        let cloned = msg.clone();
        if is_direct {
            self.direct_conversations_mutation_generation = self
                .direct_conversations_mutation_generation
                .wrapping_add(1);
            self.refresh_direct_conversation_preview_if_latest(target, &cloned);
        }
        self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
        Some(previous)
    }

    /// Reconciles the server-authoritative tombstone returned by `DELETE`.
    pub fn confirm_local_delete(
        &mut self,
        is_direct: bool,
        target_id: &str,
        dto: &MessageDto,
    ) -> bool {
        self.confirm_local_edit(is_direct, target_id, dto)
    }

    /// Restores the exact message snapshot captured by [`Self::begin_local_delete`].
    pub fn rollback_local_delete(&mut self, previous: ChannelMessage) -> bool {
        self.rollback_local_edit(previous)
    }

    /// Applies a `message_reactions_updated` SSE event in place while preserving
    /// the viewer's `reacted_by_me` flag when another participant reacted, and
    /// enforcing fail-closed bidirectional participant isolation for DMs.
    fn apply_reaction_sse_event(&mut self, reaction: &MessageReactionsUpdatedPayload) -> bool {
        let msg_id = reaction.message_id.trim();
        let emoji = reaction.emoji.trim();
        let actor = reaction.actor.trim();
        if msg_id.is_empty() || emoji.is_empty() || actor.is_empty() {
            return false;
        }
        let local_id = self
            .local_identity()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let is_self_actor = local_id.as_deref() == Some(actor);

        let list = if reaction.scope == "direct" {
            let Some(local) = local_id.as_deref() else {
                return false;
            };
            let peer_opt = reaction
                .peer_identity
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let peer = if actor == local {
                match peer_opt {
                    Some(p) if p != local => p,
                    _ => return false,
                }
            } else if peer_opt == Some(local) {
                actor
            } else {
                return false;
            };
            self.direct_messages_by_peer.get_mut(peer)
        } else if reaction.scope == "channel" || reaction.scope == "tree" {
            let Some(ch) = reaction
                .channel_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
            else {
                return false;
            };
            self.messages_by_channel.get_mut(ch)
        } else {
            return false;
        };

        let Some(msg) = list.and_then(|l| {
            l.iter_mut()
                .find(|m| m.server_id.as_deref() == Some(msg_id))
        }) else {
            return false;
        };
        if msg.is_system || msg.deleted_at.is_some() {
            return false;
        }

        let changed = if reaction.count == 0 {
            let before = msg.reactions.len();
            msg.reactions.retain(|r| r.emoji != emoji);
            msg.reactions.len() != before
        } else if let Some(entry) = msg.reactions.iter_mut().find(|r| r.emoji == emoji) {
            let next_me = if is_self_actor {
                reaction.action == "added"
            } else {
                entry.reacted_by_me
            };
            let did_change = entry.count != reaction.count || entry.reacted_by_me != next_me;
            entry.count = reaction.count;
            entry.reacted_by_me = next_me;
            did_change
        } else {
            msg.reactions.push(ReactionSummary {
                emoji: emoji.to_string(),
                count: reaction.count,
                reacted_by_me: is_self_actor && reaction.action == "added",
            });
            true
        };
        if changed {
            self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
        }
        changed
    }

    /// Returns the active join JWT held strictly in memory (never logged/persisted).
    pub fn active_join_token(&self) -> Option<&str> {
        self.active_join_token.as_deref()
    }

    /// Returns the current composer pending attachment queue.
    pub fn pending_attachments(&self) -> &[PendingAttachmentItem] {
        &self.pending_attachments
    }

    /// Returns a specific pending attachment item by `local_id`.
    pub fn pending_attachment(&self, local_id: &str) -> Option<&PendingAttachmentItem> {
        self.pending_attachments
            .iter()
            .find(|item| item.local_id == local_id)
    }

    /// Enqueues a pending image attachment up to [`MAX_ATTACHMENTS_PER_MESSAGE`].
    pub fn enqueue_pending_attachment(
        &mut self,
        item: PendingAttachmentItem,
    ) -> Result<(), String> {
        if self.pending_attachments.len() >= MAX_ATTACHMENTS_PER_MESSAGE {
            return Err(format!(
                "You can attach up to {MAX_ATTACHMENTS_PER_MESSAGE} images per message."
            ));
        }
        self.pending_attachments.push(item);
        Ok(())
    }

    /// Updates a pending item's status by `local_id`.
    pub fn set_pending_attachment_status(
        &mut self,
        local_id: &str,
        status: PendingAttachmentStatus,
    ) {
        if let Some(item) = self
            .pending_attachments
            .iter_mut()
            .find(|i| i.local_id == local_id)
        {
            item.status = status;
        }
    }

    /// Stores compressed image bytes/metadata on a pending item and marks it uploading.
    pub fn set_pending_attachment_compressed(
        &mut self,
        local_id: &str,
        compressed: CompressedImage,
    ) {
        if let Some(item) = self
            .pending_attachments
            .iter_mut()
            .find(|i| i.local_id == local_id)
        {
            item.filename = compressed.filename;
            item.mime_type = compressed.mime_type;
            item.size_bytes = compressed.bytes.len() as u64;
            item.width = compressed.width;
            item.height = compressed.height;
            item.compressed_bytes = compressed.bytes;
            item.status = PendingAttachmentStatus::Uploading;
        }
    }

    /// Removes a pending attachment item by `local_id`.
    pub fn remove_pending_attachment(&mut self, local_id: &str) -> bool {
        let before = self.pending_attachments.len();
        self.pending_attachments
            .retain(|item| item.local_id != local_id);
        before != self.pending_attachments.len()
    }

    /// Clears all pending attachments from the composer queue.
    pub fn clear_pending_attachments(&mut self) {
        self.pending_attachments.clear();
    }

    /// Returns uploaded attachment IDs ready to attach to the outgoing message.
    pub fn ready_pending_attachment_ids(&self) -> Vec<String> {
        self.pending_attachments
            .iter()
            .filter_map(|item| item.ready_attachment_id().map(str::to_string))
            .collect()
    }

    /// Records server attachment metadata (dimensions, byte size) for gallery display.
    pub fn record_attachment_metadata(&mut self, meta: AttachmentResponse) {
        if is_valid_attachment_id(&meta.id) {
            self.attachment_metadata.insert(meta.id.clone(), meta);
        }
    }

    /// Returns recorded server metadata for `attachment_id`, if available.
    pub fn attachment_metadata(&self, attachment_id: &str) -> Option<&AttachmentResponse> {
        self.attachment_metadata.get(attachment_id)
    }

    /// Returns a cloned copy of all recorded attachment metadata (for gallery display).
    pub fn attachment_metadata_map(&self) -> HashMap<String, AttachmentResponse> {
        self.attachment_metadata.clone()
    }

    pub fn messages_for_channel(&self, channel_id: &str) -> &[ChannelMessage] {
        self.messages_by_channel
            .get(channel_id)
            .map(Vec::as_slice)
            .unwrap_or(&[])
    }

    pub fn add_or_update_bookmark(&mut self, bookmark: ServerBookmark) {
        let previous = self.bookmarks.iter().find(|b| b.id == bookmark.id).cloned();
        let updated_url = normalize_server_url(&bookmark.base_url).ok();
        let updated_user = bookmark.effective_username();
        let updated_keeps_remember =
            bookmark.auth_mode == BookmarkAuthMode::Account && bookmark.remember_password;

        if let Some(existing) = self.bookmarks.iter_mut().find(|b| b.id == bookmark.id) {
            *existing = bookmark;
        } else {
            self.bookmarks.push(bookmark);
        }

        // Ref-counted password cleanup if an opted-in Account bookmark stopped opting in,
        // changed server URL, changed username, or switched to Guest.
        if let Some(prev) = previous {
            if prev.auth_mode == BookmarkAuthMode::Account && prev.remember_password {
                let prev_url = normalize_server_url(&prev.base_url).ok();
                let prev_user = prev.effective_username();
                let still_same_slot =
                    updated_keeps_remember && prev_url == updated_url && prev_user == updated_user;
                if !still_same_slot {
                    let _ = self.delete_account_password_if_unreferenced(
                        &prev.base_url,
                        prev_user.as_deref(),
                        None,
                    );
                }
            }
        }
        self.persist_bookmarks_if_configured();
    }

    pub fn remove_bookmark(&mut self, bookmark_id: &str) -> bool {
        let removed = self.bookmarks.iter().find(|b| b.id == bookmark_id).cloned();
        let before = self.bookmarks.len();
        self.bookmarks.retain(|b| b.id != bookmark_id);
        let did_remove = before != self.bookmarks.len();
        if did_remove {
            if let Some(prev) = removed {
                if prev.auth_mode == BookmarkAuthMode::Account && prev.remember_password {
                    let prev_user = prev.effective_username();
                    let _ = self.delete_account_password_if_unreferenced(
                        &prev.base_url,
                        prev_user.as_deref(),
                        None,
                    );
                }
            }
            self.persist_bookmarks_if_configured();
        }
        did_remove
    }

    /// Connects to a Mumbo control-plane server and loads its channel tree.
    pub fn connect(&mut self, bookmark: ServerBookmark) -> Result<(), SessionError> {
        let _ = self.connect_with_auto_join(bookmark, None)?;
        Ok(())
    }

    /// Connects to a Mumbo control-plane server concurrently via
    /// [`fetch_connect_bundle`] and optionally pipelines a speculative join
    /// token request for an explicit saved/root `auto_join_channel_id`.
    ///
    /// Returns `Ok(true)` when auto-join succeeded and committed voice media,
    /// or `Ok(false)` when idle browsing or when the speculative target fell
    /// back safely (deleted, password-gated, or denied). Idle connect never
    /// requests a token or touches microphone hardware.
    pub fn connect_with_auto_join(
        &mut self,
        bookmark: ServerBookmark,
        auto_join_channel_id: Option<&str>,
    ) -> Result<bool, SessionError> {
        let connect_gen = self.begin_connect_attempt();
        let client = self.build_client(&bookmark.base_url)?;
        let owner = self
            .remembered_password_owner(&bookmark.base_url)
            .map(str::to_string);
        let is_remembered = self.is_remember_password_opted_in(
            &bookmark.base_url,
            bookmark.effective_username().as_deref(),
        );
        let pre_auth = prepare_pre_connect_auth(
            &client,
            &bookmark,
            None,
            None,
            self.credential_store.as_ref(),
            owner.as_deref(),
            is_remembered,
            self.now_unix_ms(),
        )
        .map_err(|err| SessionError::Api(ApiError::Transport(err.to_string())))?;
        let auth_bearer = pre_auth.access_token.as_deref();
        let auth_identity = pre_auth.summary.as_ref().map(|s| s.user_id.as_str());
        let auth_display = pre_auth
            .summary
            .as_ref()
            .map(|s| s.preferred_display_label());
        let bundle = fetch_connect_bundle_with_auth_and_mix_mode(
            &client,
            &bookmark,
            auto_join_channel_id,
            auth_bearer,
            auth_identity,
            auth_display,
            self.audio_settings.preferred_downlink_audio_mode,
        )?;
        let channel_exists = auto_join_channel_id
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .is_some_and(|target| bundle.channels_meta.channels.iter().any(|c| c.id == target));

        if !self.apply_connected_with_pre_auth(
            connect_gen,
            client,
            bookmark,
            bundle.info,
            bundle.channels_meta.channels,
            bundle.presence,
            bundle.health_rtt_ms,
            Some(pre_auth),
        )? {
            return Ok(false);
        }
        self.record_connect_timing_ms(bundle.total_connect_ms);
        self.set_server_capabilities(bundle.server_caps);
        self.set_channel_capabilities(bundle.channels_meta.capabilities);
        self.set_channel_node_routing(bundle.channels_meta.node_routing);
        self.set_channel_move_permissions(bundle.channels_meta.move_permissions);
        self.apply_channel_read_summaries(&bundle.channels_meta.read_summaries);

        let Some(SpeculativeTokenFetch {
            channel_id: target_id,
            result: token_res,
        }) = bundle.speculative_token
        else {
            return Ok(false);
        };
        if !channel_exists {
            return Ok(false);
        }
        let Ok((token, routing, server_timing, token_mint_ms)) = token_res else {
            // Graceful fallback to connected browsing state when the target is
            // deleted, password-gated, or unauthorized.
            return Ok(false);
        };
        let gen = self.begin_channel_switch(&target_id);
        let _ = self.prepare_audio_for_join();
        self.record_server_timing(server_timing, token_mint_ms);
        match self.apply_join_token_with_routing_for_generation(gen, &target_id, &token, &routing) {
            Ok(true) => {
                let ch_name = self.display_name_for_channel(&target_id);
                self.append_system_message(&target_id, format!("Joined voice ({ch_name})"));
                Ok(true)
            }
            Ok(false) | Err(_) => Ok(false),
        }
    }

    /// Returns the latest privacy-safe per-phase join latency diagnostics.
    pub fn last_join_timing(&self) -> JoinTimingDiagnostics {
        self.last_join_timing
    }

    /// Records the wall-clock control-plane connect duration (ms only).
    pub fn record_connect_timing_ms(&mut self, server_connect_ms: u64) {
        self.last_join_timing.server_connect_ms = Some(server_connect_ms);
    }

    /// Records parsed numeric `Server-Timing` durations and client token RTT.
    pub fn record_server_timing(&mut self, timing: TokenServerTiming, token_mint_ms: u64) {
        self.last_join_timing.token_mint_ms = Some(token_mint_ms);
        self.last_join_timing.server_acl_ms = timing.acl_ms;
        self.last_join_timing.server_conflict_ms = timing.conflict_ms;
        self.last_join_timing.server_mint_ms = timing.mint_ms;
    }

    /// Records non-capturing audio preparation elapsed duration (ms only).
    pub fn record_audio_prep_ms(&mut self, elapsed_ms: u64) {
        self.last_join_timing.audio_prep_ms = Some(elapsed_ms);
    }

    /// Prepares non-capturing audio preferences/quality state ahead of or
    /// overlapping token minting. Never starts microphone capture or preview.
    pub fn prepare_audio_for_join(&mut self) -> Result<u64, SessionError> {
        self.voice.set_audio_role(self.audio_settings.audio_role)?;
        let elapsed_ms = self.voice.prepare_audio_for_join(
            Some(self.audio_settings.audio_bitrate_bps),
            self.audio_settings.hi_res_audio,
            self.audio_settings.auto_gain_control,
        )?;
        let recorded = self.voice.last_prep_ms().unwrap_or(elapsed_ms);
        self.last_join_timing.audio_prep_ms = Some(recorded);
        Ok(recorded)
    }

    /// Enables post-connect microphone transmission asynchronously under
    /// `(connection_epoch, switch_generation)` guard after `Ready` is reported.
    ///
    /// Returns `Ok(false)` safely when superseded, disconnected, muted,
    /// deafened, or in Push-to-Talk mode. Surfaces redacted warnings on failure.
    pub fn enable_post_connect_transmit_for_generation(
        &mut self,
        epoch: u64,
        generation: u64,
    ) -> Result<bool, SessionError> {
        if self.connection_epoch != epoch
            || generation == 0
            || generation != self.switch_generation
            || self.switch_status.phase != ChannelSwitchPhase::Ready
            || !matches!(
                self.voice.connection_state(),
                VoiceConnectionState::Connected { .. }
            )
        {
            return Ok(false);
        }
        if self.voice.is_muted()
            || self.voice.is_deafened()
            || self.transmit_mode != TransmitMode::VoiceActivity
        {
            return Ok(false);
        }
        let start = Instant::now();
        let res = self.voice.set_transmitting(true);
        let elapsed_ms = start.elapsed().as_millis() as u64;
        self.last_join_timing.mic_publish_ms = Some(elapsed_ms);
        match res {
            Ok(()) => {
                self.sync_local_speaking_context();
                Ok(true)
            }
            Err(err) => {
                let redacted = sanitize_switch_error(&err.to_string());
                self.push_toast(
                    "Microphone failed",
                    redacted.clone(),
                    ToastSeverity::Warning,
                );
                Err(SessionError::Voice(match err {
                    VoiceError::InvalidToken(_) => VoiceError::InvalidToken(redacted),
                    VoiceError::NotConnected => VoiceError::NotConnected,
                    VoiceError::LimitExceeded(_) => VoiceError::LimitExceeded(redacted),
                    VoiceError::Transport(_) => VoiceError::Transport(redacted),
                }))
            }
        }
    }

    pub fn set_server_capabilities(&mut self, caps: ServerCapabilities) {
        self.server_capabilities = caps;
    }

    pub fn loopback_server_disabled_reason(&self) -> Option<String> {
        if !self.is_connected || self.server_info.is_none() {
            return Some("Connect to a Mumbo server to enable Server loopback.".to_string());
        }
        match self.server_capabilities.server_loopback_enabled {
            Some(true) => None,
            Some(false) => {
                Some("Server loopback is disabled by this server's configuration.".to_string())
            }
            None => Some("Server loopback is not advertised by this server.".to_string()),
        }
    }

    pub fn loopback_generation(&self) -> u64 {
        self.loopback_generation
    }

    pub fn set_loopback_local(&mut self, enabled: bool) -> Result<(), SessionError> {
        self.stop_loopback()?;
        self.loopback_error = None;
        if enabled {
            let _ = self.force_release_ptt(PttReleaseReason::MutedOrDeafened);
            self.voice.set_loopback_local(true)?;
        }
        self.sync_local_speaking_context();
        Ok(())
    }

    pub fn set_loopback_gain(&mut self, gain: f32) -> f32 {
        self.voice.set_loopback_gain(gain)
    }

    pub fn begin_server_loopback(
        &mut self,
    ) -> Result<(MumboApiClient, CreateLoopbackSessionRequest, u64), SessionError> {
        if let Some(reason) = self.loopback_server_disabled_reason() {
            self.loopback_error = Some(reason.clone());
            return Err(SessionError::Voice(VoiceError::Transport(reason)));
        }
        let client = self.require_client()?.clone();
        let _ = self
            .active_bookmark
            .as_ref()
            .ok_or(SessionError::NotConnected)?;
        self.stop_loopback()?;
        let gen = self.loopback_generation;
        let (identity, display_name) = self.local_sender_identity_and_display_name();
        let req = CreateLoopbackSessionRequest {
            identity,
            display_name: Some(display_name),
            channel_id: self
                .active_channel_id()
                .map(str::to_string)
                .or_else(|| self.selected_channel_id.clone()),
        };
        Ok((client, req, gen))
    }

    pub fn finish_server_loopback(
        &mut self,
        gen: u64,
        session: crate::api::LoopbackSessionResponse,
    ) -> Result<bool, SessionError> {
        if gen != self.loopback_generation {
            return Ok(false);
        }
        let audio_profile = mumbo_voice::AudioProfile::parse(&session.audio_profile)
            .unwrap_or(mumbo_voice::AudioProfile::Voice);
        let session_id = session.session_id.clone();
        let params = ServerLoopbackParams {
            session_id: session.session_id,
            room_name: session.room_name,
            url: session.url,
            publisher_token: session.publisher_token,
            subscriber_token: session.subscriber_token,
            publisher_identity: session.publisher_identity,
            subscriber_identity: session.subscriber_identity,
            audio_profile,
        };
        if let Err(err) = self.voice.start_server_loopback(params) {
            self.loopback_error = Some(err.to_string());
            return Err(SessionError::Voice(err));
        }
        let _ = self.force_release_ptt(PttReleaseReason::MutedOrDeafened);
        self.active_loopback_session_id = Some(session_id);
        self.loopback_error = None;
        self.sync_local_speaking_context();
        Ok(true)
    }

    pub fn set_loopback_error(&mut self, msg: Option<String>) {
        self.loopback_error = msg;
    }

    pub fn stop_loopback(&mut self) -> Result<(), SessionError> {
        let (cleanup, stop_res) = self.stop_loopback_inner();
        if let Some((client, session_id)) = cleanup {
            let _ = client.delete_loopback_session(&session_id);
        }
        stop_res?;
        Ok(())
    }

    /// Stops local/server voice loopback under lock and returns any remote
    /// session cleanup handle so callers (e.g. window close) can send HTTP
    /// `DELETE` after dropping the session mutex.
    pub fn stop_loopback_take_cleanup(&mut self) -> Option<(MumboApiClient, String)> {
        self.stop_loopback_inner().0
    }

    fn stop_loopback_inner(
        &mut self,
    ) -> (Option<(MumboApiClient, String)>, Result<(), VoiceError>) {
        self.loopback_generation = self.loopback_generation.wrapping_add(1);
        let session_id = self.active_loopback_session_id.take();
        let client = self.api_client.clone();
        let stop_res = self.voice.stop_loopback();
        let cleanup = match (client, session_id) {
            (Some(c), Some(sid)) => Some((c, sid)),
            _ => None,
        };
        (cleanup, stop_res)
    }

    /// Returns pre-connect server probe snapshots keyed by normalized base URL.
    pub fn server_probes(&self) -> &HashMap<String, ServerProbeSnapshot> {
        &self.server_probes
    }

    /// Returns the pre-connect probe snapshot for `base_url` after normalization.
    pub fn server_probe(&self, base_url: &str) -> Option<&ServerProbeSnapshot> {
        let key = normalize_probe_url(base_url).ok()?;
        self.server_probes.get(&key)
    }

    /// Returns the last recorded ping RTT for `base_url` (checking raw and normalized keys).
    pub fn last_ping_ms(&self, base_url: &str) -> Option<u64> {
        self.last_ping_ms.get(base_url).copied().or_else(|| {
            normalize_probe_url(base_url)
                .ok()
                .and_then(|norm| self.last_ping_ms.get(&norm).copied())
        })
    }

    /// Advances and returns the monotonic probe generation for `base_url`.
    pub fn next_probe_generation(&mut self, base_url: &str) -> u64 {
        let key = normalize_probe_url(base_url)
            .unwrap_or_else(|_| base_url.trim().trim_end_matches('/').to_string());
        let entry = self.server_probe_generations.entry(key).or_insert(0);
        *entry = entry.wrapping_add(1).max(1);
        *entry
    }

    /// Advances and returns the monotonic fast `GET /healthz` generation for `base_url`.
    pub fn next_health_probe_generation(&mut self, base_url: &str) -> u64 {
        let key = normalize_probe_url(base_url)
            .unwrap_or_else(|_| base_url.trim().trim_end_matches('/').to_string());
        let entry = self.server_health_generations.entry(key).or_insert(0);
        *entry = entry.wrapping_add(1).max(1);
        *entry
    }

    /// Invalidates all in-flight pre-connect status and health probes so late
    /// completions arriving after connect, unmap, focus loss, or leave are discarded.
    pub fn invalidate_all_server_probes(&mut self) {
        for gen in self.server_probe_generations.values_mut() {
            *gen = gen.wrapping_add(1).max(1);
        }
        for gen in self.server_health_generations.values_mut() {
            *gen = gen.wrapping_add(1).max(1);
        }
        self.server_probe_pending_recovery.clear();
    }

    /// Normalizes, deduplicates, filters active HTTP `429` backoffs, and allocates
    /// fresh probe generations for a batch of candidate server URLs.
    pub fn prepare_server_probe_targets(
        &mut self,
        urls: impl IntoIterator<Item = String>,
        now_ms: u64,
    ) -> Vec<(String, u64)> {
        let mut seen = HashSet::new();
        let mut targets = Vec::new();
        for raw in urls {
            let Ok(canonical) = normalize_probe_url(&raw) else {
                continue;
            };
            if !seen.insert(canonical.clone()) {
                continue;
            }
            if self
                .server_probes
                .get(&canonical)
                .is_some_and(|probe| probe.is_rate_limited_at(now_ms))
            {
                continue;
            }
            let gen = self.next_probe_generation(&canonical);
            targets.push((canonical, gen));
        }
        targets
    }

    /// Normalizes, deduplicates, and allocates fresh `GET /healthz` generations
    /// for a batch of candidate server URLs (never skipping HTTP `429` status backoffs).
    pub fn prepare_health_probe_targets(
        &mut self,
        urls: impl IntoIterator<Item = String>,
    ) -> Vec<(String, u64)> {
        let mut seen = HashSet::new();
        let mut targets = Vec::new();
        for raw in urls {
            let Ok(canonical) = normalize_probe_url(&raw) else {
                continue;
            };
            if !seen.insert(canonical.clone()) {
                continue;
            }
            let gen = self.next_health_probe_generation(&canonical);
            targets.push((canonical, gen));
        }
        targets
    }

    /// Returns the shared pooled keep-alive [`HttpTransport`] for background
    /// Welcome Hub and in-channel `/healthz` probes.
    pub fn probe_transport(&self) -> Arc<dyn HttpTransport> {
        Arc::clone(&self.probe_http_transport)
    }

    /// Applies a fast `1 s` `GET /healthz` probe result when `generation` matches.
    ///
    /// - On `Ok(rtt_ms)`: updates `rtt_ms = Some(rtt_ms)`, `failed = false`, and
    ///   `last_ping_ms`, preserving cached `active_users`/`max_users` and any
    ///   still-active HTTP `429` backoff window. Reports offline -> online recovery
    ///   and whether the `>= 5 s` per-URL recovery cooldown (and `429` backoff)
    ///   allows triggering a `GET /api/v1/status` refresh.
    /// - On `Err(_)`: sets `rtt_ms = None`, clears cached counts, sets `failed = true`,
    ///   and keeps any still-active HTTP `429` backoff window.
    pub fn apply_health_probe_result(
        &mut self,
        base_url: &str,
        generation: u64,
        result: Result<u64, ApiError>,
        now_ms: u64,
    ) -> HealthProbeApplyOutcome {
        let ignored = HealthProbeApplyOutcome {
            applied: false,
            recovered: false,
            should_refresh_status: false,
        };
        if generation == 0 {
            return ignored;
        }
        let Ok(key) = normalize_probe_url(base_url) else {
            return ignored;
        };
        if self.server_health_generations.get(&key).copied() != Some(generation) {
            return ignored;
        }

        let prev = self.server_probes.get(&key).cloned();
        let active_rate_limit = prev
            .as_ref()
            .and_then(|p| p.rate_limited_until_ms)
            .filter(|&until| until > now_ms);

        match result {
            Ok(rtt_ms) => {
                let was_failed = prev.as_ref().is_some_and(|p| p.failed);
                let (cached_active, cached_max) = prev
                    .as_ref()
                    .map(|p| (p.active_users, p.max_users))
                    .unwrap_or((None, None));
                self.server_probes.insert(
                    key.clone(),
                    ServerProbeSnapshot {
                        rtt_ms: Some(rtt_ms),
                        active_users: cached_active,
                        max_users: cached_max,
                        failed: false,
                        rate_limited_until_ms: active_rate_limit,
                    },
                );
                self.last_ping_ms.insert(key.clone(), rtt_ms);

                let pending = self.server_probe_pending_recovery.contains(&key);
                let should_attempt_recovery = was_failed || pending;
                let should_refresh_status = if should_attempt_recovery {
                    if active_rate_limit.is_some() {
                        self.server_probe_pending_recovery.remove(&key);
                        false
                    } else {
                        let cooldown_elapsed = self
                            .server_probe_recovery_last_ms
                            .get(&key)
                            .is_none_or(|&last| {
                                now_ms.saturating_sub(last) >= SERVER_PROBE_RECOVERY_COOLDOWN_MS
                            });
                        if cooldown_elapsed {
                            self.server_probe_pending_recovery.remove(&key);
                            self.server_probe_recovery_last_ms.insert(key, now_ms);
                            true
                        } else {
                            self.server_probe_pending_recovery.insert(key);
                            false
                        }
                    }
                } else {
                    false
                };

                HealthProbeApplyOutcome {
                    applied: true,
                    recovered: was_failed,
                    should_refresh_status,
                }
            }
            Err(_) => {
                self.server_probe_pending_recovery.remove(&key);
                self.server_probes.insert(
                    key,
                    ServerProbeSnapshot {
                        rtt_ms: None,
                        active_users: None,
                        max_users: None,
                        failed: true,
                        rate_limited_until_ms: active_rate_limit,
                    },
                );
                HealthProbeApplyOutcome {
                    applied: true,
                    recovered: false,
                    should_refresh_status: false,
                }
            }
        }
    }

    /// Updates only `self.latency_ms` from a background in-channel `GET /healthz`
    /// probe when connected and both `connection_epoch` and
    /// `session_scope_generation` match. Never modifies channels, messages,
    /// `last_ping_ms`, voice state, or auth state.
    pub fn apply_in_channel_latency(&mut self, epoch: u64, scope_gen: u64, rtt_ms: u64) -> bool {
        if !self.is_connected
            || self.connection_epoch != epoch
            || self.session_scope_generation != scope_gen
        {
            return false;
        }
        self.latency_ms = Some(rtt_ms);
        true
    }

    /// Applies a pre-connect server probe result if `generation` still matches
    /// the latest generation for `base_url`. Never touches voice, auth, tokens,
    /// or bookmarks.
    pub fn apply_server_probe_result(
        &mut self,
        base_url: &str,
        generation: u64,
        result: Result<(PublicStatusResponse, u64), ApiError>,
    ) -> bool {
        let now_ms = now_epoch_ms().max(0) as u64;
        self.apply_server_probe_result_with_retry_info(
            base_url,
            generation,
            result.map_err(|error| ServerProbeError {
                error,
                retry_after_secs: None,
            }),
            now_ms,
        )
    }

    /// Same as [`Self::apply_server_probe_result`], honoring optional HTTP `429`
    /// `Retry-After` backoff relative to `now_ms`.
    pub fn apply_server_probe_result_with_retry_info(
        &mut self,
        base_url: &str,
        generation: u64,
        result: Result<(PublicStatusResponse, u64), ServerProbeError>,
        now_ms: u64,
    ) -> bool {
        if generation == 0 {
            return false;
        }
        let Ok(key) = normalize_probe_url(base_url) else {
            return false;
        };
        if self.server_probe_generations.get(&key).copied() != Some(generation) {
            return false;
        }
        self.server_probe_pending_recovery.remove(&key);
        match result {
            Ok((status, rtt_ms)) => {
                self.server_probes.insert(
                    key.clone(),
                    ServerProbeSnapshot {
                        rtt_ms: Some(rtt_ms),
                        active_users: status.active_users,
                        max_users: status.max_users,
                        failed: false,
                        rate_limited_until_ms: None,
                    },
                );
                self.last_ping_ms.insert(key, rtt_ms);
            }
            Err(probe_err) => {
                let rate_limited_until_ms = match probe_err.error {
                    ApiError::Http { status: 429, .. } => {
                        let secs = probe_err
                            .retry_after_secs
                            .unwrap_or(DEFAULT_SERVER_PROBE_BACKOFF_SECS)
                            .max(1);
                        Some(now_ms.saturating_add(secs.saturating_mul(1000)))
                    }
                    _ => None,
                };
                self.server_probes.insert(
                    key,
                    ServerProbeSnapshot {
                        rtt_ms: None,
                        active_users: None,
                        max_users: None,
                        failed: true,
                        rate_limited_until_ms,
                    },
                );
            }
        }
        true
    }

    /// Commits a completed control-plane connection fetched outside the session lock.
    pub fn apply_connected(
        &mut self,
        client: MumboApiClient,
        bookmark: ServerBookmark,
        info: ServerInfo,
        channels: Vec<Channel>,
        presence: Vec<PresenceParticipant>,
        elapsed_ms: u64,
    ) -> Result<(), SessionError> {
        let connect_gen = self.begin_connect_attempt();
        let _ = self.apply_connected_with_pre_auth(
            connect_gen,
            client,
            bookmark,
            info,
            channels,
            presence,
            elapsed_ms,
            None,
        )?;
        Ok(())
    }

    /// Commits a completed control-plane connection and optional [`PreConnectAuthResult`]
    /// atomically only when `connect_gen` is still current. Stale results return `Ok(false)`
    /// without mutating credentials, active server context, or identity summaries.
    #[allow(clippy::too_many_arguments)]
    pub fn apply_connected_with_pre_auth(
        &mut self,
        connect_gen: u64,
        client: MumboApiClient,
        bookmark: ServerBookmark,
        info: ServerInfo,
        channels: Vec<Channel>,
        presence: Vec<PresenceParticipant>,
        elapsed_ms: u64,
        pre_auth: Option<PreConnectAuthResult>,
    ) -> Result<bool, SessionError> {
        if !self.is_connect_attempt_current(connect_gen) {
            return Ok(false);
        }
        let root_id = info.root_channel_id.clone();
        let server_name = info.name.clone();

        self.invalidate_switch_for_teardown();
        self.reset_audio_mix_room_state();
        self.voice.reset_audio_mix();
        self.voice.disconnect()?;
        self.connection_epoch = self.connection_epoch.wrapping_add(1);
        self.session_scope_generation = self.session_scope_generation.wrapping_add(1);
        self.auth_generation = self.auth_generation.wrapping_add(1);
        self.direct_message_requires_account = false;
        self.event_sequence_applied = 0;
        self.clear_read_receipt_state();
        self.clear_direct_and_mention_state();
        self.record_recent_bookmark(bookmark.clone());
        self.last_ping_ms
            .insert(bookmark.base_url.clone(), elapsed_ms);
        self.api_client = Some(client);
        let next_server_key = normalize_server_key(&bookmark.base_url);
        if self.server_key() != next_server_key {
            self.remote_user_effects.clear();
        }
        self.active_bookmark = Some(bookmark);
        self.user_audio_settings = self
            .persisted_user_audio_by_server
            .get(&next_server_key)
            .cloned()
            .unwrap_or_default();

        let mut warning_toast: Option<String> = None;
        if let Some(auth) = pre_auth {
            let canonical = auth.canonical_server_url.clone();
            match auth.password_action {
                PreConnectPasswordAction::Save { username, password } => {
                    if let Err(err) =
                        self.save_remembered_account_password(&canonical, &username, &password)
                    {
                        warning_toast = Some(credential_save_failure_notice(&err));
                    }
                }
                PreConnectPasswordAction::DeleteIfUnreferenced { username } => {
                    let _ = self.delete_account_password_if_unreferenced(
                        &canonical,
                        Some(&username),
                        None,
                    );
                }
                PreConnectPasswordAction::None => {}
            }

            if let Some(ref stored) = auth.session_to_save {
                let (has_stored, is_locked) = match self.credential_store.save_auth_session(stored)
                {
                    Ok(()) => (true, false),
                    Err(err) => {
                        warning_toast = Some(credential_save_failure_notice(&err));
                        (false, err.is_transient_lock())
                    }
                };
                let summary = stored.redacted_summary(has_stored, is_locked);
                self.resolved_identity_cache.store(summary.clone());
                if has_stored {
                    self.hydrated_identities
                        .insert(canonical.clone(), summary.clone());
                    self.hydrated_locked_urls.remove(&canonical);
                }
                self.active_auth_summary = Some(summary);
            } else if auth.is_credential_store_locked {
                if let Some(summary) = auth.summary.or_else(|| {
                    self.resolved_identity_cache
                        .get(&canonical)
                        .map(|s| s.with_locked(true))
                }) {
                    self.resolved_identity_cache.store(summary.clone());
                    self.hydrated_locked_urls.insert(canonical);
                    self.active_auth_summary = Some(summary);
                } else {
                    self.resolve_stored_auth_for_active_server();
                }
            } else if let Some(summary) = auth.summary {
                self.resolved_identity_cache.store(summary.clone());
                self.hydrated_identities
                    .insert(canonical.clone(), summary.clone());
                self.hydrated_locked_urls.remove(&canonical);
                self.active_auth_summary = Some(summary);
            } else {
                self.active_auth_summary = None;
            }
            if warning_toast.is_none() {
                warning_toast = auth.persistence_warning;
            }
        } else {
            self.resolve_stored_auth_for_active_server();
        }

        self.server_info = Some(info);
        self.presence = filter_hidden_mixer_presence(presence);
        self.latency_ms = Some(elapsed_ms);
        self.last_join_timing = JoinTimingDiagnostics {
            server_connect_ms: Some(elapsed_ms),
            ..JoinTimingDiagnostics::default()
        };
        self.switch_started_at = None;
        self.is_connected = true;
        self.messages_by_channel.clear();
        self.pending_attachments.clear();
        self.attachment_metadata.clear();
        self.channel_move_permissions.clear();
        self.participant_avatar_urls.clear();
        self.apply_channels(channels);
        self.selected_channel_id = Some(root_id.clone());
        self.append_system_message(&root_id, format!("Connected to {server_name}"));
        if let Some(warn) = warning_toast {
            self.push_toast("Session saved in memory only", warn, ToastSeverity::Warning);
        } else {
            self.push_toast(
                "Connected",
                format!("Connected to {server_name} ({elapsed_ms} ms)."),
                ToastSeverity::Success,
            );
        }
        Ok(true)
    }

    /// Commits refreshed channels fetched outside the session lock without
    /// cancelling or blocking any active channel switch.
    pub fn apply_refreshed_channels(&mut self, channels: Vec<Channel>) {
        self.apply_channels(channels);
    }

    /// Commits refreshed presence fetched outside the session lock without
    /// cancelling or blocking any active channel switch.
    pub fn apply_refreshed_presence(&mut self, presence: Vec<PresenceParticipant>) {
        self.presence = filter_hidden_mixer_presence(presence);
    }

    /// Commits refreshed presence only when it differs from the current list.
    /// Returns `true` when state changed.
    pub fn apply_refreshed_presence_if_changed(
        &mut self,
        presence: Vec<PresenceParticipant>,
    ) -> bool {
        let filtered = filter_hidden_mixer_presence(presence);
        if self.presence == filtered {
            return false;
        }
        self.presence = filtered;
        true
    }

    /// Updates the non-blocking background refresh indicator.
    pub fn set_refreshing(&mut self, refreshing: bool) {
        self.is_refreshing = refreshing;
    }

    /// Returns whether a background channel/presence refresh is in flight.
    pub fn is_refreshing(&self) -> bool {
        self.is_refreshing
    }

    /// Returns the monotonic latest-wins channel switch generation counter.
    pub fn switch_generation(&self) -> u64 {
        self.switch_generation
    }

    /// Returns the current strictly redacted channel switch status.
    pub fn switch_status(&self) -> &ChannelSwitchStatus {
        &self.switch_status
    }

    /// Captures the current generation-scoped guard for deferred post-join refreshes.
    pub fn deferred_post_join_scope(&self) -> DeferredPostJoinScope {
        DeferredPostJoinScope {
            switch_generation: self.switch_generation,
            connection_epoch: self.connection_epoch,
            session_scope_generation: self.session_scope_generation,
        }
    }

    /// Returns whether `generation` matches the currently active in-flight switch.
    pub fn is_switch_generation_current(&self, generation: u64) -> bool {
        generation != 0
            && generation == self.switch_generation
            && self.switch_status.phase.is_in_flight()
    }

    /// Begins or supersedes a warm channel switch transition (latest-wins).
    ///
    /// Immediately moves `switch_status` into `RequestingToken` (`progress: 0.15`)
    /// so the UI can show 0ms optimistic feedback before token fetch begins.
    pub fn begin_channel_switch(&mut self, channel_id: &str) -> u64 {
        // Cancel any pending debounced audio-mix preference pushes / ACK polls
        // from the old room immediately so stale room updates never leak across
        // a channel switch.
        self.audio_mix_pending_push = None;
        self.audio_mix_pending_delete = false;
        self.audio_mix_next_ack_poll_ms = None;
        let (target_name, target_room_name) = self
            .channels
            .iter()
            .find(|c| c.id == channel_id)
            .map(|c| (Some(c.name.clone()), c.room_name.clone()))
            .unwrap_or_else(|| (None, String::new()));
        let server_url = self
            .server_info
            .as_ref()
            .map(|s| s.livekit_url.as_str())
            .unwrap_or("");
        let same_server = self.voice.active_channel_id().is_some()
            && matches!(
                self.voice.connection_state(),
                VoiceConnectionState::Connected { .. }
            )
            && self
                .active_voice_url
                .as_deref()
                .is_some_and(|cur| is_same_server_origin(cur, server_url));
        let target_room_opt =
            (!target_room_name.trim().is_empty()).then_some(target_room_name.clone());
        if self.switch_status.phase == ChannelSwitchPhase::RequestingToken
            && self.switch_status.target_channel_id.as_deref() == Some(channel_id)
            && self.switch_status.target_room_name == target_room_opt
            && self.switch_status.warm_audio_retained == same_server
            && self.switch_status.same_server == same_server
            && self.switch_status.error.is_none()
            && quantized_switch_progress_pct(self.switch_status.progress)
                == quantized_switch_progress_pct(SWITCH_PROGRESS_REQUESTED)
        {
            return self.switch_generation;
        }
        let transport_gen =
            self.voice
                .begin_channel_switch(channel_id, &target_room_name, server_url);
        let gen = self.switch_generation.saturating_add(1).max(1);
        self.switch_generation = gen;
        self.active_switch_transport_gen = transport_gen;
        self.switch_target_channel_name = target_name;
        self.switch_started_at = Some(Instant::now());
        self.last_join_timing = JoinTimingDiagnostics {
            server_connect_ms: self.last_join_timing.server_connect_ms,
            ..JoinTimingDiagnostics::default()
        };
        self.switch_status = ChannelSwitchStatus {
            phase: ChannelSwitchPhase::RequestingToken,
            switch_generation: gen,
            progress: SWITCH_PROGRESS_REQUESTED,
            target_channel_id: Some(channel_id.to_string()),
            target_room_name: target_room_opt,
            warm_audio_retained: same_server,
            same_server,
            error: None,
            updated_at_ms: current_unix_ms(),
        };
        gen
    }

    /// Cancels an active switch or dismisses a failed switch banner.
    ///
    /// Passing `generation == 0` cancels/dismisses the current switch state.
    /// Stale generations are safe no-ops returning `false`.
    pub fn cancel_channel_switch(&mut self, generation: u64) -> bool {
        if generation != 0 && generation != self.switch_generation {
            return false;
        }
        let has_state = self.switch_status.phase != ChannelSwitchPhase::Idle
            || self.switch_status.target_channel_id.is_some()
            || self.switch_status.error.is_some();
        if !has_state {
            return false;
        }
        let _ = self
            .voice
            .cancel_channel_switch(self.active_switch_transport_gen);
        self.switch_generation = self.switch_generation.saturating_add(1).max(1);
        self.active_switch_transport_gen = 0;
        self.switch_target_channel_name = None;
        self.switch_status = ChannelSwitchStatus {
            switch_generation: self.switch_generation,
            updated_at_ms: current_unix_ms(),
            ..ChannelSwitchStatus::default()
        };
        true
    }

    /// Marks the active switch matching `generation` as failed with a strictly
    /// redacted error message. Stale generations are silently discarded.
    pub fn fail_channel_switch(&mut self, generation: u64, reason: &str) -> bool {
        if !self.is_switch_generation_current(generation) {
            return false;
        }
        let sanitized = sanitize_switch_error(reason);
        let _ = self
            .voice
            .fail_channel_switch(self.active_switch_transport_gen, &sanitized);
        self.active_switch_transport_gen = 0;
        self.switch_status.phase = ChannelSwitchPhase::Failed;
        self.switch_status.warm_audio_retained = false;
        self.switch_status.error = Some(sanitized);
        self.switch_status.updated_at_ms = current_unix_ms();
        true
    }

    fn clear_active_join_token(&mut self) {
        let had_identity = self.active_join_token_identity.take().is_some();
        self.active_join_token_expires_at_ms = None;
        self.active_join_token_refresh_in_flight = false;
        self.active_join_token_refresh_failures = 0;
        self.active_join_token_refresh_retry_after_ms = None;
        if let Some(mut tok) = self.active_join_token.take() {
            mumbo_voice::zeroize_string(&mut tok);
            self.session_scope_generation = self.session_scope_generation.wrapping_add(1);
        } else if had_identity {
            self.session_scope_generation = self.session_scope_generation.wrapping_add(1);
        }
    }

    fn invalidate_switch_for_teardown(&mut self) {
        self.switch_generation = self.switch_generation.saturating_add(1).max(1);
        let _ = self.voice.cancel_channel_switch(0);
        self.active_switch_transport_gen = 0;
        self.switch_target_channel_name = None;
        self.active_voice_url = None;
        self.clear_active_join_token();
        self.switch_status = ChannelSwitchStatus {
            switch_generation: self.switch_generation,
            updated_at_ms: current_unix_ms(),
            ..ChannelSwitchStatus::default()
        };
    }

    fn display_name_for_channel(&self, channel_id: &str) -> String {
        if let Some(ch) = self.channels.iter().find(|c| c.id == channel_id) {
            let trimmed = ch.name.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
        if let Some(name) = self
            .switch_target_channel_name
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return name.to_string();
        }
        channel_id.to_string()
    }

    /// Applies an incremental event received from `GET /api/v1/events` SSE.
    ///
    /// Returns `true` when session state changed, or `false` when the caller
    /// should trigger a full REST resync (e.g. on [`DecodedSseEvent::Lag`]).
    pub fn apply_sse_event(&mut self, event: &DecodedSseEvent) -> bool {
        match event {
            DecodedSseEvent::ChannelCreated {
                channel,
                capabilities,
                node_routing,
            }
            | DecodedSseEvent::ChannelUpdated {
                channel,
                capabilities,
                node_routing,
            } => {
                if let Some(existing) = self.channels.iter_mut().find(|c| c.id == channel.id) {
                    *existing = channel.clone();
                } else {
                    self.channels.push(channel.clone());
                }
                self.channel_capabilities
                    .insert(channel.id.clone(), capabilities.clone());
                self.channel_node_routing
                    .insert(channel.id.clone(), node_routing.clone());
                self.rebuild_filtered_tree();
                true
            }
            DecodedSseEvent::ChannelDeleted { channel_id } => {
                if self.voice.active_channel_id() == Some(channel_id.as_str()) {
                    self.stop_live_media_and_wipe_whip();
                    self.active_node_routing = JoinTokenNodeRouting::default();
                    let _ = self.stop_loopback();
                    self.force_stop_local_mic_preview();
                    let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
                    self.invalidate_switch_for_teardown();
                    self.reset_audio_mix_room_state();
                    self.voice.reset_audio_mix();
                    let _ = self.voice.disconnect();
                } else if self.switch_status.phase.is_in_flight()
                    && self.switch_status.target_channel_id.as_deref() == Some(channel_id.as_str())
                {
                    let _ = self.cancel_channel_switch(0);
                }
                if self.selected_channel_id.as_deref() == Some(channel_id.as_str()) {
                    self.selected_channel_id =
                        self.server_info.as_ref().map(|s| s.root_channel_id.clone());
                }
                self.channels.retain(|c| c.id != *channel_id);
                self.channel_capabilities.remove(channel_id);
                self.channel_node_routing.remove(channel_id);
                self.live_streams_by_channel.remove(channel_id);
                self.live_config_by_channel.remove(channel_id);
                self.typing_tracker.clear_channel(channel_id);
                self.presence.retain(|p| p.channel_id != *channel_id);
                self.rebuild_filtered_tree();
                true
            }
            DecodedSseEvent::PresenceUpdated {
                channel_id,
                identity,
                action,
                participants,
                ..
            } => {
                // `server/internal/presence/tracker.go` emits the full global
                // presence list on every change, so replacing avoids stale ghosts.
                if let (Some(ch), Some(id), Some(act)) = (
                    channel_id.as_deref(),
                    identity.as_deref(),
                    action.as_deref(),
                ) {
                    if !is_hidden_mixer_participant(id, DEFAULT_MIXER_IDENTITY) {
                        let display = participants
                            .iter()
                            .find(|p| p.identity == id)
                            .or_else(|| self.presence.iter().find(|p| p.identity == id))
                            .map(|p| p.display_name.clone())
                            .unwrap_or_else(|| id.to_string());
                        match act {
                            "join" => self.append_system_message(ch, format!("{display} joined")),
                            "leave" => self.append_system_message(ch, format!("{display} left")),
                            _ => {}
                        }
                    }
                }
                self.presence = filter_hidden_mixer_presence(participants.clone());
                self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
                true
            }
            DecodedSseEvent::MessageCreated {
                channel_id,
                message,
                ..
            } => {
                // Fail-closed: never allow direct messages into channel timeline via public event.
                if message.scope == crate::attachments::MessageScope::Direct
                    || message
                        .recipient_identity
                        .as_deref()
                        .is_some_and(|r| !r.trim().is_empty())
                {
                    return false;
                }
                let mut core_msg = message.to_core_chat_message();
                if core_msg
                    .channel_id
                    .as_deref()
                    .is_none_or(|c| c.trim().is_empty())
                {
                    core_msg.channel_id = Some(channel_id.clone());
                }
                let local_id = self.local_identity().unwrap_or("").to_string();
                let cleared_typing = self.typing_tracker.clear_on_message(&core_msg, &local_id);
                let changed = self.upsert_server_message(channel_id, message, true);
                if changed {
                    self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
                }
                changed || cleared_typing
            }
            DecodedSseEvent::MessageUpdated {
                channel_id,
                message,
                ..
            }
            | DecodedSseEvent::MessageDeleted {
                channel_id,
                message,
                ..
            } => {
                // Fail-closed timeline isolation: direct messages never enter public channels.
                if message.scope == crate::attachments::MessageScope::Direct
                    || message
                        .recipient_identity
                        .as_deref()
                        .is_some_and(|r| !r.trim().is_empty())
                {
                    return false;
                }
                let changed = self.upsert_server_message(channel_id, message, false);
                if changed {
                    self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
                }
                changed
            }
            DecodedSseEvent::DirectMessageCreated { event } => {
                // Fail-closed bidirectional participant isolation with zero logging.
                let Some(local_id) = self.local_identity().map(str::to_string) else {
                    return false;
                };
                if event.message.scope != MessageScope::Direct {
                    return false;
                }
                let sender = event.message.sender_identity.trim();
                let Some(recipient) = event
                    .message
                    .recipient_identity
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    return false;
                };
                if sender.is_empty() || (sender != local_id && recipient != local_id) {
                    return false;
                }
                let peer_id = if sender == local_id {
                    recipient
                } else {
                    sender
                };
                let cleared_typing = self
                    .typing_tracker
                    .clear_on_message(&event.message, &local_id);
                let dto = MessageDto::from_core_chat_message(&event.message);
                let changed = self.upsert_direct_message(peer_id, &dto, true);
                if changed {
                    self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
                }
                changed || cleared_typing
            }
            DecodedSseEvent::DirectMessageUpdated { event }
            | DecodedSseEvent::DirectMessageDeleted { event } => {
                // Fail-closed bidirectional participant isolation with zero logging.
                let Some(local_id) = self.local_identity().map(str::to_string) else {
                    return false;
                };
                if event.message.scope != MessageScope::Direct {
                    return false;
                }
                let sender = event.message.sender_identity.trim();
                let Some(recipient) = event
                    .message
                    .recipient_identity
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    return false;
                };
                if sender.is_empty() || (sender != local_id && recipient != local_id) {
                    return false;
                }
                let peer_id = if sender == local_id {
                    recipient
                } else {
                    sender
                };
                let mut dto = MessageDto::from_core_chat_message(&event.message);
                dto.mention_all = false;
                let changed = self.upsert_direct_message(peer_id, &dto, false);
                if changed {
                    self.event_sequence_applied = self.event_sequence_applied.wrapping_add(1);
                }
                changed
            }
            DecodedSseEvent::MessageReactionsUpdated { reaction, .. } => {
                self.apply_reaction_sse_event(reaction)
            }
            DecodedSseEvent::TypingUpdated { event } => {
                self.apply_typing_event_at(event, now_epoch_ms())
            }
            DecodedSseEvent::ReadCursorUpdated { event } => {
                let payload = &event.read_cursor;
                let msg_id = payload.last_read_message_id.trim();
                let reader = payload.identity.trim();
                if msg_id.is_empty() || reader.is_empty() {
                    return false;
                }
                let Some(scope) = ReadCursorScope::parse(&payload.scope) else {
                    return false;
                };
                match scope {
                    ReadCursorScope::Channel => {
                        let Some(ch) = payload
                            .channel_id
                            .as_deref()
                            .or(event.channel_id.as_deref())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                        else {
                            return false;
                        };
                        let is_self = self.local_identity() == Some(reader);
                        let list = self.channel_read_cursors.entry(ch.to_string()).or_default();
                        let mut changed = false;
                        if let Some(existing) =
                            list.iter_mut().find(|c| c.identity.trim() == reader)
                        {
                            if read_cursor_should_advance(
                                Some(&existing.last_read_message_id),
                                existing.last_read_seq,
                                msg_id,
                                payload.last_read_seq,
                            ) {
                                existing.last_read_message_id = msg_id.to_string();
                                existing.last_read_seq = payload.last_read_seq;
                                if !payload.updated_at.trim().is_empty() {
                                    existing.updated_at = payload.updated_at.clone();
                                }
                                let _ = merge_reader_profile_metadata(
                                    &mut existing.display_name,
                                    &mut existing.has_avatar,
                                    &mut existing.avatar_etag,
                                    payload.display_name.as_deref(),
                                    payload.has_avatar,
                                    payload.avatar_etag.as_deref(),
                                );
                                changed = true;
                            } else if read_cursor_is_same_position(
                                &existing.last_read_message_id,
                                existing.last_read_seq,
                                msg_id,
                                payload.last_read_seq,
                            ) {
                                changed = merge_reader_profile_metadata(
                                    &mut existing.display_name,
                                    &mut existing.has_avatar,
                                    &mut existing.avatar_etag,
                                    payload.display_name.as_deref(),
                                    payload.has_avatar,
                                    payload.avatar_etag.as_deref(),
                                );
                            }
                        } else {
                            let mut entry = ReadCursor {
                                identity: reader.to_string(),
                                channel_id: ch.to_string(),
                                last_read_message_id: msg_id.to_string(),
                                last_read_seq: payload.last_read_seq,
                                unread_count: 0,
                                updated_at: payload.updated_at.clone(),
                                display_name: None,
                                has_avatar: None,
                                avatar_etag: None,
                            };
                            let _ = merge_reader_profile_metadata(
                                &mut entry.display_name,
                                &mut entry.has_avatar,
                                &mut entry.avatar_etag,
                                payload.display_name.as_deref(),
                                payload.has_avatar,
                                payload.avatar_etag.as_deref(),
                            );
                            list.push(entry);
                            changed = true;
                        }
                        if is_self {
                            self.record_reported_channel_read_cursor(
                                ch,
                                msg_id,
                                payload.last_read_seq,
                            );
                        }
                        if changed {
                            self.event_sequence_applied =
                                self.event_sequence_applied.wrapping_add(1);
                        }
                        changed
                    }
                    ReadCursorScope::Direct => {
                        // Fail-closed DM privacy isolation: require local identity to match
                        // either `identity` or `peer_identity`. Third-party DM cursors are
                        // silently dropped without storage or logging.
                        let Some(local_id) = self.local_identity().map(str::to_string) else {
                            return false;
                        };
                        let peer_field = payload
                            .peer_identity
                            .as_deref()
                            .map(str::trim)
                            .filter(|s| !s.is_empty());
                        let is_self_cursor = reader == local_id;
                        let is_peer_cursor = peer_field == Some(local_id.as_str());
                        if !is_self_cursor && !is_peer_cursor {
                            return false;
                        }
                        let changed = if is_self_cursor {
                            let Some(peer_key) = peer_field else {
                                return false;
                            };
                            let existing_unread = self
                                .direct_self_cursors
                                .get(peer_key)
                                .map(|c| c.unread_count)
                                .unwrap_or(0);
                            let sc = DirectReadCursor {
                                identity: local_id,
                                peer_identity: peer_key.to_string(),
                                last_read_message_id: msg_id.to_string(),
                                last_read_seq: payload.last_read_seq,
                                unread_count: existing_unread,
                                updated_at: Some(payload.updated_at.clone()),
                            };
                            self.apply_direct_cursors_inner(peer_key, Some(&sc), None)
                        } else {
                            // Peer receipt intentionally omits `unread_count`.
                            let pc = PeerReadReceipt {
                                identity: reader.to_string(),
                                last_read_message_id: msg_id.to_string(),
                                last_read_seq: payload.last_read_seq,
                                updated_at: Some(payload.updated_at.clone()),
                                display_name: payload.display_name.clone(),
                                has_avatar: payload.has_avatar,
                                avatar_etag: payload.avatar_etag.clone(),
                            };
                            self.apply_direct_cursors_inner(reader, None, Some(&pc))
                        };
                        if changed {
                            self.event_sequence_applied =
                                self.event_sequence_applied.wrapping_add(1);
                        }
                        changed
                    }
                }
            }
            DecodedSseEvent::LiveStreamStarted { live_stream }
            | DecodedSseEvent::LiveStreamUpdated { live_stream } => {
                let channel_id = live_stream.channel_id.clone();
                let list = self
                    .live_streams_by_channel
                    .entry(channel_id.clone())
                    .or_default();
                if let Some(existing) = list
                    .iter_mut()
                    .find(|s| s.stream_id == live_stream.stream_id)
                {
                    *existing = live_stream.clone();
                } else {
                    list.push(live_stream.clone());
                }
                let active_count = list.iter().filter(|s| s.status.is_active()).count();
                if let Some(cfg) = self.live_config_by_channel.get_mut(&channel_id) {
                    cfg.active_count = active_count;
                }
                // Respect explicit opt-in auto-watch (default false).
                if self.auto_watch_live
                    && self.voice.active_channel_id() == Some(channel_id.as_str())
                    && live_stream.has_video
                {
                    let max_streams = self
                        .live_config_by_channel
                        .get(&channel_id)
                        .map(|c| c.max_concurrent_streams)
                        .unwrap_or(MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS);
                    if self.subscribed_stream_ids.len() < max_streams {
                        if let Some(track_sid) = live_stream.track_sid.as_deref() {
                            if !self.subscribed_stream_ids.iter().any(|s| s == track_sid)
                                && self
                                    .voice
                                    .set_video_track_subscribed(track_sid, true)
                                    .is_ok()
                            {
                                self.subscribed_stream_ids.push(track_sid.to_string());
                                if self.watched_stream_id.is_none() {
                                    self.watched_stream_id = Some(track_sid.to_string());
                                }
                            }
                        }
                    }
                }
                true
            }
            DecodedSseEvent::LiveStreamEnded { live_stream } => {
                let channel_id = live_stream.channel_id.clone();
                if let Some(list) = self.live_streams_by_channel.get_mut(&channel_id) {
                    list.retain(|s| s.stream_id != live_stream.stream_id);
                    let active_count = list.iter().filter(|s| s.status.is_active()).count();
                    if let Some(cfg) = self.live_config_by_channel.get_mut(&channel_id) {
                        cfg.active_count = active_count;
                    }
                }
                let removed_ids: Vec<String> = [
                    Some(live_stream.stream_id.clone()),
                    live_stream.track_sid.clone(),
                ]
                .into_iter()
                .flatten()
                .collect();
                for id in &removed_ids {
                    if self.subscribed_stream_ids.iter().any(|s| s == id) {
                        let _ = self.voice.set_video_track_subscribed(id, false);
                        self.subscribed_stream_ids.retain(|s| s != id);
                    }
                }
                if self
                    .watched_stream_id
                    .as_deref()
                    .is_some_and(|w| removed_ids.iter().any(|r| r == w))
                {
                    self.watched_stream_id = self.subscribed_stream_ids.first().cloned();
                }
                true
            }
            DecodedSseEvent::Lag { .. } => false,
        }
    }

    /// Synchronizes asynchronous participant/connection changes from the active
    /// [`VoiceTransport`] (such as `LiveKitVoiceAdapter` room events).
    pub fn sync_voice_state(&mut self) {
        self.voice.sync_from_backend();
        let voice_disconnected = matches!(
            self.voice.connection_state(),
            VoiceConnectionState::Disconnected | VoiceConnectionState::Failed { .. }
        );
        if voice_disconnected
            && (self.audio_mix_room_active
                || self.audio_mix_is_e2ee_channel
                || self.audio_mix_server_supported_for_room
                || self.audio_mix_pending_push.is_some()
                || self.audio_mix_pending_delete
                || self.audio_mix_network_in_flight
                || self.audio_mix_next_ack_poll_ms.is_some()
                || !self.audio_mix_pending_splits.is_empty()
                || !self.audio_mix_failed_speakers.is_empty()
                || !self.audio_mix_known_remote_participants.is_empty()
                || !self.audio_mix_pending_server_revisions.is_empty()
                || self.audio_mix_mode_switch_in_flight
                || !self.audio_mix_mixer_healthy
                || self.voice.audio_mix_status() != AudioMixStatus::default())
        {
            self.reset_audio_mix_room_state();
            self.voice.reset_audio_mix();
        }
        self.tick_audio_mix();
        let has_active_live = self.ephemeral_whip_session.is_some()
            || self.watched_stream_id.is_some()
            || !self.subscribed_stream_ids.is_empty()
            || self.voice.live_tracks_snapshot().local_screen_share.enabled;
        if has_active_live && voice_disconnected {
            self.stop_live_media_and_wipe_whip();
        }
        if self.switch_status.phase.is_in_flight() && self.active_switch_transport_gen != 0 {
            let transport_status = self.voice.channel_switch_status();
            if transport_status.switch_generation == self.active_switch_transport_gen
                && transport_status.phase.is_in_flight()
            {
                let next_pct = quantized_switch_progress_pct(transport_status.progress);
                let prev_pct = quantized_switch_progress_pct(self.switch_status.progress);
                if self.switch_status.phase != transport_status.phase
                    || prev_pct != next_pct
                    || self.switch_status.warm_audio_retained
                        != transport_status.warm_audio_retained
                    || self.switch_status.same_server != transport_status.same_server
                {
                    self.switch_status.phase = transport_status.phase;
                    self.switch_status.progress = transport_status.progress;
                    self.switch_status.warm_audio_retained = transport_status.warm_audio_retained;
                    self.switch_status.same_server = transport_status.same_server;
                    self.switch_status.updated_at_ms = transport_status.updated_at_ms;
                }
            }
        }
    }

    /// Applies a sanitized `GET /api/v1/channels/{id}/live` response.
    /// Returns `true` when the channel's live config or stream list changed.
    pub fn apply_channel_live_response(&mut self, resp: ChannelLiveResponse) -> bool {
        let cfg = ChannelLiveConfig {
            e2ee_enabled: resp.e2ee_enabled,
            whip_available: resp.whip_available && !resp.e2ee_enabled,
            max_concurrent_streams: resp.max_concurrent_streams.max(1),
            active_count: resp.active_count,
            voice_node_id: resp.voice_node_id,
            stream_node_id: resp.stream_node_id,
            stream_node_region: resp.stream_node_region,
            stream_split: resp.stream_split,
        };
        let cfg_same = self.live_config_by_channel.get(&resp.channel_id) == Some(&cfg);
        let streams_same =
            self.live_streams_by_channel.get(&resp.channel_id) == Some(&resp.streams);
        if cfg_same && streams_same {
            return false;
        }
        self.live_config_by_channel
            .insert(resp.channel_id.clone(), cfg);
        self.live_streams_by_channel
            .insert(resp.channel_id, resp.streams);
        true
    }

    /// Stores a newly minted one-time WHIP session strictly in memory.
    /// Any previous session is wiped before replacement.
    pub fn set_ephemeral_whip_session(
        &mut self,
        resp: CreateWhipIngressResponse,
        preset: LiveStreamPreset,
    ) {
        let _ = self.wipe_ephemeral_whip_session();
        self.live_error = None;
        self.ephemeral_whip_session = Some(EphemeralWhipSession::from_response(resp, preset));
    }

    /// Accesses the active ephemeral WHIP session strictly for rendering the
    /// open `GoLiveDialog`. Callers must never persist, log, or send these
    /// strings to telemetry/MCP.
    pub fn ephemeral_whip_session(&self) -> Option<&EphemeralWhipSession> {
        self.ephemeral_whip_session.as_ref()
    }

    /// Marks the active one-time WHIP stream key as copied by the user.
    pub fn mark_whip_key_copied(&mut self) {
        if let Some(session) = self.ephemeral_whip_session.as_mut() {
            session.key_copied = true;
        }
    }

    /// Volatile-zeroizes and drops any active `EphemeralWhipSession`.
    /// Returns `(channel_id, ingress_id, bearer_token)` if a remote
    /// `DELETE /live/whip/{ingressID}` cleanup should be issued.
    pub fn wipe_ephemeral_whip_session(&mut self) -> Option<(String, String, String)> {
        let mut session = self.ephemeral_whip_session.take()?;
        let cleanup = if !session.channel_id.is_empty() && !session.ingress_id.is_empty() {
            self.active_join_token
                .as_deref()
                .filter(|t| !t.trim().is_empty())
                .map(|tok| {
                    (
                        session.channel_id.clone(),
                        session.ingress_id.clone(),
                        tok.to_string(),
                    )
                })
        } else {
            None
        };
        session.wipe();
        cleanup
    }

    /// Stops local screen share, unsubscribes watched video tracks, disconnects
    /// any secondary split Live-Stream room, and immediately volatile-zeroizes
    /// any in-memory WHIP session.
    pub fn stop_live_media_and_wipe_whip(&mut self) {
        let _ = self.wipe_ephemeral_whip_session();
        let _ = self.voice.set_screen_share_enabled(false, None);
        let subs: Vec<String> = std::mem::take(&mut self.subscribed_stream_ids);
        for track_sid in subs {
            let _ = self.voice.set_video_track_subscribed(&track_sid, false);
        }
        let _ = self.voice.disconnect_stream_room();
        self.active_stream_role = None;
        self.split_stream_error = None;
        self.watched_stream_id = None;
        self.live_error = None;
    }

    /// Returns `true` when the active split channel requires minting a
    /// secondary stream-room token for `role` (initial connect or viewer →
    /// broadcaster upgrade).
    pub fn needs_split_stream_token(&self, role: LiveStreamTokenRole) -> bool {
        if !self.active_node_routing.stream_split {
            return false;
        }
        if !self.voice.is_stream_room_split() {
            return true;
        }
        role == LiveStreamTokenRole::Broadcaster
            && self.active_stream_role != Some(LiveStreamTokenRole::Broadcaster)
    }

    /// Handles `409 stream_not_split` cleanly by clearing split state without
    /// surfacing an error banner so single-node playback/sharing proceeds.
    pub fn handle_live_token_fallback_not_split(&mut self) {
        let _ = self.voice.disconnect_stream_room();
        self.active_node_routing.stream_split = false;
        self.active_node_routing.live_room_name = None;
        self.active_stream_role = None;
        self.split_stream_error = None;
    }

    /// Records a redacted non-destructive Node B stream-room error while
    /// keeping the primary Voice connection alive.
    pub fn set_split_stream_error(&mut self, error: Option<String>) {
        self.split_stream_error = error.map(|s| sanitize_switch_error(&s));
    }

    /// Connects the secondary Live-Stream room using a token minted from
    /// `POST /api/v1/channels/{id}/live/token`. Preserves primary Voice on failure.
    pub fn apply_live_stream_token(
        &mut self,
        mut token: LiveStreamTokenResponse,
    ) -> Result<(), SessionError> {
        let active_ch = self.voice.active_channel_id().map(str::to_string);
        if active_ch.as_deref() != Some(token.channel_id.as_str()) {
            mumbo_voice::zeroize_string(&mut token.token);
            return Ok(());
        }
        let role = token.role;
        let params = StreamRoomJoinParams {
            url: token.url,
            token: std::mem::take(&mut token.token),
            channel_id: token.channel_id,
            room_name: token.room_name.clone(),
            stream_node_id: Some(token.stream_node_id.clone()),
            stream_node_region: token.stream_node_region.clone(),
            identity: token.identity,
            display_name: token.display_name,
            role: Some(role.as_str().to_string()),
        };
        match self.voice.connect_stream_room(params) {
            Ok(()) => {
                self.active_stream_role = Some(role);
                self.split_stream_error = None;
                self.active_node_routing.stream_split = true;
                self.active_node_routing.stream_node_id = Some(token.stream_node_id);
                self.active_node_routing.stream_node_region = token.stream_node_region;
                self.active_node_routing.live_room_name = Some(token.room_name);
                Ok(())
            }
            Err(err) => {
                let redacted = sanitize_switch_error(&err.to_string());
                self.active_stream_role = Some(role);
                self.split_stream_error = Some(redacted.clone());
                Err(SessionError::Voice(match err {
                    VoiceError::InvalidToken(_) => VoiceError::InvalidToken(redacted),
                    VoiceError::NotConnected => VoiceError::NotConnected,
                    VoiceError::LimitExceeded(_) => VoiceError::LimitExceeded(redacted),
                    VoiceError::Transport(_) => VoiceError::Transport(redacted),
                }))
            }
        }
    }

    /// Synchronously fetches and connects the secondary split Live-Stream room
    /// when required. Intended for headless callers/tests; GTK4 UI spawns the
    /// HTTP call off the main thread before invoking [`Self::apply_live_stream_token`].
    pub fn connect_split_stream_if_needed(
        &mut self,
        channel_id: &str,
        role: LiveStreamTokenRole,
    ) -> Result<bool, SessionError> {
        if !self.needs_split_stream_token(role) {
            return Ok(false);
        }
        let client = self.require_client()?.clone();
        let join_token = self
            .active_join_token
            .clone()
            .ok_or(SessionError::NotConnected)?;
        match client.request_live_stream_token(channel_id, &join_token, role) {
            Ok(live_tok) => {
                self.apply_live_stream_token(live_tok)?;
                Ok(true)
            }
            Err(err) if is_stream_not_split_error(&err) => {
                self.handle_live_token_fallback_not_split();
                Ok(false)
            }
            Err(err) => {
                let redacted = map_live_api_error(&err);
                self.active_stream_role = Some(role);
                self.split_stream_error = Some(redacted);
                Err(SessionError::Api(err))
            }
        }
    }

    /// Retries connecting the secondary split Live-Stream room for the active channel.
    pub fn retry_split_stream_connection(&mut self) -> Result<bool, SessionError> {
        let Some(ch_id) = self.voice.active_channel_id().map(str::to_string) else {
            return Ok(false);
        };
        let role = self
            .active_stream_role
            .unwrap_or(LiveStreamTokenRole::Viewer);
        if !self.active_node_routing.stream_split {
            return Ok(false);
        }
        let client = self.require_client()?.clone();
        let join_token = self
            .active_join_token
            .clone()
            .ok_or(SessionError::NotConnected)?;
        match client.request_live_stream_token(&ch_id, &join_token, role) {
            Ok(live_tok) => {
                self.apply_live_stream_token(live_tok)?;
                Ok(true)
            }
            Err(err) if is_stream_not_split_error(&err) => {
                self.handle_live_token_fallback_not_split();
                Ok(false)
            }
            Err(err) => {
                let redacted = map_live_api_error(&err);
                self.split_stream_error = Some(redacted);
                Err(SessionError::Api(err))
            }
        }
    }

    /// Subscribes on-demand to a remote video track (`max = 2` concurrent).
    pub fn watch_live_stream(&mut self, track_sid: &str) -> Result<(), SessionError> {
        let trimmed = track_sid.trim();
        if trimmed.is_empty() {
            return Ok(());
        }
        self.voice.set_video_track_subscribed(trimmed, true)?;
        if !self.subscribed_stream_ids.iter().any(|s| s == trimmed) {
            self.subscribed_stream_ids.push(trimmed.to_string());
        }
        self.watched_stream_id = Some(trimmed.to_string());
        self.live_error = None;
        Ok(())
    }

    /// Unsubscribes from a remote video track, promotes any remaining watched
    /// stream, and tears down the secondary split stream room once no streams
    /// are watched and local screen sharing is inactive.
    pub fn unwatch_live_stream(&mut self, track_sid: &str) -> Result<(), SessionError> {
        let trimmed = track_sid.trim();
        if trimmed.is_empty() {
            return Ok(());
        }
        self.voice.set_video_track_subscribed(trimmed, false)?;
        self.subscribed_stream_ids.retain(|s| s != trimmed);
        if self.watched_stream_id.as_deref() == Some(trimmed) {
            self.watched_stream_id = self.subscribed_stream_ids.first().cloned();
        }
        if self.subscribed_stream_ids.is_empty()
            && !self.voice.live_tracks_snapshot().local_screen_share.enabled
        {
            let _ = self.voice.disconnect_stream_room();
            self.active_stream_role = None;
            self.split_stream_error = None;
        }
        Ok(())
    }

    /// Selects focus among already-subscribed streams without altering subscriptions.
    pub fn focus_live_stream(&mut self, track_sid: Option<String>) {
        self.watched_stream_id = track_sid;
    }

    /// Sets independent screen/WHIP audio volume (clamped to `[0.0, 1.0]` for transport).
    pub fn set_stream_audio_volume(
        &mut self,
        track_sid: Option<&str>,
        volume: f32,
    ) -> Result<(), SessionError> {
        let clamped = if volume.is_finite() {
            volume.clamp(0.0, 1.0)
        } else {
            1.0
        };
        if let Some(sid) = track_sid.map(str::trim).filter(|s| !s.is_empty()) {
            self.stream_audio_overrides.insert(sid.to_string(), clamped);
            self.voice.set_screen_audio_volume(Some(sid), clamped)?;
        } else {
            self.voice.set_screen_audio_volume(None, clamped)?;
        }
        Ok(())
    }

    /// Enables or disables local Track 1 screen share publishing.
    pub fn set_screen_share_enabled(
        &mut self,
        enabled: bool,
        preset_json: Option<&str>,
    ) -> Result<(), SessionError> {
        match self.voice.set_screen_share_enabled(enabled, preset_json) {
            Ok(()) => {
                self.live_error = None;
                Ok(())
            }
            Err(err) => {
                let redacted = sanitize_switch_error(&err.to_string());
                self.live_error = Some(redacted.clone());
                Err(SessionError::Voice(match err {
                    VoiceError::LimitExceeded(_) => VoiceError::LimitExceeded(redacted),
                    VoiceError::InvalidToken(_) => VoiceError::InvalidToken(redacted),
                    VoiceError::NotConnected => VoiceError::NotConnected,
                    VoiceError::Transport(_) => VoiceError::Transport(redacted),
                }))
            }
        }
    }

    pub fn set_auto_watch_live(&mut self, enabled: bool) {
        self.auto_watch_live = enabled;
    }

    pub fn set_live_error(&mut self, error: Option<String>) {
        self.live_error = error.map(|s| sanitize_switch_error(&s));
    }

    /// Polls the latest RGBA8888 frame for `track_sid` from the active transport.
    pub fn poll_video_frame_rgba(
        &mut self,
        track_sid: &str,
        dst: &mut Vec<u8>,
    ) -> Result<Option<VideoFrameMeta>, SessionError> {
        Ok(self.voice.poll_video_frame_rgba(track_sid, dst)?)
    }

    /// Commits a created channel and refreshed tree fetched outside the session lock.
    pub fn apply_created_channel(&mut self, created: Channel, channels: Vec<Channel>) {
        self.apply_channels(channels);
        self.selected_channel_id = Some(created.id);
        self.push_toast(
            "Channel created",
            format!("Created \"{}\".", created.name),
            ToastSeverity::Success,
        );
    }

    /// Commits an updated channel and its media node routing fetched outside the session lock.
    pub fn apply_updated_channel(
        &mut self,
        updated: Channel,
        node_routing: ChannelNodeRouting,
        channels: Vec<Channel>,
    ) {
        self.channel_node_routing
            .insert(updated.id.clone(), node_routing);
        self.apply_channels(channels);
        self.push_toast(
            "Channel updated",
            format!("Updated \"{}\".", updated.name),
            ToastSeverity::Success,
        );
    }

    /// Commits a deleted channel and refreshed tree fetched outside the session lock.
    pub fn apply_deleted_channel(
        &mut self,
        channel_id: &str,
        channels: Vec<Channel>,
    ) -> Result<(), SessionError> {
        if self.voice.active_channel_id() == Some(channel_id) {
            self.stop_live_media_and_wipe_whip();
            self.active_node_routing = JoinTokenNodeRouting::default();
            let _ = self.stop_loopback();
            self.force_stop_local_mic_preview();
            let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
            self.invalidate_switch_for_teardown();
            self.reset_audio_mix_room_state();
            self.voice.reset_audio_mix();
            self.voice.disconnect()?;
        } else if self.switch_status.phase.is_in_flight()
            && self.switch_status.target_channel_id.as_deref() == Some(channel_id)
        {
            let _ = self.cancel_channel_switch(0);
        }
        if self.selected_channel_id.as_deref() == Some(channel_id) {
            self.selected_channel_id = self.server_info.as_ref().map(|s| s.root_channel_id.clone());
        }
        self.channel_node_routing.remove(channel_id);
        self.live_streams_by_channel.remove(channel_id);
        self.live_config_by_channel.remove(channel_id);
        self.apply_channels(channels);
        self.push_toast(
            "Channel deleted",
            format!("Deleted channel {channel_id}."),
            ToastSeverity::Info,
        );
        Ok(())
    }

    /// Commits a minted LiveKit join token for a specific switch `generation`.
    ///
    /// Returns `Ok(false)` as a safe no-op if `generation` is stale or was
    /// superseded/cancelled by a newer click.
    pub fn apply_join_token_for_generation(
        &mut self,
        generation: u64,
        channel_id: &str,
        token: &mumbo_core::JoinTokenResponse,
    ) -> Result<bool, SessionError> {
        self.apply_join_token_with_routing_for_generation(
            generation,
            channel_id,
            token,
            &JoinTokenNodeRouting::default(),
        )
    }

    /// Commits a minted LiveKit join token along with optional split-node routing
    /// metadata for a specific switch `generation`.
    pub fn apply_join_token_with_routing_for_generation(
        &mut self,
        generation: u64,
        channel_id: &str,
        token: &mumbo_core::JoinTokenResponse,
        routing: &JoinTokenNodeRouting,
    ) -> Result<bool, SessionError> {
        if !self.is_switch_generation_current(generation) {
            return Ok(false);
        }
        self.stop_loopback()?;
        self.force_stop_local_mic_preview();
        if self.last_join_timing.audio_prep_ms.is_none() {
            let _ = self.prepare_audio_for_join()?;
        }

        let normalized_routing = routing.clone().normalized();
        let same_server = self.voice.active_channel_id().is_some()
            && matches!(
                self.voice.connection_state(),
                VoiceConnectionState::Connected { .. }
            )
            && self
                .active_voice_url
                .as_deref()
                .is_some_and(|cur| is_same_server_origin(cur, &token.url));
        if self.switch_status.phase != ChannelSwitchPhase::ConnectingMedia
            || quantized_switch_progress_pct(self.switch_status.progress)
                != quantized_switch_progress_pct(SWITCH_PROGRESS_CONNECTING)
            || self.switch_status.same_server != same_server
            || self.switch_status.warm_audio_retained != same_server
        {
            self.switch_status.phase = ChannelSwitchPhase::ConnectingMedia;
            self.switch_status.progress = SWITCH_PROGRESS_CONNECTING;
            self.switch_status.same_server = same_server;
            self.switch_status.warm_audio_retained = same_server;
            self.switch_status.updated_at_ms = current_unix_ms();
        }

        let prev_channel = self.voice.active_channel_id().map(str::to_string);
        self.voice.set_join_node_routing(&normalized_routing);
        let media_start = Instant::now();
        let switch_res = self
            .voice
            .switch_channel_warm(self.active_switch_transport_gen, token);
        let media_elapsed_ms = media_start.elapsed().as_millis() as u64;
        match switch_res {
            Ok(false) => Ok(false),
            Ok(true) => {
                self.stop_live_media_and_wipe_whip();
                self.active_node_routing = normalized_routing;
                let next_identity = Some(token.identity.trim())
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let token_changed = self.active_join_token.as_deref() != Some(token.token.as_str());
                let identity_changed = self.active_join_token_identity != next_identity;
                let had_token = self.active_join_token.is_some();
                self.clear_active_join_token();
                self.active_join_token = Some(token.token.clone());
                self.active_join_token_identity = next_identity;
                self.active_join_token_expires_at_ms = parse_rfc3339_millis(&token.expires_at);
                if (token_changed && !had_token) || identity_changed {
                    self.session_scope_generation = self.session_scope_generation.wrapping_add(1);
                }
                self.active_voice_url = Some(token.url.clone());
                self.configure_audio_mix_for_active_room(channel_id, token);
                self.sync_local_speaking_context();
                self.selected_channel_id = Some(channel_id.to_string());
                let transport_status = self.voice.channel_switch_status();
                let display_name = self.display_name_for_channel(channel_id);
                self.last_join_timing.media_connect_ms = self
                    .voice
                    .last_media_connect_ms()
                    .or(Some(media_elapsed_ms));
                let ready_ms = self
                    .switch_started_at
                    .map(|t| t.elapsed().as_millis() as u64);
                self.last_join_timing.time_to_enter_ms = ready_ms;
                self.last_join_timing.total_ready_ms = ready_ms;
                self.active_switch_transport_gen = 0;
                self.switch_status = ChannelSwitchStatus {
                    phase: ChannelSwitchPhase::Ready,
                    switch_generation: generation,
                    progress: 1.0,
                    target_channel_id: Some(channel_id.to_string()),
                    target_room_name: (!token.room_name.trim().is_empty())
                        .then_some(token.room_name.clone()),
                    warm_audio_retained: transport_status.warm_audio_retained,
                    same_server: transport_status.same_server,
                    error: None,
                    updated_at_ms: current_unix_ms(),
                };
                self.push_toast(
                    "Joined channel",
                    format!("Joined {display_name}."),
                    ToastSeverity::Success,
                );
                Ok(true)
            }
            Err(err) => {
                let redacted = sanitize_switch_error(&err.to_string());
                let still_connected = matches!(
                    self.voice.connection_state(),
                    VoiceConnectionState::Connected { .. }
                ) && self.voice.active_channel_id().map(str::to_string)
                    == prev_channel;
                if !still_connected {
                    self.stop_live_media_and_wipe_whip();
                    self.active_node_routing = JoinTokenNodeRouting::default();
                    self.clear_active_join_token();
                    self.active_voice_url = None;
                    self.reset_audio_mix_room_state();
                    self.voice.reset_audio_mix();
                }
                self.active_switch_transport_gen = 0;
                self.switch_status.phase = ChannelSwitchPhase::Failed;
                self.switch_status.warm_audio_retained = false;
                self.switch_status.error = Some(redacted.clone());
                self.switch_status.updated_at_ms = current_unix_ms();
                Err(SessionError::Voice(match err {
                    VoiceError::InvalidToken(_) => VoiceError::InvalidToken(redacted),
                    VoiceError::NotConnected => VoiceError::NotConnected,
                    VoiceError::LimitExceeded(_) => VoiceError::LimitExceeded(redacted),
                    VoiceError::Transport(_) => VoiceError::Transport(redacted),
                }))
            }
        }
    }

    /// Commits a minted LiveKit join token fetched outside the session lock.
    pub fn apply_join_token(
        &mut self,
        channel_id: &str,
        token: &mumbo_core::JoinTokenResponse,
    ) -> Result<(), SessionError> {
        let gen = self.begin_channel_switch(channel_id);
        let _ = self.apply_join_token_for_generation(gen, channel_id, token)?;
        Ok(())
    }

    /// Disconnects from both the voice transport and control-plane session.
    pub fn disconnect(&mut self) -> Result<(), SessionError> {
        self.stop_live_media_and_wipe_whip();
        let _ = self.stop_loopback();
        self.force_stop_local_mic_preview();
        let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
        self.invalidate_switch_for_teardown();
        self.reset_audio_mix_room_state();
        self.voice.reset_audio_mix();
        self.voice.disconnect()?;
        self.connection_epoch = self.connection_epoch.wrapping_add(1);
        self.session_scope_generation = self.session_scope_generation.wrapping_add(1);
        self.auth_generation = self.auth_generation.wrapping_add(1);
        self.connect_generation = self.connect_generation.wrapping_add(1);
        // Preserve hydrated saved identity metadata & stored credentials across Leave Server.
        if let Some(summary) = self.active_auth_summary.take() {
            if !summary.is_guest && summary.has_stored_credentials {
                if let Ok(canonical) = normalize_server_url(&summary.canonical_server_url) {
                    self.hydrated_identities.insert(canonical, summary);
                }
            }
        }
        self.direct_message_requires_account = false;
        self.event_sequence_applied = 0;
        self.clear_read_receipt_state();
        self.clear_direct_and_mention_state();
        self.typing_tracker.clear_all();
        self.api_client = None;
        self.active_bookmark = None;
        self.remote_user_effects.clear();
        self.server_info = None;
        self.server_capabilities = ServerCapabilities::default();
        self.loopback_error = None;
        self.presence.clear();
        self.latency_ms = None;
        self.last_join_timing = JoinTimingDiagnostics::default();
        self.switch_started_at = None;
        self.is_connected = false;
        self.selected_channel_id = None;
        self.channel_capabilities.clear();
        self.channel_node_routing.clear();
        self.active_node_routing = JoinTokenNodeRouting::default();
        self.active_stream_role = None;
        self.split_stream_error = None;
        self.admin_media_nodes.clear();
        self.channel_move_permissions.clear();
        self.participant_avatar_urls.clear();
        self.can_moderate_participants = false;
        self.admin_bearer_token = None;
        self.live_streams_by_channel.clear();
        self.live_config_by_channel.clear();
        self.stream_audio_overrides.clear();
        self.messages_by_channel.clear();
        self.pending_attachments.clear();
        self.attachment_metadata.clear();
        self.apply_channels(Vec::new());
        self.push_toast(
            "Disconnected",
            "Disconnected from server.",
            ToastSeverity::Info,
        );
        Ok(())
    }

    /// Refreshes the channel list from the control plane.
    pub fn refresh_channels(&mut self) -> Result<(), SessionError> {
        let client = self.require_client()?.clone();
        let (channels, capabilities) = client.list_channels_with_capabilities()?;
        self.apply_channels(channels);
        self.set_channel_capabilities(capabilities);
        Ok(())
    }

    /// Refreshes live participant presence from the control plane.
    pub fn refresh_presence(&mut self) -> Result<(), SessionError> {
        let client = self.require_client()?.clone();
        self.presence = filter_hidden_mixer_presence(client.list_presence()?);
        Ok(())
    }

    /// Creates a new channel and refreshes the local tree.
    pub fn create_channel(
        &mut self,
        request: CreateChannelRequest,
    ) -> Result<Channel, SessionError> {
        let client = self.require_client()?.clone();
        let created = client.create_channel(&request)?;
        self.refresh_channels()?;
        self.selected_channel_id = Some(created.id.clone());
        self.push_toast(
            "Channel created",
            format!("Created \"{}\".", created.name),
            ToastSeverity::Success,
        );
        Ok(created)
    }

    /// Deletes a channel, leaving voice if that channel is currently active.
    pub fn delete_channel(&mut self, channel_id: &str) -> Result<(), SessionError> {
        let client = self.require_client()?.clone();
        client.delete_channel(channel_id)?;
        if self.voice.active_channel_id() == Some(channel_id) {
            self.stop_live_media_and_wipe_whip();
            self.active_node_routing = JoinTokenNodeRouting::default();
            let _ = self.stop_loopback();
            self.force_stop_local_mic_preview();
            let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
            self.invalidate_switch_for_teardown();
            self.reset_audio_mix_room_state();
            self.voice.reset_audio_mix();
            self.voice.disconnect()?;
        } else if self.switch_status.phase.is_in_flight()
            && self.switch_status.target_channel_id.as_deref() == Some(channel_id)
        {
            let _ = self.cancel_channel_switch(0);
        }
        if self.selected_channel_id.as_deref() == Some(channel_id) {
            self.selected_channel_id = self.server_info.as_ref().map(|s| s.root_channel_id.clone());
        }
        self.channel_node_routing.remove(channel_id);
        self.live_streams_by_channel.remove(channel_id);
        self.live_config_by_channel.remove(channel_id);
        self.refresh_channels()?;
        self.push_toast(
            "Channel deleted",
            format!("Deleted channel {channel_id}."),
            ToastSeverity::Info,
        );
        Ok(())
    }

    /// Mints a LiveKit join token for `channel_id` and connects the voice transport.
    pub fn join_channel(&mut self, channel_id: &str) -> Result<(), SessionError> {
        let client = self.require_client()?.clone();
        let _ = self
            .active_bookmark
            .as_ref()
            .ok_or(SessionError::NotConnected)?;
        let (identity, display_name) = self.local_sender_identity_and_display_name();
        let auth_bearer = match self.current_auth_access_token() {
            Ok(tok) => tok,
            Err(err) => {
                if err.is_transient_lock() {
                    let scope = self.capture_auth_scope();
                    self.mark_credential_store_locked(&scope);
                }
                return Err(SessionError::Voice(VoiceError::Transport(err.to_string())));
            }
        };
        let gen = self.begin_channel_switch(channel_id);
        let _ = self.prepare_audio_for_join();
        let token_start = Instant::now();
        let (token, routing, server_timing) = match client
            .request_join_token_with_timing_and_routing(
                channel_id,
                &JoinTokenRequest {
                    identity,
                    display_name,
                    metadata: String::new(),
                    password: None,
                    passphrase: None,
                    preferred_audio_mix_mode: Some(
                        self.audio_settings.preferred_downlink_audio_mode,
                    ),
                },
                auth_bearer.as_deref(),
            ) {
            Ok(res) => res,
            Err(err) => {
                let redacted = sanitize_switch_error(&err.to_string());
                self.fail_channel_switch(gen, &redacted);
                return Err(SessionError::Api(err));
            }
        };
        let token_mint_ms = token_start.elapsed().as_millis() as u64;
        self.record_server_timing(server_timing, token_mint_ms);
        let committed =
            self.apply_join_token_with_routing_for_generation(gen, channel_id, &token, &routing)?;
        if committed {
            let ch_name = self.display_name_for_channel(channel_id);
            self.append_system_message(channel_id, format!("Joined voice ({ch_name})"));
        }
        Ok(())
    }

    pub fn leave_channel(&mut self) -> Result<(), SessionError> {
        self.stop_live_media_and_wipe_whip();
        self.active_node_routing = JoinTokenNodeRouting::default();
        let _ = self.stop_loopback();
        self.force_stop_local_mic_preview();
        let _ = self.force_release_ptt(PttReleaseReason::Disconnected);
        if let Some(ch) = self.voice.active_channel_id().map(str::to_string) {
            self.append_system_message(&ch, "Left voice");
        }
        self.invalidate_switch_for_teardown();
        self.reset_audio_mix_room_state();
        self.voice.reset_audio_mix();
        self.voice.disconnect()?;
        Ok(())
    }

    pub fn toggle_mute(&mut self) -> Result<bool, SessionError> {
        let next = !self.voice.is_muted();
        if next {
            let _ = self.force_release_ptt(PttReleaseReason::MutedOrDeafened);
        }
        self.voice.set_muted(next)?;
        // Muting stopped transmission. Resume only on the current ready
        // voice-activity session; PTT still requires another key press.
        if !next
            && !self.voice.is_muted()
            && !self.voice.is_deafened()
            && self.transmit_mode == TransmitMode::VoiceActivity
            && self.switch_status.phase == ChannelSwitchPhase::Ready
            && matches!(
                self.voice.connection_state(),
                VoiceConnectionState::Connected { .. }
            )
        {
            self.voice.set_transmitting(true)?;
            self.sync_local_speaking_context();
        }
        Ok(self.voice.is_muted())
    }

    pub fn toggle_deafen(&mut self) -> Result<bool, SessionError> {
        let next = !self.voice.is_deafened();
        if next {
            let _ = self.force_release_ptt(PttReleaseReason::MutedOrDeafened);
        }
        self.voice.set_deafened(next)?;
        Ok(self.voice.is_deafened())
    }

    pub fn set_push_to_talk_active(&mut self, active: bool) -> Result<(), SessionError> {
        if !active {
            let _ = self.force_release_ptt(PttReleaseReason::KeyUp);
            return Ok(());
        }
        self.ptt_button_held = true;
        self.voice.set_transmitting(true)?;
        self.sync_local_speaking_context();
        Ok(())
    }

    /// Returns a cloned snapshot suitable for passing across threads to GTK4.
    pub fn snapshot(&self) -> SessionSnapshot {
        let messages = self
            .selected_channel_id
            .as_deref()
            .map(|id| self.messages_for_channel(id).to_vec())
            .unwrap_or_default();
        let loopback = self.voice.loopback_state();
        let ptt_active = self.is_ptt_active();
        let voice_connected = self.is_connected
            && matches!(
                self.voice.connection_state(),
                VoiceConnectionState::Connected { .. }
            );
        let transport_local_speaking = self
            .voice
            .participants()
            .iter()
            .find(|p| p.is_local)
            .is_some_and(|p| p.is_speaking);
        let local_gate_open = self
            .local_gate_open_override
            .unwrap_or(transport_local_speaking);
        let local_speaking = resolve_local_speaking(LocalSpeakingInputs {
            connected: voice_connected,
            is_muted: self.voice.is_muted(),
            is_deafened: self.voice.is_deafened(),
            transmitting: self.voice.is_transmitting(),
            loopback_active: loopback.mode.is_active() || loopback.uplink_paused,
            transmit_mode: self.transmit_mode.to_voice_mode(),
            ptt_active,
            processor_active: self.local_processor_active,
            gate_open: local_gate_open && transport_local_speaking,
        });
        let local_participants = self
            .voice
            .participants()
            .iter()
            .cloned()
            .map(|mut p| {
                if p.is_local {
                    p.is_speaking = local_speaking;
                }
                p
            })
            .collect();
        let direct_messages = self
            .active_direct_target
            .as_ref()
            .map(|t| self.direct_messages_for_peer(&t.identity).to_vec())
            .unwrap_or_default();
        let downlink_audio = self.downlink_audio_status();
        let mixer_tracks: Vec<MixerTrackState> = self
            .mixer_tracks
            .iter()
            .cloned()
            .map(|mut t| {
                t.downlink_mode = downlink_audio.effective_mode;
                t.fallback_reason = downlink_audio.reason;
                t.split_speaker_count = downlink_audio.split_track_count;
                t.total_active_audio_tracks = downlink_audio.total_active_audio_tracks;
                t
            })
            .collect();
        let remote_mixer_tracks = self.remote_mixer_tracks();
        SessionSnapshot {
            is_connected: self.is_connected,
            server_info: self.server_info.clone(),
            server_capabilities: self.server_capabilities.clone(),
            latency_ms: self.latency_ms,
            bookmarks: self.bookmarks.clone(),
            recent_bookmarks: self.recent_bookmarks.clone(),
            last_ping_ms: self.last_ping_ms.clone(),
            server_probes: self.server_probes.clone(),
            flat_channels: self.flat_channels.clone(),
            channel_capabilities: self.channel_capabilities.clone(),
            channel_node_routing: self.channel_node_routing.clone(),
            active_routing: self.active_routing_snapshot(),
            admin_media_nodes: self.admin_media_nodes.clone(),
            can_edit_media_nodes: self.admin_bearer_token.is_some(),
            channel_move_permissions: self.channel_move_permissions.clone(),
            participant_avatar_urls: self.participant_avatar_urls.clone(),
            can_moderate_participants: self.can_moderate_participants,
            search_query: self.search_query.clone(),
            selected_channel_id: self.selected_channel_id.clone(),
            active_channel_id: self.voice.active_channel_id().map(str::to_string),
            voice_state: self.voice.connection_state().clone(),
            is_muted: self.voice.is_muted(),
            is_deafened: self.voice.is_deafened(),
            is_transmitting: self.voice.is_transmitting(),
            transmit_mode: self.transmit_mode,
            loopback,
            loopback_disabled_reason: self.loopback_server_disabled_reason(),
            loopback_error: self.loopback_error.clone(),
            workspace_page: self.workspace_page,
            preferences_tab: self.preferences_tab,
            local_mic_preview_active: self.voice.is_local_mic_preview_active(),
            local_mic_preview_level: self.voice.local_mic_preview_level(),
            local_audio_level: self.voice.local_audio_level(),
            local_input_monitor_level: self.voice.local_input_monitor_level(),
            local_input_monitor_dbfs: self.voice.local_input_monitor_dbfs(),
            mic_preview_error: self.mic_preview_error.clone(),
            ptt_active,
            local_processor_active: self.local_processor_active,
            local_gate_open,
            local_speaking,
            mixer_tracks,
            remote_mixer_tracks,
            selected_mixer_track: self.selected_mixer_track,
            audio_settings: self.audio_settings.clone(),
            audio_role: self.audio_settings.audio_role,
            audio_role_status: {
                let mut status = self.voice.audio_role_status();
                if self.audio_settings.hi_res_audio {
                    status.effective_echo_cancellation = false;
                    status.active_aec_mode = ActiveAecMode::None;
                }
                status
            },
            downlink_audio,
            user_audio_settings: self.user_audio_settings.clone(),
            messages,
            ptt_backend: self.ptt_controller.backend(),
            ptt_hotkey: self.ptt_controller.binding().clone(),
            presence: self.presence.clone(),
            local_participants,
            switch_status: self.switch_status.clone(),
            switch_target_channel_name: self.switch_target_channel_name.clone(),
            is_refreshing: self.is_refreshing,
            last_join_timing: self.last_join_timing,
            live_streams_by_channel: self.live_streams_by_channel.clone(),
            live_config_by_channel: self.live_config_by_channel.clone(),
            watched_stream_id: self.watched_stream_id.clone(),
            subscribed_stream_ids: self.subscribed_stream_ids.clone(),
            auto_watch_live: self.auto_watch_live,
            stream_audio_overrides: self.stream_audio_overrides.clone(),
            has_ephemeral_whip_session: self.ephemeral_whip_session.is_some(),
            live_tracks: self.voice.live_tracks_snapshot(),
            live_error: self.live_error.clone(),
            channel_unread_counts: self.channel_unread_counts.clone(),
            channel_mention_counts: self.channel_mention_counts.clone(),
            direct_unread_counts: self.direct_unread_counts.clone(),
            direct_conversations: self.direct_conversations.clone(),
            active_direct_target: self.active_direct_target.clone(),
            direct_messages,
            dm_section_expanded: self.dm_section_expanded,
            ignored_identities: self.ignored_identities.clone(),
            channel_read_cursors: self.channel_read_cursors.clone(),
            direct_peer_receipts: self.direct_peer_receipts.clone(),
            social_aliases: self.social_aliases.clone(),
            active_typers: {
                let now_ms = now_epoch_ms();
                if let Some(ref target) = self.active_direct_target {
                    self.active_typing_for_direct_at(&target.identity, now_ms)
                } else if let Some(ref ch_id) = self.selected_channel_id {
                    self.active_typing_for_channel_at(ch_id, now_ms)
                } else {
                    Vec::new()
                }
            },
            session_scope_generation: self.session_scope_generation,
            event_sequence_applied: self.event_sequence_applied,
            server_key: self.server_key(),
            local_identity: self.effective_local_identity().map(str::to_string),
            auth_summary: self.active_auth_summary.clone(),
            active_join_token_identity: self.active_join_token_identity.clone(),
            direct_message_requires_account: self.direct_message_requires_account,
            credential_store_fallback_notice: self.credential_store_fallback_notice.clone(),
            hydrated_identities: self.hydrated_identities.clone(),
            hydrated_locked_urls: self.hydrated_locked_urls.clone(),
            remembered_password_urls: self.remembered_password_urls.clone(),
            account_password_owners: self.account_password_owners.clone(),
            active_has_remembered_password: self
                .active_bookmark
                .as_ref()
                .zip(self.active_auth_summary.as_ref())
                .is_some_and(|(bm, summary)| {
                    !summary.is_guest
                        && summary.username.as_deref().is_some_and(|u| {
                            self.has_remembered_password_for(&bm.base_url, Some(u))
                        })
                }),
        }
    }

    fn record_recent_bookmark(&mut self, bookmark: ServerBookmark) {
        self.recent_bookmarks
            .retain(|b| b.base_url != bookmark.base_url || b.identity != bookmark.identity);
        self.recent_bookmarks.insert(0, bookmark);
        self.recent_bookmarks.truncate(MAX_RECENT_BOOKMARKS);
    }

    fn build_client(&self, base_url: &str) -> Result<MumboApiClient, ApiError> {
        match &self.http_transport {
            Some(transport) => MumboApiClient::with_transport(base_url, Arc::clone(transport)),
            None => MumboApiClient::new(base_url),
        }
    }

    fn require_client(&self) -> Result<&MumboApiClient, SessionError> {
        self.api_client.as_ref().ok_or(SessionError::NotConnected)
    }

    fn apply_channels(&mut self, channels: Vec<Channel>) {
        self.channels = channels;
        self.rebuild_filtered_tree();
    }

    fn rebuild_filtered_tree(&mut self) {
        if self.channels.is_empty() {
            self.channel_tree.clear();
            self.flat_channels.clear();
            return;
        }
        let filtered = filter_channels_preserving_ancestors(&self.channels, &self.search_query);
        self.channel_tree = build_channel_tree(&filtered);
        self.flat_channels = flatten_channel_tree(&self.channel_tree);
    }

    fn push_toast(
        &mut self,
        title: impl Into<String>,
        message: impl Into<String>,
        severity: ToastSeverity,
    ) {
        self.latest_toast = Some(ToastMessage::plain(title, message, severity));
    }
}

fn current_clock_label() -> String {
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let mins_in_day = (secs / 60) % (24 * 60);
    format!("{:02}:{:02}", mins_in_day / 60, mins_in_day % 60)
}

fn current_unix_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Filters channels by case-insensitive substring match against `name` or
/// `description` while retaining every ancestor needed to preserve hierarchy.
pub fn filter_channels_preserving_ancestors(channels: &[Channel], query: &str) -> Vec<Channel> {
    let trimmed = query.trim();
    if trimmed.is_empty() {
        return channels.to_vec();
    }
    let needle = trimmed.to_lowercase();
    let by_id: HashMap<&str, &Channel> = channels.iter().map(|c| (c.id.as_str(), c)).collect();
    let mut keep: HashSet<&str> = HashSet::new();

    for channel in channels {
        if channel.name.to_lowercase().contains(&needle)
            || channel.description.to_lowercase().contains(&needle)
        {
            let mut current_id = Some(channel.id.as_str());
            while let Some(id) = current_id {
                if !keep.insert(id) {
                    break;
                }
                current_id = by_id.get(id).and_then(|c| c.parent_id.as_deref());
            }
        }
    }

    channels
        .iter()
        .filter(|c| keep.contains(c.id.as_str()))
        .cloned()
        .collect()
}

/// Returns current wall-clock Unix epoch time in milliseconds.
pub(crate) fn now_epoch_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis().min(i64::MAX as u128) as i64)
        .unwrap_or(0)
}

/// Lightweight audio-meter payload delivered on meter-only 50 ms ticks
/// without cloning messages, channels, presence, or read cursors.
#[derive(Debug, Clone, PartialEq)]
pub struct AudioMeterSnapshot {
    pub in_voice: bool,
    pub is_muted: bool,
    pub is_deafened: bool,
    pub local_mic_preview_active: bool,
    pub local_mic_preview_level: f32,
    pub local_input_monitor_level: f32,
    pub local_input_monitor_dbfs: f32,
    pub local_audio_level: f32,
    pub mic_preview_error: Option<String>,
    pub loopback_mode: crate::voice::LoopbackMode,
    pub loopback_rtt_ms: Option<u32>,
}

impl AudioMeterSnapshot {
    pub fn from_snapshot(s: &SessionSnapshot) -> Self {
        Self {
            in_voice: matches!(s.voice_state, VoiceConnectionState::Connected { .. }),
            is_muted: s.is_muted,
            is_deafened: s.is_deafened,
            local_mic_preview_active: s.local_mic_preview_active,
            local_mic_preview_level: s.local_mic_preview_level,
            local_input_monitor_level: s.local_input_monitor_level,
            local_input_monitor_dbfs: s.local_input_monitor_dbfs,
            local_audio_level: s.local_audio_level,
            mic_preview_error: s.mic_preview_error.clone(),
            loopback_mode: s.loopback.mode,
            loopback_rtt_ms: s.loopback.telemetry.as_ref().and_then(|t| t.rtt_ms),
        }
    }

    pub fn level_changed(&self, other: &Self) -> bool {
        (self.local_mic_preview_level - other.local_mic_preview_level).abs() > 0.002
            || (self.local_input_monitor_level - other.local_input_monitor_level).abs() > 0.002
            || (self.local_input_monitor_dbfs - other.local_input_monitor_dbfs).abs() > 0.1
            || (self.local_audio_level - other.local_audio_level).abs() > 0.002
            || self.loopback_rtt_ms != other.loopback_rtt_ms
    }
}

/// Minimal speaking/mute/deafen projection of a voice participant for leaf-only updates.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParticipantSpeakingState {
    pub identity: String,
    pub is_local: bool,
    pub is_speaking: bool,
    pub is_muted: bool,
    pub is_deafened: bool,
}

/// Compact voice-polling fingerprint compared on every 50 ms UI tick to avoid
/// cloning full `SessionSnapshot` timelines when only meters/speaking changed.
#[derive(Debug, Clone, PartialEq)]
pub struct VoicePollTelemetry {
    pub meter: AudioMeterSnapshot,
    pub voice_state: VoiceConnectionState,
    pub active_channel_id: Option<String>,
    pub is_transmitting: bool,
    pub local_speaking: bool,
    pub participants: Vec<ParticipantSpeakingState>,
    pub participant_membership: Vec<(String, String, bool)>,
    pub ptt_backend: PttBackend,
    pub loopback_uplink_paused: bool,
    pub switch_status: ChannelSwitchStatus,
    pub is_refreshing: bool,
    pub live_streams_by_channel: HashMap<String, Vec<LiveStream>>,
    pub live_config_by_channel: HashMap<String, ChannelLiveConfig>,
    pub watched_stream_id: Option<String>,
    pub subscribed_stream_ids: Vec<String>,
    pub has_ephemeral_whip_session: bool,
    pub live_tracks: LiveTracksSnapshot,
    pub live_error: Option<String>,
    pub active_routing: ActiveSplitRoutingSnapshot,
    pub downlink_audio: DownlinkAudioStatusSnapshot,
}

/// Classification of what changed between two 50 ms voice poll ticks.
#[derive(Debug, Clone, PartialEq)]
pub enum VoicePollDelta {
    Unchanged,
    MeterOnly(AudioMeterSnapshot),
    SpeakingOnly {
        meter: AudioMeterSnapshot,
        active_channel_id: Option<String>,
        local_speaking: bool,
        participants: Vec<ParticipantSpeakingState>,
    },
    SwitchProgressOnly(ChannelSwitchStatus),
    SnapshotRequired,
}

impl VoicePollTelemetry {
    pub fn from_snapshot(s: &SessionSnapshot) -> Self {
        let mut participants: Vec<ParticipantSpeakingState> = s
            .local_participants
            .iter()
            .map(|p| ParticipantSpeakingState {
                identity: p.identity.clone(),
                is_local: p.is_local,
                is_speaking: if p.is_local {
                    s.local_speaking
                } else {
                    p.is_speaking
                },
                is_muted: p.is_muted,
                is_deafened: p.is_deafened,
            })
            .collect();
        participants.sort_by(|a, b| {
            a.identity
                .cmp(&b.identity)
                .then(a.is_local.cmp(&b.is_local))
        });
        let mut participant_membership: Vec<(String, String, bool)> = s
            .local_participants
            .iter()
            .map(|p| (p.identity.clone(), p.display_name.clone(), p.is_local))
            .collect();
        participant_membership.sort();
        Self {
            meter: AudioMeterSnapshot::from_snapshot(s),
            voice_state: s.voice_state.clone(),
            active_channel_id: s.active_channel_id.clone(),
            is_transmitting: s.is_transmitting,
            local_speaking: s.local_speaking,
            participants,
            participant_membership,
            ptt_backend: s.ptt_backend,
            loopback_uplink_paused: s.loopback.uplink_paused,
            switch_status: s.switch_status.clone(),
            is_refreshing: s.is_refreshing,
            live_streams_by_channel: s.live_streams_by_channel.clone(),
            live_config_by_channel: s.live_config_by_channel.clone(),
            watched_stream_id: s.watched_stream_id.clone(),
            subscribed_stream_ids: s.subscribed_stream_ids.clone(),
            has_ephemeral_whip_session: s.has_ephemeral_whip_session,
            live_tracks: s.live_tracks.clone(),
            live_error: s.live_error.clone(),
            active_routing: s.active_routing.clone(),
            downlink_audio: s.downlink_audio.clone(),
        }
    }

    pub fn diff(&self, next: &Self) -> VoicePollDelta {
        let switch_changed =
            !switch_status_materially_equal(&self.switch_status, &next.switch_status);
        let switch_progress_only = switch_changed
            && is_switch_progress_only_change(&self.switch_status, &next.switch_status);
        let switch_structural_changed = switch_changed && !switch_progress_only;
        let structural_changed = self.voice_state != next.voice_state
            || self.active_channel_id != next.active_channel_id
            || self.is_transmitting != next.is_transmitting
            || self.participant_membership != next.participant_membership
            || self.ptt_backend != next.ptt_backend
            || self.meter.local_mic_preview_active != next.meter.local_mic_preview_active
            || self.meter.mic_preview_error != next.meter.mic_preview_error
            || self.meter.loopback_mode != next.meter.loopback_mode
            || self.loopback_uplink_paused != next.loopback_uplink_paused
            || switch_structural_changed
            || self.is_refreshing != next.is_refreshing
            || self.live_streams_by_channel != next.live_streams_by_channel
            || self.live_config_by_channel != next.live_config_by_channel
            || self.watched_stream_id != next.watched_stream_id
            || self.subscribed_stream_ids != next.subscribed_stream_ids
            || self.has_ephemeral_whip_session != next.has_ephemeral_whip_session
            || self.live_tracks != next.live_tracks
            || self.live_error != next.live_error
            || self.active_routing != next.active_routing
            || self.downlink_audio != next.downlink_audio
            || self.meter.is_muted != next.meter.is_muted
            || self.meter.is_deafened != next.meter.is_deafened;
        if structural_changed {
            return VoicePollDelta::SnapshotRequired;
        }
        let speaking_changed =
            self.local_speaking != next.local_speaking || self.participants != next.participants;
        if speaking_changed && switch_progress_only {
            return VoicePollDelta::SnapshotRequired;
        }
        if speaking_changed {
            return VoicePollDelta::SpeakingOnly {
                meter: next.meter.clone(),
                active_channel_id: next.active_channel_id.clone(),
                local_speaking: next.local_speaking,
                participants: next.participants.clone(),
            };
        }
        if switch_progress_only {
            return VoicePollDelta::SwitchProgressOnly(next.switch_status.clone());
        }
        if self.meter.level_changed(&next.meter) {
            return VoicePollDelta::MeterOnly(next.meter.clone());
        }
        VoicePollDelta::Unchanged
    }
}

impl MumboSessionState {
    /// Captures lightweight voice telemetry without cloning messages, channels,
    /// presence lists, or read cursors.
    pub fn voice_poll_telemetry(&self) -> VoicePollTelemetry {
        let loopback = self.voice.loopback_state();
        let ptt_active = self.is_ptt_active();
        let voice_connected = self.is_connected
            && matches!(
                self.voice.connection_state(),
                VoiceConnectionState::Connected { .. }
            );
        let transport_local_speaking = self
            .voice
            .participants()
            .iter()
            .find(|p| p.is_local)
            .is_some_and(|p| p.is_speaking);
        let local_gate_open = self
            .local_gate_open_override
            .unwrap_or(transport_local_speaking);
        let local_speaking = resolve_local_speaking(LocalSpeakingInputs {
            connected: voice_connected,
            is_muted: self.voice.is_muted(),
            is_deafened: self.voice.is_deafened(),
            transmitting: self.voice.is_transmitting(),
            loopback_active: loopback.mode.is_active() || loopback.uplink_paused,
            transmit_mode: self.transmit_mode.to_voice_mode(),
            ptt_active,
            processor_active: self.local_processor_active,
            gate_open: local_gate_open && transport_local_speaking,
        });
        let mut participants: Vec<ParticipantSpeakingState> = self
            .voice
            .participants()
            .iter()
            .map(|p| ParticipantSpeakingState {
                identity: p.identity.clone(),
                is_local: p.is_local,
                is_speaking: if p.is_local {
                    local_speaking
                } else {
                    p.is_speaking
                },
                is_muted: p.is_muted,
                is_deafened: p.is_deafened,
            })
            .collect();
        participants.sort_by(|a, b| {
            a.identity
                .cmp(&b.identity)
                .then(a.is_local.cmp(&b.is_local))
        });
        let mut participant_membership: Vec<(String, String, bool)> = self
            .voice
            .participants()
            .iter()
            .map(|p| (p.identity.clone(), p.display_name.clone(), p.is_local))
            .collect();
        participant_membership.sort();
        VoicePollTelemetry {
            meter: AudioMeterSnapshot {
                in_voice: matches!(
                    self.voice.connection_state(),
                    VoiceConnectionState::Connected { .. }
                ),
                is_muted: self.voice.is_muted(),
                is_deafened: self.voice.is_deafened(),
                local_mic_preview_active: self.voice.is_local_mic_preview_active(),
                local_mic_preview_level: self.voice.local_mic_preview_level(),
                local_input_monitor_level: self.voice.local_input_monitor_level(),
                local_input_monitor_dbfs: self.voice.local_input_monitor_dbfs(),
                local_audio_level: self.voice.local_audio_level(),
                mic_preview_error: self.mic_preview_error.clone(),
                loopback_mode: loopback.mode,
                loopback_rtt_ms: loopback.telemetry.as_ref().and_then(|t| t.rtt_ms),
            },
            voice_state: self.voice.connection_state().clone(),
            active_channel_id: self.voice.active_channel_id().map(str::to_string),
            is_transmitting: self.voice.is_transmitting(),
            local_speaking,
            participants,
            participant_membership,
            ptt_backend: self.ptt_backend(),
            loopback_uplink_paused: loopback.uplink_paused,
            switch_status: self.switch_status.clone(),
            is_refreshing: self.is_refreshing,
            live_streams_by_channel: self.live_streams_by_channel.clone(),
            live_config_by_channel: self.live_config_by_channel.clone(),
            watched_stream_id: self.watched_stream_id.clone(),
            subscribed_stream_ids: self.subscribed_stream_ids.clone(),
            has_ephemeral_whip_session: self.ephemeral_whip_session.is_some(),
            live_tracks: self.voice.live_tracks_snapshot(),
            live_error: self.live_error.clone(),
            active_routing: self.active_routing_snapshot(),
            downlink_audio: self.downlink_audio_status(),
        }
    }

    /// Computes the minimal [`VoicePollDelta`] relative to `prev` without building
    /// a full [`SessionSnapshot`].
    pub fn poll_voice_delta(
        &self,
        prev: &VoicePollTelemetry,
    ) -> (VoicePollDelta, VoicePollTelemetry) {
        let next = self.voice_poll_telemetry();
        let delta = prev.diff(&next);
        (delta, next)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn switch_stage_progress_is_monotonic_and_never_claims_completion() {
        let mut previous = 0.0;
        for (stage, elapsed_ms) in [
            (SwitchStage::Requested, 9_000),
            (SwitchStage::TokenReceived, 0),
            (SwitchStage::TransportReady, 0),
            (SwitchStage::ConnectingMedia, 0),
            (SwitchStage::ConnectingMedia, 110),
            (SwitchStage::ConnectingMedia, 550),
            (SwitchStage::ConnectingMedia, 60_000),
        ] {
            let progress = stage.progress(elapsed_ms);
            assert!(progress > previous);
            previous = progress;
        }
        assert_eq!(previous, 0.93);
    }

    #[test]
    fn switch_stage_signal_ignores_regressions_and_superseded_generations() {
        let signal = SwitchStageSignal::default();
        assert_eq!(signal.stage(7), SwitchStage::Requested);
        signal.advance(7, SwitchStage::ConnectingMedia);
        signal.advance(7, SwitchStage::TokenReceived);
        assert_eq!(signal.stage(7), SwitchStage::ConnectingMedia);
        signal.advance(8, SwitchStage::TokenReceived);
        signal.advance(7, SwitchStage::ConnectingMedia);
        assert_eq!(signal.stage(8), SwitchStage::TokenReceived);
        assert_eq!(signal.stage(7), SwitchStage::Requested);
    }
    use crate::api::{HttpRequest, HttpResponse};
    use crate::voice::MockVoiceTransport;
    use std::sync::Mutex;

    struct QueueTransport {
        responses: Mutex<Vec<HttpResponse>>,
    }

    impl QueueTransport {
        fn new(responses: Vec<HttpResponse>) -> Arc<Self> {
            Arc::new(Self {
                responses: Mutex::new(responses),
            })
        }
    }

    impl HttpTransport for QueueTransport {
        fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
            let mut q = self.responses.lock().unwrap();
            if q.is_empty() {
                return Err(ApiError::Transport("unexpected HTTP request".to_string()));
            }
            // Match concurrent connect-phase endpoints by payload shape so
            // `std::thread::scope` scheduling order cannot swap responses.
            let matched = if request.method != "GET" {
                None
            } else if request.url.ends_with("/healthz") {
                q.iter().position(|r| {
                    std::str::from_utf8(&r.body).is_ok_and(|s| s.contains(r#""status""#))
                })
            } else if request.url.ends_with("/api/v1/server") {
                q.iter().position(|r| {
                    std::str::from_utf8(&r.body).is_ok_and(|s| s.contains(r#""root_channel_id""#))
                })
            } else if request.url.ends_with("/api/v1/channels") {
                q.iter().position(|r| {
                    std::str::from_utf8(&r.body).is_ok_and(|s| s.contains(r#""channels""#))
                })
            } else if request.url.ends_with("/api/v1/presence") {
                q.iter().position(|r| {
                    std::str::from_utf8(&r.body).is_ok_and(|s| s.contains(r#""participants""#))
                })
            } else {
                None
            };
            Ok(q.remove(matched.unwrap_or(0)))
        }
    }

    fn json_resp(status: u16, body: &str) -> HttpResponse {
        HttpResponse {
            status,
            headers: vec![("Content-Type".to_string(), "application/json".to_string())],
            body: body.as_bytes().to_vec(),
        }
    }

    #[test]
    fn session_connect_tree_search_voice_and_delete_lifecycle() {
        let http = QueueTransport::new(vec![
            // connect: health, server_info, list_channels, list_presence
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo Dev","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":3}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[
                    {"id":"music","parent_id":"root","name":"Music","description":"Tunes","position":2,"max_users":0,"room_name":"mumbo-music","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"root","parent_id":null,"name":"Root","description":"Default","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"lofi","parent_id":"music","name":"Lo-Fi","description":"Chill beats","position":0,"max_users":0,"room_name":"mumbo-lofi","created_at":"2026-12-24T00:00:00Z"}
                ]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
            // join_channel: token
            json_resp(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-test","channel_id":"lofi","room_name":"mumbo-lofi","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#,
            ),
            // create_channel: POST + refresh GET
            json_resp(
                201,
                r#"{"id":"gen","parent_id":"root","name":"General","description":"","position":1,"max_users":0,"room_name":"mumbo-gen","created_at":"2026-12-24T00:00:00Z"}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[
                    {"id":"root","parent_id":null,"name":"Root","description":"Default","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"gen","parent_id":"root","name":"General","description":"","position":1,"max_users":0,"room_name":"mumbo-gen","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"music","parent_id":"root","name":"Music","description":"Tunes","position":2,"max_users":0,"room_name":"mumbo-music","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"lofi","parent_id":"music","name":"Lo-Fi","description":"Chill beats","position":0,"max_users":0,"room_name":"mumbo-lofi","created_at":"2026-12-24T00:00:00Z"}
                ]}"#,
            ),
            // delete_channel("lofi"): DELETE + refresh GET
            HttpResponse {
                status: 204,
                headers: Vec::new(),
                body: Vec::new(),
            },
            json_resp(
                200,
                r#"{"channels":[
                    {"id":"root","parent_id":null,"name":"Root","description":"Default","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"gen","parent_id":"root","name":"General","description":"","position":1,"max_users":0,"room_name":"mumbo-gen","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"music","parent_id":"root","name":"Music","description":"Tunes","position":2,"max_users":0,"room_name":"mumbo-music","created_at":"2026-12-24T00:00:00Z"}
                ]}"#,
            ),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));

        let bookmark = ServerBookmark {
            id: "dev".to_string(),
            name: "Dev".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        session.connect(bookmark).expect("connect");
        assert!(session.is_connected());
        assert_eq!(session.selected_channel_id(), Some("root"));

        // Verify deterministic tree order from mumbo-core.
        let flat: Vec<(&str, usize)> = session
            .flat_channels()
            .iter()
            .map(|e| (e.channel.id.as_str(), e.depth))
            .collect();
        assert_eq!(flat, vec![("root", 0), ("music", 1), ("lofi", 2)]);

        // Search preserves ancestors.
        session.set_search_query("chill");
        let filtered: Vec<&str> = session
            .flat_channels()
            .iter()
            .map(|e| e.channel.id.as_str())
            .collect();
        assert_eq!(filtered, vec!["root", "music", "lofi"]);
        session.set_search_query("");

        // Join voice and toggle mute/deafen.
        session.join_channel("lofi").expect("join");
        assert_eq!(session.active_channel_id(), Some("lofi"));
        assert!(session.toggle_deafen().expect("deafen"));
        assert!(session.is_deafened());
        assert!(session.is_muted());

        // Create channel.
        let created = session
            .create_channel(CreateChannelRequest {
                parent_id: "root".to_string(),
                name: "General".to_string(),
                description: String::new(),
                position: 1,
                max_users: 0,
                temporary: false,
                password: None,
                allow_screen_share: false,
                allow_video: false,
                e2ee_enabled: false,
                e2ee_mode: "none".to_string(),
            })
            .expect("create");
        assert_eq!(created.id, "gen");
        assert_eq!(session.selected_channel_id(), Some("gen"));

        // Deleting active voice channel disconnects voice automatically.
        session.delete_channel("lofi").expect("delete active");
        assert_eq!(session.active_channel_id(), None);
        assert_eq!(session.voice_state(), &VoiceConnectionState::Disconnected);
        assert_eq!(session.channels().len(), 3);

        session.disconnect().expect("disconnect");
        assert!(!session.is_connected());
        assert!(session.channels().is_empty());
    }

    #[test]
    fn bookmark_crud_and_disconnected_guards() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        assert_eq!(session.bookmarks().len(), 1);
        assert!(matches!(
            session.refresh_channels(),
            Err(SessionError::NotConnected)
        ));

        session.add_or_update_bookmark(ServerBookmark {
            id: "prod".to_string(),
            name: "Prod".to_string(),
            base_url: "http://127.0.0.1:8081".to_string(),
            identity: "bob".to_string(),
            display_name: "Bob".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        });
        assert_eq!(session.bookmarks().len(), 2);
        assert!(session.remove_bookmark("prod"));
        assert!(!session.remove_bookmark("missing"));
        assert_eq!(session.bookmarks().len(), 1);
    }

    #[test]
    fn reconnect_to_new_server_resets_selected_channel_and_bumps_epoch() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Server A","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root-a","channel_count":1}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[{"id":"root-a","parent_id":null,"name":"Root A","description":"","position":0,"max_users":0,"room_name":"mumbo-root-a","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Server B","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root-b","channel_count":1}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[{"id":"root-b","parent_id":null,"name":"Root B","description":"","position":0,"max_users":0,"room_name":"mumbo-root-b","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        let epoch0 = session.connection_epoch();
        session
            .connect(ServerBookmark::default_local())
            .expect("connect A");
        assert_eq!(session.selected_channel_id(), Some("root-a"));
        let epoch1 = session.connection_epoch();
        assert!(epoch1 > epoch0);

        session.set_selected_channel_id(Some("stale-channel".to_string()));
        session
            .connect(ServerBookmark {
                id: "b".to_string(),
                name: "B".to_string(),
                base_url: "http://127.0.0.1:8081".to_string(),
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                auth_mode: BookmarkAuthMode::Guest,
                saved_username: None,
                remember_password: false,
            })
            .expect("connect B");
        assert_eq!(session.selected_channel_id(), Some("root-b"));
        assert!(session.connection_epoch() > epoch1);
    }

    #[test]
    fn channel_capabilities_parse_with_defaults_and_surface_badges() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo E2EE","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":3}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[
                    {"id":"root","parent_id":null,"name":"Root","description":"Legacy","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"secret","parent_id":"root","name":"Secret","description":"","position":1,"max_users":0,"room_name":"mumbo-secret","created_at":"2026-12-24T00:00:00Z","e2ee_enabled":true,"e2ee_mode":"aes-gcm","allow_screen_share":false,"allow_video":false},
                    {"id":"audio-only","parent_id":"root","name":"Audio","description":"","position":2,"max_users":0,"room_name":"mumbo-audio","created_at":"2026-12-24T00:00:00Z","e2ee_enabled":true,"allow_screen_share":true,"allow_video":false}
                ]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        session
            .connect(ServerBookmark::default_local())
            .expect("connect");

        // Legacy channel without capability fields defaults safely.
        assert_eq!(
            session.channel_capabilities("root"),
            ChannelCapabilities {
                e2ee_enabled: false,
                e2ee_mode: None,
                allow_screen_share: true,
                allow_video: true,
            }
        );
        assert!(session.channel_badges("root").is_empty());

        // Channel with E2EE mode and restricted screen-share/video.
        let secret_caps = session.channel_capabilities("secret");
        assert!(secret_caps.e2ee_enabled);
        assert_eq!(secret_caps.e2ee_mode.as_deref(), Some("aes-gcm"));
        assert!(!secret_caps.allow_screen_share);
        assert!(!secret_caps.allow_video);
        assert_eq!(
            format_channel_badges_summary(&secret_caps),
            "E2EE (aes-gcm) · No Screen Share · No Video"
        );

        // Channel with E2EE enabled (no mode) and video disabled.
        let snap = session.snapshot();
        let audio_labels: Vec<&str> = snap
            .channel_badges("audio-only")
            .into_iter()
            .map(|b| match b.label.as_str() {
                "E2EE" => "E2EE",
                "No Video" => "No Video",
                _ => "other",
            })
            .collect();
        assert_eq!(audio_labels, vec!["E2EE", "No Video"]);

        // Disconnect clears cached capabilities.
        session.disconnect().expect("disconnect");
        assert!(session.channel_badges("secret").is_empty());
    }

    #[test]
    fn apply_sse_event_incrementally_updates_channels_presence_and_handles_lag() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo SSE","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
            json_resp(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-secret","channel_id":"lounge","room_name":"mumbo-lounge","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#,
            ),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        session
            .connect(ServerBookmark::default_local())
            .expect("connect");

        let lounge = Channel {
            id: "lounge".to_string(),
            parent_id: Some("root".to_string()),
            name: "Lounge".to_string(),
            description: "Hangout".to_string(),
            position: 1,
            max_users: 0,
            allow_screen_share: false,
            allow_video: true,
            room_name: "mumbo-lounge".to_string(),
            e2ee_enabled: true,
            e2ee_mode: "aes-gcm".to_string(),
            has_password: false,
            temporary: false,
            created_at: "2026-12-24T00:00:00Z".to_string(),
            my_permissions: None,
        };
        let caps = ChannelCapabilities {
            e2ee_enabled: true,
            e2ee_mode: Some("aes-gcm".to_string()),
            allow_screen_share: false,
            allow_video: true,
        };
        assert!(session.apply_sse_event(&DecodedSseEvent::ChannelCreated {
            channel: lounge.clone(),
            capabilities: caps.clone(),
            node_routing: ChannelNodeRouting::default(),
        }));
        assert_eq!(session.flat_channels().len(), 2);
        assert!(session.channel_capabilities("lounge").e2ee_enabled);

        // Update existing channel name.
        let mut updated = lounge.clone();
        updated.name = "Chill Lounge".to_string();
        assert!(session.apply_sse_event(&DecodedSseEvent::ChannelUpdated {
            channel: updated,
            capabilities: caps,
            node_routing: ChannelNodeRouting {
                voice_node_id: Some("node-a".to_string()),
                stream_node_id: Some("node-b".to_string()),
            },
        }));
        assert_eq!(session.flat_channels()[1].channel.name, "Chill Lounge");
        assert!(session.channel_node_routing("lounge").is_explicitly_split());

        // Presence update replaces snapshot.
        assert!(session.apply_sse_event(&DecodedSseEvent::PresenceUpdated {
            channel_id: Some("lounge".to_string()),
            room_name: Some("mumbo-lounge".to_string()),
            identity: Some("bob".to_string()),
            action: Some("join".to_string()),
            participants: vec![PresenceParticipant {
                identity: "bob".to_string(),
                display_name: "Bob".to_string(),
                channel_id: "lounge".to_string(),
                room_name: "mumbo-lounge".to_string(),
                is_muted: true,
                server_muted: false,
                server_deafened: false,
                joined_at: "2026-12-24T00:01:00Z".to_string(),
            }],
        }));
        assert_eq!(session.presence().len(), 1);
        assert_eq!(session.presence()[0].identity, "bob");

        // Lag signals caller to trigger full REST resync.
        assert!(!session.apply_sse_event(&DecodedSseEvent::Lag {
            reason: "replay_gap".to_string(),
            after_id: Some(1),
            dropped: None,
        }));

        // Deleting active channel disconnects voice, resets selection, and prunes presence.
        session.join_channel("lounge").expect("join lounge");
        assert_eq!(session.active_channel_id(), Some("lounge"));
        assert!(session.apply_sse_event(&DecodedSseEvent::ChannelDeleted {
            channel_id: "lounge".to_string(),
        }));
        assert_eq!(session.active_channel_id(), None);
        assert_eq!(session.selected_channel_id(), Some("root"));
        assert!(session.presence().is_empty());
        assert_eq!(session.flat_channels().len(), 1);
        session.sync_voice_state();
    }

    #[test]
    fn loopback_offline_local_server_lifecycle_and_redaction() {
        let deleted = Arc::new(Mutex::new(Vec::<String>::new()));
        let deleted_clone = Arc::clone(&deleted);
        struct RecordingTransport {
            deleted: Arc<Mutex<Vec<String>>>,
        }
        impl HttpTransport for RecordingTransport {
            fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
                if request.method == "DELETE" && request.url.contains("/api/v1/loopback/session/") {
                    if let Some((_, sid)) = request.url.rsplit_once('/') {
                        self.deleted.lock().unwrap().push(sid.to_string());
                    }
                    return Ok(HttpResponse {
                        status: 204,
                        headers: Vec::new(),
                        body: Vec::new(),
                    });
                }
                if request.url.ends_with("/healthz") {
                    return Ok(json_resp(200, r#"{"status":"ok"}"#));
                }
                if request.url.ends_with("/api/v1/server") {
                    return Ok(json_resp(
                        200,
                        r#"{"name":"Dev","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1,"server_loopback_enabled":true}"#,
                    ));
                }
                if request.url.ends_with("/api/v1/channels") {
                    return Ok(json_resp(
                        200,
                        r#"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"}]}"#,
                    ));
                }
                if request.url.ends_with("/api/v1/presence") {
                    return Ok(json_resp(200, r#"{"participants":[]}"#));
                }
                if request.method == "POST" && request.url.ends_with("/api/v1/loopback/session") {
                    return Ok(json_resp(
                        201,
                        r#"{"session_id":"lnx-lb-1","room_name":"mumbo-loopback-secret","url":"ws://127.0.0.1:7880","audio_profile":"music_hifi","publisher_identity":"pub-a","subscriber_identity":"sub-a","publisher_token":"PUB_SECRET","subscriber_token":"SUB_SECRET","token_ttl_seconds":300,"expires_at":"2026-12-25T00:00:00Z"}"#,
                    ));
                }
                Err(ApiError::Transport(format!("unexpected {}", request.url)))
            }
        }

        let http = Arc::new(RecordingTransport {
            deleted: deleted_clone,
        });
        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));

        // Offline: Server loopback disabled; Local works.
        assert!(session.loopback_server_disabled_reason().is_some());
        session.set_loopback_local(true).expect("local loopback");
        assert_eq!(
            session.snapshot().loopback.mode,
            crate::voice::LoopbackMode::Local
        );
        assert!(session.snapshot().loopback.uplink_paused);
        assert!((session.set_loopback_gain(1.5) - 1.0).abs() < 1e-6);
        assert!((session.set_loopback_gain(f32::NAN) - 0.8).abs() < 1e-6);

        // Connect and enter Server loopback.
        session
            .connect(ServerBookmark::default_local())
            .expect("connect");
        assert!(session.loopback_server_disabled_reason().is_none());
        let (client, req, gen) = session.begin_server_loopback().expect("begin");
        let resp = client.create_loopback_session(&req).expect("create");
        let dbg = format!("{resp:?}");
        assert!(!dbg.contains("PUB_SECRET"));
        assert!(!dbg.contains("SUB_SECRET"));
        assert!(!dbg.contains("mumbo-loopback-secret"));

        assert!(session.finish_server_loopback(gen, resp).expect("finish"));
        assert_eq!(
            session.snapshot().loopback.mode,
            crate::voice::LoopbackMode::Server
        );

        // Stop cleans up server session via DELETE.
        session.stop_loopback().expect("stop");
        assert_eq!(
            session.snapshot().loopback.mode,
            crate::voice::LoopbackMode::Off
        );
        assert_eq!(*deleted.lock().unwrap(), vec!["lnx-lb-1".to_string()]);
    }

    #[test]
    fn user_volume_snaps_near_unity_and_persists_per_identity() {
        assert_eq!(snap_user_volume(-0.5), 0.0);
        assert_eq!(snap_user_volume(0.98), 1.0);
        assert_eq!(snap_user_volume(1.024), 1.0);
        assert_eq!(snap_user_volume(1.03), 1.03);
        assert_eq!(snap_user_volume(5.0), 3.0);
        assert_eq!(snap_user_volume(f64::NAN), 1.0);
        assert_eq!(format_volume_percent(1.2), "120%");
        assert_eq!(format_volume_percent(1.01), "100%");

        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        assert_eq!(
            session.user_audio_setting("alice"),
            UserAudioSetting::default()
        );
        assert_eq!(session.set_user_volume("alice", 1.5), 1.5);
        session.set_user_muted("alice", true);
        assert_eq!(
            session.user_audio_setting("alice"),
            UserAudioSetting {
                volume: 1.5,
                muted: true,
                manual_split: false,
            }
        );
        session.reset_user_audio_setting("alice");
        assert_eq!(
            session.user_audio_setting("alice"),
            UserAudioSetting::default()
        );
    }

    #[test]
    fn vad_settings_enforce_minimum_gap_and_cold_start_keeps_devices_idle() {
        let mut settings = AudioSettings::default();
        assert_eq!(settings.vad_config.lower_threshold, 0.25);
        assert_eq!(settings.vad_config.upper_threshold, 0.50);
        assert_eq!(settings.vad_config.hold_duration_ms, 100.0);
        assert_eq!(
            settings.vad_threshold_scale_version,
            CURRENT_VAD_THRESHOLD_SCALE_VERSION
        );
        assert!(settings.selected_input_id.is_none());
        assert!(settings.selected_output_id.is_none());
        assert!(settings.close_to_tray);

        settings.set_vad_lower_threshold(0.80);
        assert!((settings.vad_config.lower_threshold - 0.45).abs() < 1e-4);

        settings.set_vad_upper_threshold(0.10);
        assert!((settings.vad_config.upper_threshold - 0.50).abs() < 1e-4);

        settings.set_vad_hold_ms(999.0);
        assert_eq!(settings.vad_config.hold_duration_ms, MAX_VAD_HOLD_MS);
        settings.set_vad_hold_ms(-5.0);
        assert_eq!(settings.vad_config.hold_duration_ms, 0.0);

        settings.set_input_gain(3.0);
        assert_eq!(settings.input_gain, 2.0);
        settings.set_input_gain(f64::NAN);
        assert_eq!(settings.input_gain, 1.0);
    }

    #[test]
    fn log_dbfs_formatting_and_scale_migration() {
        assert_eq!(format_dbfs_percent_label(0.0, true), "-∞ dBFS (0%)");
        assert_eq!(format_dbfs_percent_label(0.25, false), "-45 dBFS (25%)");
        assert_eq!(format_dbfs_percent_label(0.50, false), "-30 dBFS (50%)");
        assert_eq!(format_dbfs_percent_label(1.0, false), "0 dBFS (100%)");
        assert_eq!(format_dbfs_percent_label(f32::NAN, true), "-∞ dBFS (0%)");

        let mut legacy = AudioSettings {
            vad_config: VadConfig::new(0.08, 0.25, 180.0, 2),
            vad_threshold_scale_version: 0,
            ..AudioSettings::default()
        };
        assert!(legacy.migrate_vad_threshold_scale());
        assert_eq!(
            legacy.vad_config.lower_threshold,
            DEFAULT_VAD_LOWER_THRESHOLD_DBFS
        );
        assert_eq!(
            legacy.vad_config.upper_threshold,
            DEFAULT_VAD_UPPER_THRESHOLD_DBFS
        );
        assert_eq!(legacy.vad_config.hold_duration_ms, 180.0);
        assert_eq!(legacy.vad_config.min_attack_frames, 2);
        assert_eq!(
            legacy.vad_threshold_scale_version,
            CURRENT_VAD_THRESHOLD_SCALE_VERSION
        );
        // Second call is an idempotent no-op.
        assert!(!legacy.migrate_vad_threshold_scale());
    }

    #[test]
    fn system_default_device_sentinel_labels_and_unplugged_fallback() {
        use mumbo_voice::AudioDeviceKind;

        assert!(is_system_default_selection(None));
        assert!(is_system_default_selection(Some("")));
        assert!(is_system_default_selection(Some("   ")));
        assert!(is_system_default_selection(Some(SYSTEM_DEFAULT_DEVICE_ID)));
        assert!(!is_system_default_selection(Some("mic-1")));

        assert_eq!(system_default_display_label(&[]), "System Default");
        let devices = vec![
            AudioDeviceInfo {
                id: "mic-1".to_string(),
                name: "USB Studio Mic".to_string(),
                kind: AudioDeviceKind::Input,
                index: 0,
                is_default: true,
            },
            AudioDeviceInfo {
                id: "mic-2".to_string(),
                name: "Headset Mic".to_string(),
                kind: AudioDeviceKind::Input,
                index: 1,
                is_default: false,
            },
        ];
        assert_eq!(
            system_default_display_label(&devices),
            "System Default (USB Studio Mic)"
        );
        assert_eq!(
            device_picker_selection(None, &devices),
            SYSTEM_DEFAULT_DEVICE_ID
        );
        assert_eq!(
            device_picker_selection(Some("unplugged-mic"), &devices),
            SYSTEM_DEFAULT_DEVICE_ID
        );
        assert_eq!(device_picker_selection(Some("mic-2"), &devices), "mic-2");
        assert_eq!(
            resolve_selected_device_id(Some("unplugged"), &devices),
            None
        );

        let generic_default = vec![AudioDeviceInfo {
            id: "def".to_string(),
            name: "Default".to_string(),
            kind: AudioDeviceKind::Output,
            index: 0,
            is_default: true,
        }];
        assert_eq!(
            system_default_display_label(&generic_default),
            "System Default"
        );

        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        session
            .set_input_device(Some(SYSTEM_DEFAULT_DEVICE_ID.to_string()))
            .expect("sentinel input");
        assert!(session.audio_settings().selected_input_id.is_none());
        session
            .set_output_device(Some("unplugged-spk".to_string()))
            .expect("pin output");
        assert_eq!(
            session.audio_settings().selected_output_id.as_deref(),
            Some("unplugged-spk")
        );
        let _ = session.reconcile_audio_devices();
        assert!(session.audio_settings().selected_output_id.is_none());
    }

    #[test]
    fn audio_bitrate_defaults_clamping_and_post_vad_agc_hi_res_bypass() {
        let mut settings = AudioSettings::default();
        assert_eq!(settings.audio_bitrate_bps, 128_000);
        assert!(!settings.hi_res_audio);
        assert!(settings.auto_gain_control);
        assert!(settings.effective_post_vad_agc());
        assert!(!settings.is_post_vad_agc_bypassed());

        assert_eq!(format_bitrate_tier_label(128_000), "128 kbps (Default)");
        assert_eq!(format_bitrate_tier_label(320_000), "320 kbps");
        assert_eq!(settings.set_audio_bitrate_bps(1_000), 12_000);
        assert_eq!(settings.set_audio_bitrate_bps(999_999), 510_000);
        let custom_tiers = selectable_bitrate_tiers_bps(160_000);
        assert!(custom_tiers.contains(&128_000));
        assert!(custom_tiers.contains(&160_000));
        assert!(custom_tiers.windows(2).all(|w| w[0] < w[1]));

        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        assert_eq!(
            session.set_audio_bitrate_bps(256_000).expect("bps"),
            256_000
        );
        assert_eq!(session.audio_settings().audio_bitrate_bps, 256_000);
        session.set_hi_res_audio(true).expect("hi-res on");
        assert!(session.audio_settings().is_post_vad_agc_bypassed());
        assert!(!session.audio_settings().effective_post_vad_agc());
        assert!(session.audio_settings().auto_gain_control);

        session.set_auto_gain_control(false).expect("agc off");
        assert!(!session.audio_settings().auto_gain_control);
        session.set_hi_res_audio(false).expect("hi-res off");
        assert!(!session.audio_settings().effective_post_vad_agc());
        session.set_auto_gain_control(true).expect("agc on");
        assert!(session.audio_settings().effective_post_vad_agc());
    }

    #[test]
    fn audio_role_defaults_hires_bypass_join_sync_and_redacted_readout() {
        let defaults = AudioSettings::default();
        assert_eq!(defaults.audio_role, AudioRole::NonDuckingMedia);
        assert!(defaults.effective_echo_cancellation());
        assert!(!defaults.is_echo_cancellation_bypassed());

        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let init_snap = session.snapshot();
        assert_eq!(init_snap.audio_role, AudioRole::NonDuckingMedia);
        assert_eq!(
            init_snap.audio_role_status.active_aec_mode,
            ActiveAecMode::None
        );
        let init_readout = describe_audio_role_status(
            &init_snap.audio_settings,
            &init_snap.audio_role_status,
            false,
        );
        assert!(init_readout.controls_enabled);
        assert!(!init_readout.is_warning);
        assert!(init_readout
            .backend_label
            .contains("WebRTC software AEC3 (non-ducking when connected)"));

        // Prepare ahead of join syncs audio role without connecting hardware.
        session.prepare_audio_for_join().expect("prep");
        assert_eq!(
            session.audio_settings().audio_role,
            AudioRole::NonDuckingMedia
        );

        // Hi-Res bypasses echo cancellation truthfully even if backend status were stale.
        session.set_hi_res_audio(true).expect("hi-res on");
        assert!(session.audio_settings().is_echo_cancellation_bypassed());
        assert!(!session.audio_settings().effective_echo_cancellation());
        let hi_res_snap = session.snapshot();
        assert_eq!(
            hi_res_snap.audio_role_status.active_aec_mode,
            ActiveAecMode::None
        );
        assert!(!hi_res_snap.audio_role_status.effective_echo_cancellation);
        let stale_status = AudioRoleStatus {
            audio_role: AudioRole::NonDuckingMedia,
            applied_mechanism: "linux_pre_adm_env".to_string(),
            linux_pre_adm_env_applied: true,
            windows_endpoint_pinned: false,
            active_aec_mode: ActiveAecMode::SoftwareAec3,
            effective_echo_cancellation: true,
        };
        let hi_res_readout =
            describe_audio_role_status(&hi_res_snap.audio_settings, &stale_status, true);
        assert!(!hi_res_readout.controls_enabled);
        assert_eq!(
            hi_res_readout.backend_label,
            "Bypassed (Hi-Res / Music Hi-Fi)"
        );
        assert!(!hi_res_readout.backend_label.contains("Software AEC3"));

        // Leaving Hi-Res restores truthful software AEC3 readout.
        session.set_hi_res_audio(false).expect("hi-res off");
        let active_readout =
            describe_audio_role_status(session.audio_settings(), &stale_status, true);
        assert!(active_readout.controls_enabled);
        assert!(!active_readout.is_warning);
        assert!(!active_readout.restart_required);
        assert_eq!(
            active_readout.backend_label,
            "Active backend: WebRTC software AEC3 (non-ducking)"
        );

        // User env override preserves warning styling without claiming non-ducking env applied.
        let override_status = AudioRoleStatus {
            applied_mechanism: "linux_pre_adm_env_user_override".to_string(),
            linux_pre_adm_env_applied: false,
            ..stale_status.clone()
        };
        let override_readout =
            describe_audio_role_status(session.audio_settings(), &override_status, true);
        assert!(override_readout.is_warning);
        assert!(!override_readout.restart_required);
        assert!(override_readout.env_status.contains("override preserved"));

        // Switching to OS System Call Mode after pre-ADM init flags restart_required.
        session
            .set_audio_role(AudioRole::SystemCallMode)
            .expect("switch to system call mode");
        let sys_snap = session.snapshot();
        assert_eq!(sys_snap.audio_role, AudioRole::SystemCallMode);
        assert_eq!(
            sys_snap.audio_role_status.audio_role,
            AudioRole::SystemCallMode
        );
        let post_adm_sys = AudioRoleStatus {
            audio_role: AudioRole::SystemCallMode,
            applied_mechanism: "system_call_mode".to_string(),
            linux_pre_adm_env_applied: true,
            windows_endpoint_pinned: false,
            active_aec_mode: ActiveAecMode::SoftwareAec3,
            effective_echo_cancellation: true,
        };
        let sys_readout = describe_audio_role_status(&sys_snap.audio_settings, &post_adm_sys, true);
        assert!(sys_readout.is_warning);
        assert!(sys_readout.restart_required);
        assert!(sys_readout.restart_hint.is_some());

        // Missing pre-ADM env when preferring NonDuckingMedia also flags restart_required.
        session
            .set_audio_role(AudioRole::NonDuckingMedia)
            .expect("back to non-ducking");
        let missing_env = AudioRoleStatus {
            audio_role: AudioRole::NonDuckingMedia,
            applied_mechanism: "linux_pre_adm_env_missing".to_string(),
            linux_pre_adm_env_applied: false,
            windows_endpoint_pinned: false,
            active_aec_mode: ActiveAecMode::SoftwareAec3,
            effective_echo_cancellation: true,
        };
        let missing_readout =
            describe_audio_role_status(session.audio_settings(), &missing_env, true);
        assert!(missing_readout.is_warning);
        assert!(missing_readout.restart_required);
        assert!(missing_readout.restart_hint.is_some());
    }

    #[test]
    fn messages_group_consecutive_senders_and_deduplicate_system_notices() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        session.append_system_message("root", "Connected");
        session.append_system_message("root", "Connected");
        assert_eq!(session.messages_for_channel("root").len(), 1);

        let mut m1 = session.send_local_message("root", "Hello").expect("m1");
        let mut m2 = session.send_local_message("root", "World").expect("m2");
        assert!(session.send_local_message("root", "   ").is_none());
        assert!(should_show_message_header(None, &m1));
        assert!(!should_show_message_header(Some(&m1), &m2));

        let sys = &session.messages_for_channel("root")[0];
        assert!(!should_show_message_header(None, sys));
        assert!(should_show_message_header(Some(sys), &m1));

        // Unifies `< 15 min` same-day merge and `>= 15 min` / day-prefix / DM splits.
        m1.timestamp_label = "10:00".to_string();
        m2.timestamp_label = "10:14".to_string();
        assert!(!should_show_message_header(Some(&m1), &m2));

        let mut m_gap = m2.clone();
        m_gap.timestamp_label = "10:15".to_string();
        assert!(should_show_message_header(Some(&m1), &m_gap));

        let mut m_prev_day = m1.clone();
        m_prev_day.timestamp_label = "Yesterday 23:55".to_string();
        let mut m_curr_day = m2.clone();
        m_curr_day.timestamp_label = "Today 00:02".to_string();
        assert!(should_show_message_header(Some(&m_prev_day), &m_curr_day));

        let mut m_direct_a = m1.clone();
        m_direct_a.is_direct = true;
        m_direct_a.direct_peer = Some("alice".to_string());
        let mut m_direct_b = m_direct_a.clone();
        m_direct_b.direct_peer = Some("bob".to_string());
        assert!(should_show_message_header(Some(&m1), &m_direct_a));
        assert!(should_show_message_header(Some(&m_direct_a), &m_direct_b));
    }

    #[test]
    fn tray_status_precedence_and_ping_badges() {
        assert_eq!(ping_quality_class(40), "ping-good");
        assert_eq!(ping_quality_class(125), "ping-good");
        assert_eq!(ping_quality_class(180), "ping-medium");
        assert_eq!(ping_quality_class(251), "ping-bad");
        assert_eq!(format_user_count(2, 0), ("2".to_string(), false));
        assert_eq!(format_user_count(8, 8), ("8/8".to_string(), true));

        let session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let mut snap = session.snapshot();
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Disconnected);
        let menu_hidden = derive_tray_menu_state(&snap, false);
        assert_eq!(menu_hidden.show_window_label, "Show Mumbo");
        assert!(!menu_hidden.show_audio_controls);

        snap.is_connected = true;
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Idle);

        // Strict post-VAD invariant: is_transmitting alone without connected voice
        // and open post-VAD gate MUST NOT show Speaking.
        snap.is_transmitting = true;
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Idle);

        snap.voice_state = VoiceConnectionState::Connected {
            room_name: "mumbo-root".to_string(),
        };
        snap.local_participants = vec![ParticipantState {
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            is_speaking: true,
            is_muted: false,
            is_deafened: false,
            is_local: true,
        }];
        snap.local_processor_active = true;
        snap.local_gate_open = true;
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Speaking);

        // Loopback active strictly suppresses Speaking.
        snap.loopback.mode = crate::voice::LoopbackMode::Local;
        snap.loopback.uplink_paused = true;
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Idle);
        snap.loopback = crate::voice::LoopbackState::default();

        snap.is_muted = true;
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Muted);

        snap.is_deafened = true;
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Deafened);
        let menu_shown = derive_tray_menu_state(&snap, true);
        assert_eq!(menu_shown.show_window_label, "Hide Mumbo");
        assert!(menu_shown.show_audio_controls);
        assert!(menu_shown.is_deafened);
        assert!(menu_shown.is_muted);

        // Reset local mute/deafen and verify server_muted / server_deafened gating
        // from snapshot.presence matching snapshot.local_identity (and active channel).
        snap.is_muted = false;
        snap.is_deafened = false;
        snap.local_identity = Some("alice".to_string());
        snap.active_channel_id = Some("root".to_string());
        let speaking_alice = vec![ParticipantSpeakingState {
            identity: "alice".to_string(),
            is_local: true,
            is_speaking: true,
            is_muted: false,
            is_deafened: false,
        }];
        let silent_alice = vec![ParticipantSpeakingState {
            identity: "alice".to_string(),
            is_local: true,
            is_speaking: false,
            is_muted: false,
            is_deafened: false,
        }];
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Speaking);
        assert_eq!(
            derive_tray_status_from_speaking(&snap, true, &speaking_alice),
            TrayVoiceStatus::Speaking
        );
        assert_eq!(
            derive_tray_status_from_speaking(&snap, false, &silent_alice),
            TrayVoiceStatus::Idle
        );

        // Remote-only speaking delta keeps tray Idle when local is silent.
        let remote_speaking = vec![
            silent_alice[0].clone(),
            ParticipantSpeakingState {
                identity: "bob".to_string(),
                is_local: false,
                is_speaking: true,
                is_muted: false,
                is_deafened: false,
            },
        ];
        assert_eq!(
            derive_tray_status_from_speaking(&snap, false, &remote_speaking),
            TrayVoiceStatus::Idle
        );

        // Server-muted remote peer must not affect local status.
        snap.presence = vec![PresenceParticipant {
            identity: "bob".to_string(),
            display_name: "Bob".to_string(),
            channel_id: "root".to_string(),
            room_name: "mumbo-root".to_string(),
            is_muted: true,
            server_muted: true,
            server_deafened: true,
            joined_at: "2026-12-25T00:00:00Z".to_string(),
        }];
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Speaking);

        // Server-muted local user overrides Speaking.
        snap.presence.push(PresenceParticipant {
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            channel_id: "root".to_string(),
            room_name: "mumbo-root".to_string(),
            is_muted: false,
            server_muted: true,
            server_deafened: false,
            joined_at: "2026-12-25T00:00:00Z".to_string(),
        });
        assert!(!is_local_speaking(&snap));
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Muted);
        assert_eq!(
            derive_tray_status_from_speaking(&snap, true, &speaking_alice),
            TrayVoiceStatus::Muted
        );
        let menu_server_muted = derive_tray_menu_state(&snap, true);
        assert!(menu_server_muted.is_muted);
        assert!(!menu_server_muted.is_deafened);

        // Server-deafened local user overrides Muted and Speaking.
        snap.presence[1].server_deafened = true;
        assert!(!is_local_speaking(&snap));
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Deafened);
        assert_eq!(
            derive_tray_status_from_speaking(&snap, true, &speaking_alice),
            TrayVoiceStatus::Deafened
        );
        let menu_server_deafened = derive_tray_menu_state(&snap, true);
        assert!(menu_server_deafened.is_muted);
        assert!(menu_server_deafened.is_deafened);

        // Local ParticipantState mute/deafen flags also gate SpeakingOnly helper.
        snap.presence.clear();
        let muted_local_delta = vec![ParticipantSpeakingState {
            identity: "alice".to_string(),
            is_local: true,
            is_speaking: true,
            is_muted: true,
            is_deafened: false,
        }];
        assert_eq!(
            derive_tray_status_from_speaking(&snap, true, &muted_local_delta),
            TrayVoiceStatus::Muted
        );
        let deafened_local_delta = vec![ParticipantSpeakingState {
            identity: "alice".to_string(),
            is_local: true,
            is_speaking: true,
            is_muted: false,
            is_deafened: true,
        }];
        assert_eq!(
            derive_tray_status_from_speaking(&snap, true, &deafened_local_delta),
            TrayVoiceStatus::Deafened
        );

        // Zero-allocation tooltip matcher mirrors format_tray_tooltip.
        let tip_with_server = format_tray_tooltip(Some("Mumbo (Dev)"), TrayVoiceStatus::Speaking);
        assert_eq!(tip_with_server, "Mumbo — Mumbo (Dev) (Speaking)");
        assert!(tray_tooltip_matches(
            &tip_with_server,
            Some("Mumbo (Dev)"),
            TrayVoiceStatus::Speaking
        ));
        assert!(!tray_tooltip_matches(
            &tip_with_server,
            Some("Mumbo (Dev)"),
            TrayVoiceStatus::Idle
        ));
        let tip_no_server = format_tray_tooltip(None, TrayVoiceStatus::Disconnected);
        assert_eq!(tip_no_server, "Mumbo — Disconnected");
        assert!(tray_tooltip_matches(
            &tip_no_server,
            None,
            TrayVoiceStatus::Disconnected
        ));
    }

    #[test]
    fn channel_participant_count_deduplicates_local_and_presence() {
        let session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let mut snap = session.snapshot();
        snap.active_channel_id = Some("lobby".to_string());
        snap.presence = vec![
            PresenceParticipant {
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                channel_id: "lobby".to_string(),
                room_name: "mumbo-lobby".to_string(),
                is_muted: false,
                server_muted: false,
                server_deafened: false,
                joined_at: "2026-12-25T00:00:00Z".to_string(),
            },
            PresenceParticipant {
                identity: "bob".to_string(),
                display_name: "Bob".to_string(),
                channel_id: "lobby".to_string(),
                room_name: "mumbo-lobby".to_string(),
                is_muted: false,
                server_muted: false,
                server_deafened: false,
                joined_at: "2026-12-25T00:00:00Z".to_string(),
            },
        ];
        snap.local_participants = vec![ParticipantState {
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            is_speaking: true,
            is_muted: false,
            is_deafened: false,
            is_local: true,
        }];
        assert_eq!(snap.channel_participant_count("lobby"), 2);
        assert_eq!(snap.channel_participant_count("other"), 0);
    }

    #[test]
    fn ptt_session_handles_focus_loss_disconnect_mute_and_mode_change() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo PTT","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
            json_resp(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-ptt","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#,
            ),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        session
            .connect(ServerBookmark::default_local())
            .expect("connect");
        session.join_channel("root").expect("join");
        session.set_transmit_mode(TransmitMode::PushToTalk);

        // Window-focus fallback releases PTT when window loses focus.
        session.set_ptt_backend(PttBackend::WindowFocusFallback);
        session
            .handle_ptt_key_event(PttSource::WindowFocus, true)
            .expect("press");
        assert!(session.is_transmitting());
        session.handle_window_focus_lost().expect("focus lost");
        assert!(!session.is_transmitting());

        // Global Wayland portal hold stays active across focus loss.
        session.set_ptt_backend(PttBackend::WaylandPortal);
        session
            .handle_ptt_key_event(PttSource::GlobalPortal, true)
            .expect("portal press");
        assert!(session.is_transmitting());
        session.handle_window_focus_lost().expect("focus lost");
        assert!(session.is_transmitting());

        // Switching back to VAD forces PTT release.
        session.set_transmit_mode(TransmitMode::VoiceActivity);
        assert!(!session.is_transmitting());

        // Muting forces PTT release.
        session.set_transmit_mode(TransmitMode::PushToTalk);
        session
            .handle_ptt_key_event(PttSource::GlobalPortal, true)
            .expect("portal press 2");
        assert!(session.is_transmitting());
        assert!(session.toggle_mute().expect("mute"));
        assert!(!session.is_transmitting());
        assert!(!session.toggle_mute().expect("unmute"));
        assert!(!session.is_transmitting());

        // Disconnect forces PTT release.
        session
            .handle_ptt_key_event(PttSource::GlobalPortal, true)
            .expect("portal press 3");
        assert!(session.is_transmitting());
        session.disconnect().expect("disconnect");
        assert!(!session.is_transmitting());
    }

    #[test]
    fn post_vad_local_speaking_blocks_pre_vad_and_loopback() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo VAD","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
            json_resp(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-vad","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#,
            ),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        // Cold start: disconnected, not speaking.
        let snap = session.snapshot();
        assert!(!snap.local_speaking);
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Disconnected);

        session
            .connect(ServerBookmark::default_local())
            .expect("connect");
        session.join_channel("root").expect("join");

        // Gate closed -> never speaking even if transmitting.
        session.set_local_gate_state(true, false);
        session.set_push_to_talk_active(true).expect("tx");
        let snap = session.snapshot();
        assert!(!snap.local_speaking);
        assert!(!snap.local_participants[0].is_speaking);
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Idle);

        // Processor inactive -> never speaking even if gate open.
        session.set_local_gate_state(false, true);
        let snap = session.snapshot();
        assert!(!snap.local_speaking);
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Idle);

        // Processor active + open post-VAD gate -> speaking!
        session.set_local_gate_state(true, true);
        let snap = session.snapshot();
        assert!(snap.local_speaking);
        assert!(snap.local_participants[0].is_speaking);
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Speaking);

        // Loopback active strictly suppresses speaking.
        session.set_loopback_local(true).expect("loopback");
        let snap = session.snapshot();
        assert!(!snap.local_speaking);
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Idle);
        session.stop_loopback().expect("stop loopback");

        // PTT mode requires active hold even when gate is open.
        session.set_transmit_mode(TransmitMode::PushToTalk);
        session.set_local_gate_state(true, true);
        let snap = session.snapshot();
        assert!(!snap.ptt_active);
        assert!(!snap.local_speaking);

        session.set_push_to_talk_active(true).expect("hold ptt");
        let snap = session.snapshot();
        assert!(snap.ptt_active);
        assert!(snap.local_speaking);
        assert_eq!(derive_tray_status(&snap), TrayVoiceStatus::Speaking);
    }

    #[test]
    fn preferences_and_mixer_navigation_manage_mic_preview_leases() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo Nav","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
            json_resp(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-nav","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#,
            ),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));

        // Cold start invariants.
        assert_eq!(session.workspace_page(), WorkspacePage::Channels);
        assert_eq!(session.preferences_tab(), None);
        assert!(!session.is_local_mic_preview_active());
        assert_eq!(session.local_mic_preview_level(), 0.0);

        // Opening Preferences on General keeps mic strictly idle.
        session.open_preferences(PreferencesTab::General);
        assert_eq!(session.preferences_tab(), Some(PreferencesTab::General));
        assert!(!session.is_local_mic_preview_active());

        // Switching to Audio acquires the preview lease (count = 1).
        session.set_preferences_tab(PreferencesTab::Audio);
        assert_eq!(session.preferences_tab(), Some(PreferencesTab::Audio));
        assert!(session.is_local_mic_preview_active());

        // Idempotent re-selection of Audio must not leak extra leases.
        session.set_preferences_tab(PreferencesTab::Audio);
        assert!(session.is_local_mic_preview_active());

        // Switching to About releases the Audio tab preview lease (count = 0).
        session.set_preferences_tab(PreferencesTab::About);
        assert_eq!(session.preferences_tab(), Some(PreferencesTab::About));
        assert!(!session.is_local_mic_preview_active());

        // Opening Preferences directly on About keeps mic preview idle.
        session.close_preferences();
        session.open_preferences(PreferencesTab::About);
        assert_eq!(session.preferences_tab(), Some(PreferencesTab::About));
        assert!(!session.is_local_mic_preview_active());

        // Re-entering Audio reacquires the preview lease (count = 1).
        session.set_preferences_tab(PreferencesTab::Audio);
        assert_eq!(session.preferences_tab(), Some(PreferencesTab::Audio));
        assert!(session.is_local_mic_preview_active());

        // Opening standalone Audio Mixer while Audio tab is open adds lease (count = 2).
        session.open_audio_mixer();
        assert_eq!(session.workspace_page(), WorkspacePage::AudioMixer);
        assert!(session.is_local_mic_preview_active());

        // Closing Preferences releases one lease; Mixer keeps preview active (count = 1).
        session.close_preferences();
        assert_eq!(session.preferences_tab(), None);
        assert!(session.is_local_mic_preview_active());

        // Closing Audio Mixer releases the final lease (count = 0).
        session.close_audio_mixer();
        assert_eq!(session.workspace_page(), WorkspacePage::Channels);
        assert!(!session.is_local_mic_preview_active());
        assert_eq!(session.local_mic_preview_level(), 0.0);

        // Joining voice force-stops any active preview lease before connect.
        session
            .connect(ServerBookmark::default_local())
            .expect("connect");
        session.open_audio_mixer();
        assert!(session.is_local_mic_preview_active());
        session.join_channel("root").expect("join");
        assert!(!session.is_local_mic_preview_active());
        assert_eq!(session.local_mic_preview_level(), 0.0);
    }

    #[test]
    fn mixer_track_controls_clamp_gain_and_toggle_mute_bypass() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let badges: Vec<&str> = session.mixer_tracks().iter().map(|t| t.badge).collect();
        assert_eq!(badges, vec!["IN", "MON", "M1", "M2"]);

        assert_eq!(session.set_mixer_track_gain(0, 2.5), 2.0);
        assert_eq!(session.set_mixer_track_gain(0, -1.0), 0.0);
        assert_eq!(session.set_mixer_track_gain(0, f64::NAN), 1.0);
        assert_eq!(session.set_mixer_track_gain(1, 1.35), 1.35);

        session.set_mixer_track_muted(1, true);
        session.set_mixer_track_bypassed(2, true);
        assert!(session.mixer_tracks()[1].muted);
        assert!(session.mixer_tracks()[2].bypassed);

        session.select_mixer_track(3);
        assert_eq!(session.selected_mixer_track(), 3);
        session.select_mixer_track(99);
        assert_eq!(session.selected_mixer_track(), 3);
    }

    #[test]
    fn join_token_lifecycle_and_pending_attachment_queue() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        assert!(session.active_join_token().is_none());

        let token1 = mumbo_core::JoinTokenResponse {
            url: "ws://127.0.0.1:7880".to_string(),
            token: "jwt-channel-1".to_string(),
            channel_id: "ch-1".to_string(),
            room_name: "mumbo-ch-1".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            audio_profile: None,
            audio_preset: None,
            allow_screen_share: true,
            allow_video: true,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-25T00:00:00Z".to_string(),
            audio_mix: None,
        };
        session
            .apply_join_token("ch-1", &token1)
            .expect("join ch-1");
        assert_eq!(session.active_join_token(), Some("jwt-channel-1"));

        // Switching channel replaces the token cleanly.
        let token2 = mumbo_core::JoinTokenResponse {
            token: "jwt-channel-2".to_string(),
            channel_id: "ch-2".to_string(),
            room_name: "mumbo-ch-2".to_string(),
            ..token1.clone()
        };
        session
            .apply_join_token("ch-2", &token2)
            .expect("join ch-2");
        assert_eq!(session.active_join_token(), Some("jwt-channel-2"));

        // Leave clears token immediately.
        session.leave_channel().expect("leave");
        assert!(session.active_join_token().is_none());

        // Re-join and verify disconnect clears token + pending queue + metadata.
        session.apply_join_token("ch-1", &token1).expect("re-join");
        let valid_id = "att_0123456789abcdef0123456789abcdef";
        session.record_attachment_metadata(AttachmentResponse {
            id: valid_id.to_string(),
            mime_type: "image/jpeg".to_string(),
            width: 1200,
            height: 800,
            size_bytes: 54321,
            url: format!("/api/v1/attachments/{valid_id}?variant=original"),
            thumb_url: format!("/api/v1/attachments/{valid_id}?variant=thumb"),
            is_hdr: Some(true),
            hdr_format: Some("gain_map_jpeg".to_string()),
            media_kind: Some("live_photo".to_string()),
            live_video_mime_type: Some("video/mp4".to_string()),
            live_video_size_bytes: Some(12345),
            live_video_etag: Some("\"lv1\"".to_string()),
            live_video_duration_ms: Some(1800),
            live_video_url: Some(format!("/api/v1/attachments/{valid_id}?variant=live_video")),
            created_at: "2026-12-25T00:00:00Z".to_string(),
            expires_at: None,
        });
        assert!(session.attachment_metadata(valid_id).is_some());

        // Enforce MAX_ATTACHMENTS_PER_MESSAGE = 10 cap.
        for i in 0..MAX_ATTACHMENTS_PER_MESSAGE {
            session
                .enqueue_pending_attachment(PendingAttachmentItem::preparing(
                    format!("p-{i}"),
                    format!("img-{i}.png"),
                ))
                .expect("enqueue within limit");
        }
        assert!(session
            .enqueue_pending_attachment(PendingAttachmentItem::preparing("p-overflow", "x.png"))
            .is_err());

        session.set_pending_attachment_status(
            "p-0",
            PendingAttachmentStatus::Ready {
                attachment_id: valid_id.to_string(),
            },
        );
        assert_eq!(session.ready_pending_attachment_ids(), vec![valid_id]);

        // Image-only message (empty body) succeeds when valid attachment IDs are present.
        let msg = session
            .send_local_message_with_attachments(
                "ch-1",
                "   ",
                vec![valid_id.to_string(), "invalid-id".to_string()],
            )
            .expect("image-only message");
        assert_eq!(msg.body, "");
        assert_eq!(msg.attachment_ids, vec![valid_id.to_string()]);
        assert!(session
            .send_local_message_with_attachments("ch-1", "   ", vec!["invalid".to_string()])
            .is_none());

        assert!(session.remove_pending_attachment("p-1"));
        assert_eq!(session.pending_attachments().len(), 9);

        session.disconnect().expect("disconnect");
        assert!(session.active_join_token().is_none());
        assert!(session.pending_attachments().is_empty());
        assert!(session.attachment_metadata(valid_id).is_none());
    }

    #[test]
    fn channel_switch_latest_wins_a_to_b_to_c_and_non_blocking_refresh() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo Switch","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"ch-a","channel_count":3}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[
                    {"id":"ch-a","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"mumbo-lobby","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"ch-b","parent_id":"ch-a","name":"Studio A","description":"","position":1,"max_users":0,"room_name":"mumbo-studio-a","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"ch-c","parent_id":"ch-a","name":"Voice Lounge","description":"","position":2,"max_users":0,"room_name":"mumbo-voice-lounge","created_at":"2026-12-24T00:00:00Z"}
                ]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        session
            .connect(ServerBookmark::default_local())
            .expect("connect");

        let make_token = |id: &str, room: &str, tok: &str| mumbo_core::JoinTokenResponse {
            url: "ws://127.0.0.1:7880".to_string(),
            token: tok.to_string(),
            channel_id: id.to_string(),
            room_name: room.to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            audio_profile: None,
            audio_preset: None,
            allow_screen_share: true,
            allow_video: true,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-25T00:00:00Z".to_string(),
            audio_mix: None,
        };

        // Rapid clicks A -> B -> C: monotonic generation, only C stays current.
        let gen_a = session.begin_channel_switch("ch-a");
        assert_eq!(
            session.snapshot().switch_status.phase,
            ChannelSwitchPhase::RequestingToken
        );
        assert_eq!(
            session.snapshot().switch_target_display_name(),
            Some("Lobby")
        );

        let gen_b = session.begin_channel_switch("ch-b");
        let gen_c = session.begin_channel_switch("ch-c");
        assert!(gen_a < gen_b && gen_b < gen_c);
        assert!(!session.is_switch_generation_current(gen_a));
        assert!(!session.is_switch_generation_current(gen_b));
        assert!(session.is_switch_generation_current(gen_c));
        assert_eq!(
            session.snapshot().switch_target_display_name(),
            Some("Voice Lounge")
        );

        // Background channel/presence refresh never clears or blocks active switch.
        session.set_refreshing(true);
        assert!(session.snapshot().is_refreshing);
        session.apply_refreshed_channels(session.channels().to_vec());
        session.apply_refreshed_presence(vec![PresenceParticipant {
            identity: "bob".to_string(),
            display_name: "Bob".to_string(),
            channel_id: "ch-b".to_string(),
            room_name: "mumbo-studio-a".to_string(),
            is_muted: false,
            server_muted: false,
            server_deafened: false,
            joined_at: "2026-12-24T00:01:00Z".to_string(),
        }]);
        session.set_refreshing(false);
        assert!(session.is_switch_generation_current(gen_c));
        assert_eq!(
            session.snapshot().switch_status.phase,
            ChannelSwitchPhase::RequestingToken
        );

        // Stale tokens and stale failures are discarded silently.
        assert!(!session
            .apply_join_token_for_generation(
                gen_a,
                "ch-a",
                &make_token("ch-a", "mumbo-lobby", "jwt-a")
            )
            .expect("stale A ignored"));
        assert!(!session.fail_channel_switch(gen_b, "stale timeout"));
        assert!(session.active_channel_id().is_none());
        assert!(session.active_join_token().is_none());

        // Latest generation C commits and exposes human-readable display name.
        assert!(session
            .apply_join_token_for_generation(
                gen_c,
                "ch-c",
                &make_token("ch-c", "mumbo-voice-lounge", "jwt-c")
            )
            .expect("commit C"));
        assert_eq!(session.active_channel_id(), Some("ch-c"));
        assert_eq!(session.active_join_token(), Some("jwt-c"));
        let toast = session.take_latest_toast().expect("toast");
        assert!(toast.message.contains("Voice Lounge"));
        assert!(!toast.message.contains("mumbo-voice-lounge"));
    }

    #[test]
    fn voice_poll_delta_returns_switch_progress_only_and_skips_noop_writes() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Mumbo Switch","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"ch-a","channel_count":2}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[
                    {"id":"ch-a","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"mumbo-lobby","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"ch-b","parent_id":"ch-a","name":"Studio A","description":"","position":1,"max_users":0,"room_name":"mumbo-studio-a","created_at":"2026-12-24T00:00:00Z"}
                ]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
        ]);
        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        session
            .connect(ServerBookmark::default_local())
            .expect("connect");

        // Duplicate begin_channel_switch on the same RequestingToken target is a no-op.
        let gen1 = session.begin_channel_switch("ch-b");
        let ts1 = session.switch_status().updated_at_ms;
        let gen1_dup = session.begin_channel_switch("ch-b");
        assert_eq!(gen1_dup, gen1);
        assert_eq!(session.switch_status().updated_at_ms, ts1);

        let base = session.voice_poll_telemetry();

        // Sub-percent noise or updated_at_ms-only changes emit Unchanged.
        let mut noop_next = base.clone();
        noop_next.switch_status.progress += 0.001;
        noop_next.switch_status.updated_at_ms = ts1.saturating_add(50);
        assert_eq!(base.diff(&noop_next), VoicePollDelta::Unchanged);

        // Quantized progress milestone change stays strictly SwitchProgressOnly.
        let mut pct_next = base.clone();
        pct_next.switch_status.progress = SWITCH_PROGRESS_TOKEN_RECEIVED;
        assert!(matches!(
            base.diff(&pct_next),
            VoicePollDelta::SwitchProgressOnly(ref st)
                if st.phase == ChannelSwitchPhase::RequestingToken
                    && quantized_switch_progress_pct(st.progress) == 28
        ));

        // In-flight phase transition on the same generation/target is SwitchProgressOnly.
        let mut phase_next = base.clone();
        phase_next.switch_status.phase = ChannelSwitchPhase::ConnectingMedia;
        phase_next.switch_status.progress = SWITCH_PROGRESS_CONNECTING;
        assert!(matches!(
            base.diff(&phase_next),
            VoicePollDelta::SwitchProgressOnly(ref st)
                if st.phase == ChannelSwitchPhase::ConnectingMedia
        ));

        // Simultaneous speaking + progress falls back to SnapshotRequired so neither drops.
        let mut both_next = pct_next.clone();
        both_next.local_speaking = true;
        assert_eq!(base.diff(&both_next), VoicePollDelta::SnapshotRequired);

        // Structural switch transitions still require a snapshot.
        let mut ready_next = phase_next.clone();
        ready_next.switch_status.phase = ChannelSwitchPhase::Ready;
        ready_next.switch_status.progress = 1.0;
        assert_eq!(base.diff(&ready_next), VoicePollDelta::SnapshotRequired);

        let mut failed_next = phase_next.clone();
        failed_next.switch_status.phase = ChannelSwitchPhase::Failed;
        failed_next.switch_status.error = Some("network timeout".to_string());
        assert_eq!(base.diff(&failed_next), VoicePollDelta::SnapshotRequired);

        let mut superseded_next = pct_next.clone();
        superseded_next.switch_status.switch_generation = gen1 + 1;
        assert_eq!(
            base.diff(&superseded_next),
            VoicePollDelta::SnapshotRequired
        );

        // Silent no-op live, presence, and DM conversation refreshes return false
        // without bumping event_sequence_applied.
        let live_resp = ChannelLiveResponse {
            channel_id: "ch-a".to_string(),
            room_name: "mumbo-lobby".to_string(),
            e2ee_enabled: false,
            whip_available: true,
            max_concurrent_streams: 2,
            active_count: 0,
            streams: Vec::new(),
            voice_node_id: None,
            stream_node_id: None,
            stream_node_region: None,
            stream_split: false,
        };
        assert!(session.apply_channel_live_response(live_resp.clone()));
        assert!(!session.apply_channel_live_response(live_resp));

        assert!(!session.apply_refreshed_presence_if_changed(Vec::new()));
        let seq_before = session.event_sequence_applied();
        let dm_gen = session.direct_conversations_mutation_generation();
        assert!(!session.apply_direct_conversations_snapshot(Vec::new(), dm_gen));
        assert_eq!(session.event_sequence_applied(), seq_before);
    }

    #[test]
    fn deferred_post_join_queue_waits_for_deadline_and_cancels_on_supersede_or_disconnect() {
        assert!((250..=300).contains(&POST_JOIN_DEFERRED_REFRESH_DELAY_MS));
        let mut queue = DeferredPostJoinQueue::new();
        let scope_a = DeferredPostJoinScope {
            switch_generation: 1,
            connection_epoch: 10,
            session_scope_generation: 20,
        };

        assert!(queue.schedule(
            scope_a,
            1_000,
            POST_JOIN_DEFERRED_REFRESH_DELAY_MS,
            vec![
                DeferredPostJoinTask::LiveStreams {
                    channel_id: "ch-a".to_string(),
                },
                DeferredPostJoinTask::ReadCursors {
                    channel_id: "ch-a".to_string(),
                },
            ],
        ));
        // Merging additional unique tasks under the same scope reuses the armed timer.
        assert!(!queue.schedule(
            scope_a,
            1_020,
            POST_JOIN_DEFERRED_REFRESH_DELAY_MS,
            vec![
                DeferredPostJoinTask::ReadCursors {
                    channel_id: "ch-a".to_string(),
                },
                DeferredPostJoinTask::DirectConversations,
                DeferredPostJoinTask::PresenceRefresh,
            ],
        ));
        assert!(queue.take_ready(1_100, scope_a).is_empty());
        assert!(queue
            .take_ready(1_000 + POST_JOIN_DEFERRED_REFRESH_DELAY_MS - 1, scope_a)
            .is_empty());
        assert!(queue.has_pending());

        let ready = queue.take_ready(1_000 + POST_JOIN_DEFERRED_REFRESH_DELAY_MS, scope_a);
        assert_eq!(ready.len(), 4);
        assert!(!queue.has_pending());

        // Superseding switch_generation drops pending work and rejects response commit.
        assert!(queue.schedule(
            scope_a,
            2_000,
            POST_JOIN_DEFERRED_REFRESH_DELAY_MS,
            vec![DeferredPostJoinTask::PresenceRefresh],
        ));
        let scope_b = DeferredPostJoinScope {
            switch_generation: 2,
            ..scope_a
        };
        assert!(!DeferredPostJoinQueue::can_commit_response(
            scope_a, scope_b
        ));
        assert!(queue.take_ready(3_000, scope_b).is_empty());
        assert!(!queue.has_pending());

        // Disconnect (epoch/scope bump) rejects stale work and cancel_all clears queue.
        assert!(queue.schedule(
            scope_b,
            3_000,
            POST_JOIN_DEFERRED_REFRESH_DELAY_MS,
            vec![DeferredPostJoinTask::DirectConversations],
        ));
        let scope_disconnected = DeferredPostJoinScope {
            connection_epoch: 11,
            session_scope_generation: 21,
            ..scope_b
        };
        assert!(!DeferredPostJoinQueue::can_commit_response(
            scope_b,
            scope_disconnected
        ));
        assert!(queue.cancel_if_stale(scope_disconnected));
        assert!(!queue.has_pending());

        assert!(queue.schedule(
            scope_disconnected,
            4_000,
            POST_JOIN_DEFERRED_REFRESH_DELAY_MS,
            vec![DeferredPostJoinTask::LiveStreams {
                channel_id: "ch-b".to_string(),
            }],
        ));
        assert!(queue.cancel_all());
        assert!(!queue.has_pending());
    }

    #[test]
    fn teardown_paths_cancel_switch_clear_token_and_disconnect() {
        let http = QueueTransport::new(vec![
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Server 1","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":2}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[
                    {"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"},
                    {"id":"room","parent_id":"root","name":"Studio A","description":"","position":1,"max_users":0,"room_name":"mumbo-studio-a","created_at":"2026-12-24T00:00:00Z"}
                ]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
            // Second server connect
            json_resp(200, r#"{"status":"ok"}"#),
            json_resp(
                200,
                r#"{"name":"Server 2","version":"0.1.0","protocol_version":"1","livekit_url":"wss://s2.example.com","root_channel_id":"root2","channel_count":1}"#,
            ),
            json_resp(
                200,
                r#"{"channels":[{"id":"root2","parent_id":null,"name":"Root 2","description":"","position":0,"max_users":0,"room_name":"mumbo-root-2","created_at":"2026-12-24T00:00:00Z"}]}"#,
            ),
            json_resp(200, r#"{"participants":[]}"#),
        ]);

        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        session
            .connect(ServerBookmark::default_local())
            .expect("connect server 1");

        let token = mumbo_core::JoinTokenResponse {
            url: "ws://127.0.0.1:7880".to_string(),
            token: "jwt-room-secret".to_string(),
            channel_id: "room".to_string(),
            room_name: "mumbo-studio-a".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            audio_profile: None,
            audio_preset: None,
            allow_screen_share: true,
            allow_video: true,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-25T00:00:00Z".to_string(),
            audio_mix: None,
        };

        // 1. leave_channel cancels in-flight switch, clears token, disconnects.
        session.apply_join_token("room", &token).expect("join");
        let gen1 = session.begin_channel_switch("root");
        session.leave_channel().expect("leave");
        assert!(!session.is_switch_generation_current(gen1));
        assert!(session.active_join_token().is_none());
        assert!(session.active_channel_id().is_none());
        assert_eq!(
            session.snapshot().switch_status.phase,
            ChannelSwitchPhase::Idle
        );

        // 2. apply_deleted_channel on active channel cancels switch & clears token.
        session.apply_join_token("room", &token).expect("re-join");
        let gen2 = session.begin_channel_switch("root");
        let remaining = vec![session.channels()[0].clone()];
        session
            .apply_deleted_channel("room", remaining)
            .expect("delete active");
        assert!(!session.is_switch_generation_current(gen2));
        assert!(session.active_join_token().is_none());
        assert!(session.active_channel_id().is_none());
        assert_eq!(
            session.snapshot().switch_status.phase,
            ChannelSwitchPhase::Idle
        );

        // 3. Server switch (apply_connected) cancels switch & clears token.
        session.apply_join_token("root", &token).expect("join root");
        let gen3 = session.begin_channel_switch("root");
        session
            .connect(ServerBookmark {
                id: "s2".to_string(),
                name: "S2".to_string(),
                base_url: "http://127.0.0.1:8081".to_string(),
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                auth_mode: BookmarkAuthMode::Guest,
                saved_username: None,
                remember_password: false,
            })
            .expect("switch server");
        assert!(!session.is_switch_generation_current(gen3));
        assert!(session.active_join_token().is_none());
        assert!(session.active_channel_id().is_none());
        assert_eq!(
            session.snapshot().switch_status.phase,
            ChannelSwitchPhase::Idle
        );

        // 4. disconnect() cancels switch & clears token.
        let gen4 = session.begin_channel_switch("root2");
        session.disconnect().expect("disconnect");
        assert!(!session.is_switch_generation_current(gen4));
        assert!(session.active_join_token().is_none());
        assert_eq!(
            session.snapshot().switch_status.phase,
            ChannelSwitchPhase::Idle
        );

        // 5. Status redaction never leaks JWTs.
        let fake_jwt =
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyMSJ9.c2lnbmF0dXJlMTIzNDU2";
        let gen5 = session.begin_channel_switch("root2");
        assert!(session.fail_channel_switch(
            gen5,
            &format!("token={fake_jwt} wss://a:b@example.com/rtc?access_token={fake_jwt}")
        ));
        let dbg = format!("{:?}", session.snapshot().switch_status);
        assert!(!dbg.contains(fake_jwt));
        assert!(!dbg.contains("a:b@"));
    }

    #[test]
    fn live_streams_sse_ephemeral_whip_zeroization_and_error_mapping() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let token = mumbo_core::JoinTokenResponse {
            url: "ws://127.0.0.1:7880".to_string(),
            token: "join-jwt-1".to_string(),
            channel_id: "studio".to_string(),
            room_name: "mumbo-studio".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            audio_profile: None,
            audio_preset: None,
            allow_screen_share: true,
            allow_video: true,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-25T00:00:00Z".to_string(),
            audio_mix: None,
        };
        session.apply_join_token("studio", &token).expect("join");

        // Store one-time WHIP session strictly in memory; never exposed in snapshot Debug.
        session.set_ephemeral_whip_session(
            CreateWhipIngressResponse {
                ingress_id: "IN_7".to_string(),
                channel_id: "studio".to_string(),
                room_name: "mumbo-studio".to_string(),
                participant_identity: "whip-alice".to_string(),
                owner_identity: "alice".to_string(),
                title: "OBS".to_string(),
                preset: LiveStreamPreset::Bypass,
                enable_transcoding: false,
                whip_url: "https://whip.demo.local/w".to_string(),
                stream_key: "super-secret-whip-key".to_string(),
                has_stream_key: true,
                status: crate::api::LiveStreamStatus::Pending,
                created_at: "2026-12-25T00:00:00Z".to_string(),
                idle_expires_at: None,
            },
            LiveStreamPreset::Bypass,
        );
        let snap = session.snapshot();
        assert!(snap.has_ephemeral_whip_session);
        let snap_dbg = format!("{snap:?}");
        assert!(!snap_dbg.contains("super-secret-whip-key"));
        assert!(!snap_dbg.contains("whip.demo.local"));

        // Direct wipe returns cleanup tuple and zeroes session.
        let cleanup = session.wipe_ephemeral_whip_session().expect("cleanup");
        assert_eq!(cleanup.0, "studio");
        assert_eq!(cleanup.1, "IN_7");
        assert_eq!(cleanup.2, "join-jwt-1");
        assert!(!session.snapshot().has_ephemeral_whip_session);

        // SSE lifecycle updates channel live counts.
        let live_stream = LiveStream {
            stream_id: "s1".to_string(),
            channel_id: "studio".to_string(),
            room_name: "mumbo-studio".to_string(),
            source: crate::api::LiveStreamSource::Whip,
            ingress_id: Some("IN_7".to_string()),
            participant_identity: "whip-alice".to_string(),
            owner_identity: Some("alice".to_string()),
            title: Some("OBS".to_string()),
            preset: Some(LiveStreamPreset::Bypass),
            enable_transcoding: Some(false),
            status: crate::api::LiveStreamStatus::Live,
            has_stream_key: Some(true),
            track_sid: Some("TR_v1".to_string()),
            has_audio: true,
            has_video: true,
            started_at: None,
            updated_at: None,
        };
        assert!(
            session.apply_sse_event(&DecodedSseEvent::LiveStreamStarted {
                live_stream: live_stream.clone(),
            })
        );
        assert_eq!(session.snapshot().channel_live_count("studio"), 1);
        assert!(session.apply_sse_event(&DecodedSseEvent::LiveStreamEnded { live_stream }));
        assert_eq!(session.snapshot().channel_live_count("studio"), 0);

        // Leave channel wipes any active WHIP session automatically.
        session.set_ephemeral_whip_session(
            CreateWhipIngressResponse {
                ingress_id: "IN_8".to_string(),
                channel_id: "studio".to_string(),
                room_name: "mumbo-studio".to_string(),
                participant_identity: "whip-alice".to_string(),
                owner_identity: "alice".to_string(),
                title: "OBS2".to_string(),
                preset: LiveStreamPreset::P720Fps30,
                enable_transcoding: true,
                whip_url: "https://whip.demo.local/w2".to_string(),
                stream_key: "super-secret-whip-key-2".to_string(),
                has_stream_key: true,
                status: crate::api::LiveStreamStatus::Pending,
                created_at: "2026-12-25T00:00:00Z".to_string(),
                idle_expires_at: None,
            },
            LiveStreamPreset::P720Fps30,
        );
        session.leave_channel().expect("leave");
        assert!(!session.snapshot().has_ephemeral_whip_session);

        // Error mapping covers 409/403/503/502/400 cleanly.
        let e2ee_msg = map_live_api_error(&ApiError::Http {
            status: 409,
            code: "e2ee_ingress_forbidden".to_string(),
            message: "forbidden".to_string(),
        });
        assert!(e2ee_msg.contains("Quick Share"));
        let limit_msg = map_live_api_error(&ApiError::Http {
            status: 409,
            code: "live_stream_limit_reached".to_string(),
            message: "limit".to_string(),
        });
        assert!(limit_msg.contains("maximum"));

        // Unexpected disconnect clears watched/subscribed stream state even without WHIP session.
        let mut mock = MockVoiceTransport::new();
        mock.connect(&token).expect("connect mock");
        mock.seed_remote_video_track(
            "TR_drop",
            "bob",
            "Bob",
            LiveVideoTrackSource::ScreenShare,
            640,
            360,
        );
        let mut session2 = MumboSessionState::new(Box::new(mock));
        session2.apply_join_token("studio", &token).expect("join2");
        // Seed on transport via a fresh session helper: verify unexpected disconnect path.
        session2.watched_stream_id = Some("TR_drop".to_string());
        session2.subscribed_stream_ids = vec!["TR_drop".to_string()];
        session2.voice.disconnect().expect("simulate drop");
        session2.sync_voice_state();
        assert!(session2.snapshot().watched_stream_id.is_none());
        assert!(session2.snapshot().subscribed_stream_ids.is_empty());
    }

    #[test]
    fn message_created_dedupe_read_receipts_and_fail_closed_dm_isolation() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let bookmark = ServerBookmark {
            id: "local".to_string(),
            name: "Local".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let info = ServerInfo {
            name: "Test".to_string(),
            version: "1".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://127.0.0.1:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 2,
            mcp_endpoint: None,
            capabilities: None,
        };
        let channels = vec![
            Channel {
                id: "root".to_string(),
                parent_id: None,
                name: "Lobby".to_string(),
                description: String::new(),
                room_name: "mumbo-root".to_string(),
                position: 0,
                max_users: 0,
                allow_screen_share: false,
                allow_video: true,
                e2ee_enabled: false,
                e2ee_mode: "none".to_string(),
                temporary: false,
                has_password: false,
                created_at: "2026-12-25T00:00:00Z".to_string(),
                my_permissions: None,
            },
            Channel {
                id: "studio".to_string(),
                parent_id: Some("root".to_string()),
                name: "Studio".to_string(),
                description: String::new(),
                room_name: "mumbo-studio".to_string(),
                position: 1,
                max_users: 0,
                allow_screen_share: false,
                allow_video: true,
                e2ee_enabled: false,
                e2ee_mode: "none".to_string(),
                temporary: false,
                has_password: false,
                created_at: "2026-12-25T00:00:00Z".to_string(),
                my_permissions: None,
            },
        ];
        let client = MumboApiClient::new("http://127.0.0.1:8080").unwrap();
        session
            .apply_connected(client, bookmark, info, channels, Vec::new(), 5)
            .expect("connected");

        // Optimistic local echo tagged with client_msg_id deduplicates against SSE message_created.
        let local = session
            .send_local_message_with_attachments_and_client_id(
                "root",
                "Hello!",
                Vec::new(),
                Some("cid-1".to_string()),
            )
            .expect("local echo");
        assert!(local.is_local);

        let echo_dto = MessageDto {
            id: "srv-1".to_string(),
            seq: 1,
            client_msg_id: "cid-1".to_string(),
            scope: crate::attachments::MessageScope::Channel,
            channel_id: Some("root".to_string()),
            sender_identity: "alice".to_string(),
            sender_display_name: "Alice".to_string(),
            recipient_identity: None,
            body: "Hello!".to_string(),
            format: crate::attachments::MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: false,
            created_at: "2026-12-25T01:00:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        };
        assert!(session.apply_sse_event(&DecodedSseEvent::MessageCreated {
            id: 1,
            channel_id: "root".to_string(),
            message: echo_dto,
        }));
        let root_non_sys: Vec<_> = session
            .messages_for_channel("root")
            .iter()
            .filter(|m| !m.is_system)
            .collect();
        assert_eq!(root_non_sys.len(), 1);
        assert_eq!(root_non_sys[0].server_id.as_deref(), Some("srv-1"));

        // Incoming background message from macOS increments unread count for studio.
        let bg_dto = MessageDto {
            id: "srv-2".to_string(),
            seq: 2,
            client_msg_id: "cid-mac".to_string(),
            scope: crate::attachments::MessageScope::Channel,
            channel_id: Some("studio".to_string()),
            sender_identity: "maya".to_string(),
            sender_display_name: "Maya".to_string(),
            recipient_identity: None,
            body: "Ping from macOS".to_string(),
            format: crate::attachments::MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: false,
            created_at: "2026-12-25T01:01:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        };
        assert!(session.apply_sse_event(&DecodedSseEvent::MessageCreated {
            id: 2,
            channel_id: "studio".to_string(),
            message: bg_dto,
        }));
        assert_eq!(session.channel_unread_count("studio"), 1);

        // Channel read_cursor_updated advances monotonically and bumps event_sequence_applied.
        let seq_before = session.event_sequence_applied();
        assert!(
            session.apply_sse_event(&DecodedSseEvent::ReadCursorUpdated {
                event: crate::api::ReadCursorUpdatedEvent {
                    id: 3,
                    timestamp: "2026-12-25T01:02:00Z".to_string(),
                    event_type: "read_cursor_updated".to_string(),
                    channel_id: Some("root".to_string()),
                    room_name: None,
                    identity: Some("bob".to_string()),
                    read_cursor: crate::api::ReadCursorUpdatedPayload {
                        scope: "channel".to_string(),
                        identity: "bob".to_string(),
                        channel_id: Some("root".to_string()),
                        peer_identity: None,
                        last_read_message_id: "srv-1".to_string(),
                        last_read_seq: Some(5),
                        updated_at: "2026-12-25T01:02:00Z".to_string(),
                        display_name: Some("Bob".to_string()),
                        has_avatar: Some(true),
                        avatar_etag: Some("etag-bob-1".to_string()),
                    },
                },
            })
        );
        assert!(session.event_sequence_applied() > seq_before);
        assert_eq!(
            session.channel_read_cursor_summary("root", "srv-1", Some(1)),
            1
        );
        // Regressing cursor is ignored.
        assert!(
            !session.apply_sse_event(&DecodedSseEvent::ReadCursorUpdated {
                event: crate::api::ReadCursorUpdatedEvent {
                    id: 4,
                    timestamp: "2026-12-25T01:03:00Z".to_string(),
                    event_type: "read_cursor_updated".to_string(),
                    channel_id: Some("root".to_string()),
                    room_name: None,
                    identity: Some("bob".to_string()),
                    read_cursor: crate::api::ReadCursorUpdatedPayload {
                        scope: "channel".to_string(),
                        identity: "bob".to_string(),
                        channel_id: Some("root".to_string()),
                        peer_identity: None,
                        last_read_message_id: "srv-0".to_string(),
                        last_read_seq: Some(2),
                        updated_at: "2026-12-25T01:03:00Z".to_string(),
                        display_name: None,
                        has_avatar: None,
                        avatar_etag: None,
                    },
                },
            })
        );

        // Fail-closed DM isolation: third-party DM cursor (charlie <-> dave) MUST be ignored!
        assert!(
            !session.apply_sse_event(&DecodedSseEvent::ReadCursorUpdated {
                event: crate::api::ReadCursorUpdatedEvent {
                    id: 0,
                    timestamp: "2026-12-25T01:04:00Z".to_string(),
                    event_type: "read_cursor_updated".to_string(),
                    channel_id: None,
                    room_name: None,
                    identity: Some("charlie".to_string()),
                    read_cursor: crate::api::ReadCursorUpdatedPayload {
                        scope: "direct".to_string(),
                        identity: "charlie".to_string(),
                        channel_id: None,
                        peer_identity: Some("dave".to_string()),
                        last_read_message_id: "dm-secret".to_string(),
                        last_read_seq: Some(9),
                        updated_at: "2026-12-25T01:04:00Z".to_string(),
                        display_name: None,
                        has_avatar: None,
                        avatar_etag: None,
                    },
                },
            })
        );
        assert!(session.direct_peer_receipt("charlie").is_none());
        assert!(session.direct_peer_receipt("dave").is_none());

        // Legitimate peer DM receipt (bob -> alice) is stored without unread_count.
        assert!(
            session.apply_sse_event(&DecodedSseEvent::ReadCursorUpdated {
                event: crate::api::ReadCursorUpdatedEvent {
                    id: 0,
                    timestamp: "2026-12-25T01:05:00Z".to_string(),
                    event_type: "read_cursor_updated".to_string(),
                    channel_id: None,
                    room_name: None,
                    identity: Some("bob".to_string()),
                    read_cursor: crate::api::ReadCursorUpdatedPayload {
                        scope: "direct".to_string(),
                        identity: "bob".to_string(),
                        channel_id: None,
                        peer_identity: Some("alice".to_string()),
                        last_read_message_id: "dm-1".to_string(),
                        last_read_seq: Some(1),
                        updated_at: "2026-12-25T01:05:00Z".to_string(),
                        display_name: Some("Bob".to_string()),
                        has_avatar: Some(false),
                        avatar_etag: Some("stale".to_string()),
                    },
                },
            })
        );
        assert!(session.direct_peer_receipt("bob").is_some());

        // Disconnect wipes ALL channel and DM cursor/unread state!
        session.disconnect().expect("disconnect");
        assert!(session.direct_peer_receipt("bob").is_none());
        assert_eq!(session.channel_unread_count("studio"), 0);
        assert_eq!(
            session.channel_read_cursor_summary("root", "srv-1", Some(1)),
            0
        );
    }

    #[test]
    fn self_read_cursor_updated_sse_advances_reported_cursor_and_prevents_put_loop() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let bookmark = ServerBookmark {
            id: "local".to_string(),
            name: "Local".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let info = ServerInfo {
            name: "Test".to_string(),
            version: "1".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://127.0.0.1:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 1,
            mcp_endpoint: None,
            capabilities: None,
        };
        let channels = vec![Channel {
            id: "root".to_string(),
            parent_id: None,
            name: "Lobby".to_string(),
            description: String::new(),
            room_name: "mumbo-root".to_string(),
            position: 0,
            max_users: 0,
            allow_screen_share: false,
            allow_video: true,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            temporary: false,
            has_password: false,
            created_at: "2026-12-25T00:00:00Z".to_string(),
            my_permissions: None,
        }];
        let client = MumboApiClient::new("http://127.0.0.1:8080").unwrap();
        session
            .apply_connected(client, bookmark, info, channels, Vec::new(), 5)
            .expect("connected");

        assert!(session.should_report_channel_read_cursor("root", "msg-5", Some(5)));

        // Server self `read_cursor_updated` SSE arrives before PUT response locks session.
        assert!(
            session.apply_sse_event(&DecodedSseEvent::ReadCursorUpdated {
                event: crate::api::ReadCursorUpdatedEvent {
                    id: 10,
                    timestamp: "2026-12-25T01:02:00Z".to_string(),
                    event_type: "read_cursor_updated".to_string(),
                    channel_id: Some("root".to_string()),
                    room_name: None,
                    identity: Some("alice".to_string()),
                    read_cursor: crate::api::ReadCursorUpdatedPayload {
                        scope: "channel".to_string(),
                        identity: "alice".to_string(),
                        channel_id: Some("root".to_string()),
                        peer_identity: None,
                        last_read_message_id: "msg-5".to_string(),
                        last_read_seq: Some(5),
                        updated_at: "2026-12-25T01:02:00Z".to_string(),
                        display_name: None,
                        has_avatar: None,
                        avatar_etag: None,
                    },
                },
            })
        );

        // Must NOT re-arm PUT for msg-5 (or any older message).
        assert!(!session.should_report_channel_read_cursor("root", "msg-5", Some(5)));
        assert!(!session.should_report_channel_read_cursor("root", "msg-4", Some(4)));
        // Newer message msg-6 still arms cleanly.
        assert!(session.should_report_channel_read_cursor("root", "msg-6", Some(6)));
    }

    #[test]
    fn read_cursor_metadata_merge_watermarks_and_signature_invalidation() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let bookmark = ServerBookmark {
            id: "local".to_string(),
            name: "Local".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let info = ServerInfo {
            name: "Test".to_string(),
            version: "1".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://127.0.0.1:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 1,
            mcp_endpoint: None,
            capabilities: None,
        };
        let channels = vec![Channel {
            id: "root".to_string(),
            parent_id: None,
            name: "Lobby".to_string(),
            description: String::new(),
            room_name: "mumbo-root".to_string(),
            position: 0,
            max_users: 0,
            allow_screen_share: false,
            allow_video: true,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            temporary: false,
            has_password: false,
            created_at: "2026-12-26T00:00:00Z".to_string(),
            my_permissions: None,
        }];
        let client = MumboApiClient::new("http://127.0.0.1:8080").unwrap();
        session
            .apply_connected(client, bookmark, info, channels, Vec::new(), 5)
            .expect("connected");
        session.apply_refreshed_presence(vec![
            PresenceParticipant {
                identity: "kai".to_string(),
                display_name: "Kai".to_string(),
                channel_id: "root".to_string(),
                room_name: "mumbo-root".to_string(),
                is_muted: false,
                server_muted: false,
                server_deafened: false,
                joined_at: "2026-12-26T09:00:00Z".to_string(),
            },
            PresenceParticipant {
                identity: "omar".to_string(),
                display_name: "Omar".to_string(),
                channel_id: "root".to_string(),
                room_name: "mumbo-root".to_string(),
                is_muted: false,
                server_muted: false,
                server_deafened: false,
                joined_at: "2026-12-26T09:00:00Z".to_string(),
            },
        ]);

        session.apply_channel_history(
            "root",
            &MessageListResponse {
                messages: vec![
                    MessageDto {
                        id: "m1".to_string(),
                        seq: 1,
                        client_msg_id: "c1".to_string(),
                        scope: crate::attachments::MessageScope::Channel,
                        channel_id: Some("root".to_string()),
                        sender_identity: "maya".to_string(),
                        sender_display_name: "Maya".to_string(),
                        recipient_identity: None,
                        body: "hello".to_string(),
                        format: crate::attachments::MessageFormat::Plain,
                        reply_to_id: None,
                        tree_root_id: None,
                        attachment_ids: Vec::new(),
                        mention_identities: Vec::new(),
                        mention_all: false,
                        created_at: "2026-12-26T09:00:00Z".to_string(),
                        edited_at: None,
                        deleted_at: None,
                        reactions: Vec::new(),
                    },
                    MessageDto {
                        id: "m2".to_string(),
                        seq: 2,
                        client_msg_id: "c2".to_string(),
                        scope: crate::attachments::MessageScope::Channel,
                        channel_id: Some("root".to_string()),
                        sender_identity: "alice".to_string(),
                        sender_display_name: "Alice".to_string(),
                        recipient_identity: None,
                        body: "world".to_string(),
                        format: crate::attachments::MessageFormat::Plain,
                        reply_to_id: None,
                        tree_root_id: None,
                        attachment_ids: Vec::new(),
                        mention_identities: Vec::new(),
                        mention_all: false,
                        created_at: "2026-12-26T09:01:00Z".to_string(),
                        edited_at: None,
                        deleted_at: None,
                        reactions: Vec::new(),
                    },
                ],
                next_cursor: None,
                has_more: false,
                read_cursor: None,
                read_cursors: None,
            },
        );

        // Initial enriched cursor for Maya covering m2.
        assert!(session.apply_channel_read_cursor(&ReadCursor {
            identity: "maya".to_string(),
            channel_id: "root".to_string(),
            last_read_message_id: "m2".to_string(),
            last_read_seq: Some(2),
            unread_count: 0,
            updated_at: "2026-12-26T09:02:00Z".to_string(),
            display_name: Some("Maya".to_string()),
            has_avatar: Some(true),
            avatar_etag: Some("etag-1".to_string()),
        }));
        let snap1 = session.snapshot();
        let sig1 = snap1.messages_read_receipt_signature(ReaderLocale::En);
        let wm1 = snap1.watermark_readers_by_message("root");
        assert_eq!(wm1["m2"].len(), 1);
        assert_eq!(wm1["m2"][0].display_name.as_deref(), Some("Maya"));

        // Same-position update with omitted optional metadata preserves existing fields.
        assert!(!session.apply_channel_read_cursor(&ReadCursor {
            identity: "maya".to_string(),
            channel_id: "root".to_string(),
            last_read_message_id: "m2".to_string(),
            last_read_seq: Some(2),
            unread_count: 0,
            updated_at: "2026-12-26T09:02:00Z".to_string(),
            display_name: None,
            has_avatar: None,
            avatar_etag: None,
        }));

        // Same-position update setting `has_avatar: Some(false)` clears `avatar_etag`
        // and updates display_name, invalidating the messages signature.
        assert!(session.apply_channel_read_cursor(&ReadCursor {
            identity: "maya".to_string(),
            channel_id: "root".to_string(),
            last_read_message_id: "m2".to_string(),
            last_read_seq: Some(2),
            unread_count: 0,
            updated_at: "2026-12-26T09:02:00Z".to_string(),
            display_name: Some("Maya Lin".to_string()),
            has_avatar: Some(false),
            avatar_etag: Some("should-be-cleared".to_string()),
        }));
        let snap2 = session.snapshot();
        let sig2 = snap2.messages_read_receipt_signature(ReaderLocale::En);
        assert_ne!(sig1, sig2);
        let wm2 = snap2.watermark_readers_by_message("root");
        assert_eq!(wm2["m2"][0].display_name.as_deref(), Some("Maya Lin"));
        assert_eq!(wm2["m2"][0].has_avatar, Some(false));
        assert_eq!(wm2["m2"][0].avatar_etag, None);

        // Inspector shows Maya as reader and Kai + Omar as unread in channel.
        let m2 = snap2
            .messages
            .iter()
            .find(|m| m.server_id.as_deref() == Some("m2"))
            .unwrap();
        let insp = snap2.reader_inspector_model(m2);
        assert_eq!(insp.readers.len(), 1);
        assert_eq!(insp.readers[0].display_name, "Maya Lin");
        let unread_ids: Vec<&str> = insp
            .unread_participants
            .iter()
            .map(|u| u.identity.as_str())
            .collect();
        assert_eq!(unread_ids, vec!["kai", "omar"]);
        assert!(!insp.is_direct_message);

        // Kai reading m1 (his watermark) lands on m1, NOT m2.
        assert!(session.apply_channel_read_cursor(&ReadCursor {
            identity: "kai".to_string(),
            channel_id: "root".to_string(),
            last_read_message_id: "m1".to_string(),
            last_read_seq: Some(1),
            unread_count: 1,
            updated_at: "2026-12-26T09:03:00Z".to_string(),
            display_name: None,
            has_avatar: None,
            avatar_etag: None,
        }));
        // Even though Kai's own cursor covers m1, m1 was authored by Maya so Kai lands on m1!
        let snap3 = session.snapshot();
        let wm3 = snap3.watermark_readers_by_message("root");
        assert_eq!(wm3["m1"].len(), 1);
        assert_eq!(wm3["m1"][0].identity, "kai");
        assert_eq!(wm3["m1"][0].display_name.as_deref(), Some("Kai"));
        assert_eq!(wm3["m2"].len(), 1);
        assert_eq!(wm3["m2"][0].identity, "maya");
        assert_ne!(
            sig2,
            snap3.messages_read_receipt_signature(ReaderLocale::En)
        );
    }
}

/// Top pull-down / overscroll threshold (px) that reveals the hidden capsule search bar.
pub const SIDEBAR_SEARCH_PULL_THRESHOLD_PX: f64 = 28.0;
/// Pull-up threshold (px) that dismisses an empty sidebar search bar.
pub const SIDEBAR_SEARCH_PULL_DISMISS_THRESHOLD_PX: f64 = 18.0;
/// Transition cooldown (ms) preventing momentum trackpad bounce between hidden and revealed.
pub const SIDEBAR_SEARCH_PULL_COOLDOWN_MS: u64 = 280;

/// Hidden-by-default collapsible capsule search bar state machine matching
/// `docs/ui-reference/neomumble-chrome-v3/README.md` and Apple `#610` cooldown.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SidebarSearchState {
    pub query: String,
    pub is_focused: bool,
    pub is_revealed: bool,
    last_transition_ms: Option<u64>,
}

impl SidebarSearchState {
    /// Returns whether the search capsule should currently be revealed (`> 0px` height).
    pub fn should_show(&self) -> bool {
        self.is_revealed || self.is_focused || !self.query.is_empty()
    }

    /// Returns `true` when enough time has elapsed since the previous pull transition.
    pub fn can_transition_at(&self, now_ms: u64) -> bool {
        match self.last_transition_ms {
            Some(prev) => now_ms.saturating_sub(prev) >= SIDEBAR_SEARCH_PULL_COOLDOWN_MS,
            None => true,
        }
    }

    /// Reveals the capsule when top pull-down / overscroll reaches `>= 28px`.
    /// Returns `true` if the bar became visible from this pull.
    pub fn reveal_from_pull(&mut self, overscroll_px: f64) -> bool {
        if overscroll_px.is_finite() && overscroll_px >= SIDEBAR_SEARCH_PULL_THRESHOLD_PX {
            let was_hidden = !self.should_show();
            self.is_revealed = true;
            return was_hidden;
        }
        false
    }

    /// Cooldown-guarded top pull-down reveal (prevents trackpad momentum oscillation).
    pub fn reveal_from_pull_at(&mut self, overscroll_px: f64, now_ms: u64) -> bool {
        if !self.can_transition_at(now_ms) {
            return false;
        }
        if self.reveal_from_pull(overscroll_px) {
            self.last_transition_ms = Some(now_ms);
            return true;
        }
        false
    }

    /// Cooldown-guarded pull-up dismiss when empty and unfocused.
    pub fn dismiss_from_pull_at(&mut self, pull_up_px: f64, now_ms: u64) -> bool {
        if !pull_up_px.is_finite() || pull_up_px < SIDEBAR_SEARCH_PULL_DISMISS_THRESHOLD_PX {
            return false;
        }
        self.dismiss_if_empty_at(now_ms)
    }

    /// Reveals and focuses the capsule when the user presses `Ctrl+F`.
    pub fn activate_shortcut(&mut self) {
        self.is_revealed = true;
        self.is_focused = true;
    }

    /// Updates the current query text; pins visibility while non-empty.
    pub fn set_query(&mut self, query: String) {
        self.query = query;
        if !self.query.is_empty() {
            self.is_revealed = true;
        }
    }

    /// Updates focus state; collapses smoothly when unfocused with an empty query.
    pub fn set_focused(&mut self, focused: bool) {
        self.is_focused = focused;
        if !focused && self.query.is_empty() {
            self.is_revealed = false;
        }
    }

    /// Collapses the bar when empty (e.g., blank-area click or scroll down).
    pub fn dismiss_if_empty(&mut self) {
        if self.query.is_empty() {
            self.is_focused = false;
            self.is_revealed = false;
        }
    }

    /// Cooldown-guarded collapse when empty and unfocused.
    pub fn dismiss_if_empty_at(&mut self, now_ms: u64) -> bool {
        if !self.should_show() || !self.query.is_empty() || self.is_focused {
            return false;
        }
        if !self.can_transition_at(now_ms) {
            return false;
        }
        self.is_focused = false;
        self.is_revealed = false;
        self.last_transition_ms = Some(now_ms);
        true
    }

    /// Clears query text and immediately collapses and blurs the search bar (`Escape`).
    pub fn clear_and_dismiss(&mut self) {
        self.query.clear();
        self.is_focused = false;
        self.is_revealed = false;
        self.last_transition_ms = None;
    }

    /// Resets search bar state on disconnect.
    pub fn reset(&mut self) {
        self.clear_and_dismiss();
    }
}

/// Safe drag-and-drop payload carried when dragging a participant row onto a channel.
#[derive(Debug, Clone, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct DraggedParticipant {
    pub identity: String,
    pub source_channel_id: String,
    pub display_name: String,
}

const MAX_DRAG_PAYLOAD_BYTES: usize = 4096;

impl DraggedParticipant {
    /// Encodes the drag payload as compact JSON (safe for arbitrary UTF-8 display names).
    pub fn encode_payload(&self) -> String {
        serde_json::to_string(self).unwrap_or_default()
    }

    /// Safely decodes a drag payload string, rejecting oversized, empty, or
    /// control-character-bearing identity/channel fields.
    pub fn decode_payload(raw: &str) -> Option<Self> {
        if raw.is_empty() || raw.len() > MAX_DRAG_PAYLOAD_BYTES {
            return None;
        }
        let parsed: Self = serde_json::from_str(raw).ok()?;
        let identity = parsed.identity.trim();
        let source_channel_id = parsed.source_channel_id.trim();
        if identity.is_empty()
            || source_channel_id.is_empty()
            || identity.chars().any(|c| c.is_control())
            || source_channel_id.chars().any(|c| c.is_control())
        {
            return None;
        }
        Some(Self {
            identity: identity.to_string(),
            source_channel_id: source_channel_id.to_string(),
            display_name: parsed.display_name.trim().to_string(),
        })
    }
}

/// Action resolved when dropping a participant onto a target channel.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ParticipantMoveAction {
    /// Dropping oneself joins the target channel via `join_channel`.
    JoinSelf { target_channel_id: String },
    /// Dropping another participant invokes the ACL move endpoint (or moderator fallback).
    MovePeer {
        source_channel_id: String,
        identity: String,
        target_channel_id: String,
    },
}

/// Reason a drag-to-move drop was rejected before any network call.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MoveRejectReason {
    InvalidTarget,
    SameChannel,
    PermissionDenied,
}

impl MoveRejectReason {
    pub fn user_message(self) -> &'static str {
        match self {
            Self::InvalidTarget => "Invalid channel or participant.",
            Self::SameChannel => "Participant is already in that channel.",
            Self::PermissionDenied => {
                "You need Move permission on both the source and target channels."
            }
        }
    }
}

/// Resolves whether dropping `dragged_identity` from `source_channel_id` onto
/// `target_channel_id` joins self, moves a peer, or is rejected cleanly.
pub fn resolve_participant_move_action(
    local_identity: Option<&str>,
    dragged_identity: &str,
    source_channel_id: &str,
    target_channel_id: &str,
    can_moderate: bool,
    move_permissions: &HashMap<String, bool>,
) -> Result<ParticipantMoveAction, MoveRejectReason> {
    let identity = dragged_identity.trim();
    let src = source_channel_id.trim();
    let dst = target_channel_id.trim();
    if identity.is_empty() || src.is_empty() || dst.is_empty() {
        return Err(MoveRejectReason::InvalidTarget);
    }
    if src == dst {
        return Err(MoveRejectReason::SameChannel);
    }
    let is_self = local_identity
        .map(str::trim)
        .is_some_and(|local| !local.is_empty() && local == identity);
    if is_self {
        return Ok(ParticipantMoveAction::JoinSelf {
            target_channel_id: dst.to_string(),
        });
    }
    if can_moderate
        || (move_permissions.get(src).copied().unwrap_or(false)
            && move_permissions.get(dst).copied().unwrap_or(false))
    {
        return Ok(ParticipantMoveAction::MovePeer {
            source_channel_id: src.to_string(),
            identity: identity.to_string(),
            target_channel_id: dst.to_string(),
        });
    }
    Err(MoveRejectReason::PermissionDenied)
}

/// Captured 5-field session scope for guarding async participant move/refresh callbacks.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MoveScopeGuard {
    pub epoch: u64,
    pub scope_gen: u64,
    pub server_key: String,
    pub local_identity: Option<String>,
    pub active_join_token: Option<String>,
}

/// Returns `true` only when all 5 session scope fields still match `expected`.
pub fn participant_move_scope_matches(
    state: &MumboSessionState,
    expected: &MoveScopeGuard,
) -> bool {
    state.connection_epoch() == expected.epoch
        && state.session_scope_generation() == expected.scope_gen
        && state.server_key() == expected.server_key
        && state.local_identity() == expected.local_identity.as_deref()
        && state.active_join_token() == expected.active_join_token.as_deref()
}

/// Outcome of executing a participant move with moderator fallback.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParticipantMoveOutcome {
    pub response: MoveChannelParticipantResponse,
    pub used_admin_fallback: bool,
}

/// Executes a peer participant move, cleanly falling back to the admin move
/// endpoint when `can_moderate` is true (with an in-memory `admin_token`) and
/// either `join_token` is absent or the ACL move endpoint returns
/// `403 move_permission_denied`.
#[allow(clippy::too_many_arguments)]
pub fn execute_participant_move_with_fallback(
    client: &MumboApiClient,
    source_channel_id: &str,
    source_room_name: &str,
    identity: &str,
    target_channel_id: &str,
    reason: Option<&str>,
    password: Option<&str>,
    join_token: Option<&str>,
    can_moderate: bool,
    admin_token: Option<&str>,
) -> Result<ParticipantMoveOutcome, ApiError> {
    let clean_join = join_token.map(str::trim).filter(|s| !s.is_empty());
    let clean_admin = admin_token.map(str::trim).filter(|s| !s.is_empty());
    let moderator_ready = can_moderate && clean_admin.is_some();

    let Some(jwt) = clean_join else {
        if moderator_ready {
            let response = client.admin_move_channel_participant(
                source_room_name,
                identity,
                target_channel_id,
                reason,
                clean_admin.unwrap_or_default(),
            )?;
            return Ok(ParticipantMoveOutcome {
                response,
                used_admin_fallback: true,
            });
        }
        return Err(ApiError::InvalidArgument(
            "Join a voice channel before moving participants.".to_string(),
        ));
    };

    let req = MoveChannelParticipantRequest {
        target_channel_id: target_channel_id.to_string(),
        reason: reason.map(str::to_string),
        password: password.map(str::to_string),
    };
    match client.move_channel_participant(source_channel_id, identity, &req, jwt) {
        Ok(response) => Ok(ParticipantMoveOutcome {
            response,
            used_admin_fallback: false,
        }),
        Err(err) if is_move_permission_denied(&err) && moderator_ready => {
            let response = client.admin_move_channel_participant(
                source_room_name,
                identity,
                target_channel_id,
                reason,
                clean_admin.unwrap_or_default(),
            )?;
            Ok(ParticipantMoveOutcome {
                response,
                used_admin_fallback: true,
            })
        }
        Err(err) => Err(err),
    }
}

/// Maps all participant-move API error codes from `protocol/openapi.yaml` to
/// concise, secret-free user-facing copy.
pub fn describe_move_error(err: &ApiError) -> String {
    match err {
        ApiError::Http {
            status,
            code,
            message,
        } => match (*status, code.as_str()) {
            (400, "invalid_channel_id") => "Invalid source or target channel.".to_string(),
            (400, "invalid_identity") => "Invalid participant identity.".to_string(),
            (400, "invalid_reason") => "Move reason must be at most 256 characters.".to_string(),
            (400, "invalid_request") => {
                if message.is_empty() {
                    "Invalid move request.".to_string()
                } else {
                    message.clone()
                }
            }
            (401, "unauthorized") => {
                "Your voice session expired. Rejoin a channel and try again.".to_string()
            }
            (403, "move_permission_denied") => {
                "You need Move permission on both the source and target channels.".to_string()
            }
            (403, "permission_denied") => {
                "That participant does not have permission to enter the target channel.".to_string()
            }
            (403, "user_deactivated") => {
                "Cannot move because the user account is deactivated.".to_string()
            }
            (403, "channel_password_required") => {
                "Enter the target channel password to move this participant.".to_string()
            }
            (403, "invalid_channel_password") => {
                "Incorrect password for the target channel.".to_string()
            }
            (403, "forbidden") => "Channel move is forbidden for this session.".to_string(),
            (403, _) => {
                if message.is_empty() {
                    "You are not permitted to move this participant.".to_string()
                } else {
                    message.clone()
                }
            }
            (404, "channel_not_found") => {
                "The source or target channel no longer exists.".to_string()
            }
            (404, "participant_not_found") => {
                "That participant is no longer in the source channel.".to_string()
            }
            (409, "channel_full") => "Target channel is full.".to_string(),
            (409, "rpc_switch_rejected") => {
                "The participant's client rejected the channel switch request.".to_string()
            }
            (429, "rate_limited") => {
                "Too many move requests. Please wait a moment and try again.".to_string()
            }
            (501, "livekit_rpc_unsupported") => {
                "This voice server does not support moving participants.".to_string()
            }
            (502, "livekit_error") => {
                "Voice server failed while moving the participant.".to_string()
            }
            (503, "auth_unavailable") => {
                "Authentication service is temporarily unavailable.".to_string()
            }
            (503, "livekit_unavailable") => "Voice server is temporarily unavailable.".to_string(),
            (504, "rpc_timeout") => {
                "Timed out waiting for the participant's client to switch channels.".to_string()
            }
            _ => {
                if message.is_empty() {
                    format!("Move failed (HTTP {status}).")
                } else {
                    message.clone()
                }
            }
        },
        ApiError::InvalidArgument(msg) => msg.clone(),
        other => other.to_string(),
    }
}

/// Returns `true` when `err` should open the channel password retry prompt.
pub fn move_error_needs_password_prompt(err: &ApiError) -> Option<ChannelPasswordError> {
    channel_password_error(err)
}

#[cfg(test)]
mod v3_chrome_tests {
    use super::*;
    use crate::api::HttpResponse;
    use crate::voice::MockVoiceTransport;

    #[test]
    fn sidebar_search_state_machine_matches_v3_spec() {
        let mut s = SidebarSearchState::default();
        assert!(!s.should_show());

        // Sub-threshold pull keeps bar hidden.
        assert!(!s.reveal_from_pull(27.9));
        assert!(!s.should_show());

        // >= 28px pull reveals without grabbing focus.
        assert!(s.reveal_from_pull(SIDEBAR_SEARCH_PULL_THRESHOLD_PX));
        assert!(s.should_show());
        assert!(!s.is_focused);

        // Dismissing when empty collapses cleanly.
        s.dismiss_if_empty();
        assert!(!s.should_show());

        // Ctrl+F reveals and focuses.
        s.activate_shortcut();
        assert!(s.should_show());
        assert!(s.is_focused);

        // Non-empty query keeps bar pinned even when unfocused.
        s.set_query("ops".to_string());
        s.set_focused(false);
        assert!(s.should_show());
        s.dismiss_if_empty();
        assert!(s.should_show());

        // Clearing query while unfocused collapses on next blur/dismiss.
        s.set_query(String::new());
        s.set_focused(false);
        assert!(!s.should_show());

        // Escape clears and collapses even while focused with text.
        s.activate_shortcut();
        s.set_query("lobby".to_string());
        s.clear_and_dismiss();
        assert!(!s.should_show());
        assert!(!s.is_focused);
        assert!(s.query.is_empty());
    }

    #[test]
    fn sidebar_search_pull_cooldown_prevents_momentum_bounce() {
        let mut s = SidebarSearchState::default();
        assert!(s.reveal_from_pull_at(SIDEBAR_SEARCH_PULL_THRESHOLD_PX, 1000));
        assert!(s.should_show());

        // Immediate pull-up inside 280ms cooldown is suppressed.
        assert!(!s.dismiss_from_pull_at(SIDEBAR_SEARCH_PULL_DISMISS_THRESHOLD_PX, 1100));
        assert!(s.should_show());

        // Sub-threshold pull-up after cooldown stays open.
        assert!(!s.dismiss_from_pull_at(10.0, 1400));
        assert!(s.should_show());

        // >= 18px pull-up after cooldown collapses cleanly.
        assert!(s.dismiss_from_pull_at(SIDEBAR_SEARCH_PULL_DISMISS_THRESHOLD_PX, 1400));
        assert!(!s.should_show());

        // Immediate re-reveal inside 280ms cooldown is suppressed.
        assert!(!s.reveal_from_pull_at(SIDEBAR_SEARCH_PULL_THRESHOLD_PX, 1550));
        assert!(!s.should_show());

        // After cooldown elapses, pull-down reveals again.
        assert!(s.reveal_from_pull_at(SIDEBAR_SEARCH_PULL_THRESHOLD_PX, 1700));
        assert!(s.should_show());
    }

    #[test]
    fn dragged_participant_payload_round_trips_and_rejects_invalid_data() {
        let p = DraggedParticipant {
            identity: "maya".to_string(),
            source_channel_id: "root".to_string(),
            display_name: "Maya: Lead\n(Ops)".to_string(),
        };
        let encoded = p.encode_payload();
        assert_eq!(DraggedParticipant::decode_payload(&encoded), Some(p));
        assert_eq!(DraggedParticipant::decode_payload(""), None);
        assert_eq!(DraggedParticipant::decode_payload("{not-json"), None);
        assert_eq!(
            DraggedParticipant::decode_payload(
                r#"{"identity":"a\nb","source_channel_id":"root","display_name":"A"}"#
            ),
            None
        );
        assert_eq!(
            DraggedParticipant::decode_payload(&"x".repeat(MAX_DRAG_PAYLOAD_BYTES + 1)),
            None
        );
    }

    #[test]
    fn drag_to_move_action_resolver_enforces_acl_self_and_same_channel() {
        let mut perms = HashMap::new();
        perms.insert("root".to_string(), true);
        perms.insert("ops".to_string(), true);
        perms.insert("stage".to_string(), false);

        // Same channel always rejected.
        assert_eq!(
            resolve_participant_move_action(Some("alice"), "alice", "root", "root", false, &perms),
            Err(MoveRejectReason::SameChannel)
        );
        // Self move always allowed across different channels even with zero ACL.
        assert_eq!(
            resolve_participant_move_action(Some("alice"), "alice", "root", "stage", false, &perms),
            Ok(ParticipantMoveAction::JoinSelf {
                target_channel_id: "stage".to_string()
            })
        );
        // Peer move allowed with move ACL on both source and target.
        assert_eq!(
            resolve_participant_move_action(Some("alice"), "bob", "root", "ops", false, &perms),
            Ok(ParticipantMoveAction::MovePeer {
                source_channel_id: "root".to_string(),
                identity: "bob".to_string(),
                target_channel_id: "ops".to_string()
            })
        );
        // Peer move denied when target lacks move ACL.
        assert_eq!(
            resolve_participant_move_action(Some("alice"), "bob", "root", "stage", false, &perms),
            Err(MoveRejectReason::PermissionDenied)
        );
        // Moderator bypasses missing ACL.
        assert_eq!(
            resolve_participant_move_action(Some("alice"), "bob", "root", "stage", true, &perms),
            Ok(ParticipantMoveAction::MovePeer {
                source_channel_id: "root".to_string(),
                identity: "bob".to_string(),
                target_channel_id: "stage".to_string()
            })
        );
    }

    #[test]
    fn moderator_fallback_handles_missing_token_and_403_move_permission_denied() {
        let transport = Arc::new(RecordingMockTransport::new(vec![
            // Case 1: missing join token -> direct admin move
            HttpResponse {
                status: 200,
                headers: Vec::new(),
                body: br#"{"room_name":"mumbo-root","identity":"bob","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"sfu_move"}"#.to_vec(),
            },
            // Case 2: ACL move returns 403 move_permission_denied -> admin fallback
            HttpResponse {
                status: 403,
                headers: Vec::new(),
                body: br#"{"error":{"code":"move_permission_denied","message":"missing move ACL"}}"#.to_vec(),
            },
            HttpResponse {
                status: 200,
                headers: Vec::new(),
                body: br#"{"room_name":"mumbo-root","identity":"bob","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"rpc_switch"}"#.to_vec(),
            },
            // Case 3: non-moderator gets 403 move_permission_denied -> no fallback
            HttpResponse {
                status: 403,
                headers: Vec::new(),
                body: br#"{"error":{"code":"move_permission_denied","message":"missing move ACL"}}"#.to_vec(),
            },
        ]));
        let client = MumboApiClient::with_transport("http://127.0.0.1:8080", transport.clone())
            .expect("client");

        // Case 1: no join token, moderator ready
        let out1 = execute_participant_move_with_fallback(
            &client,
            "root",
            "mumbo-root",
            "bob",
            "ops",
            None,
            None,
            None,
            true,
            Some("admin-tok"),
        )
        .expect("direct admin fallback");
        assert!(out1.used_admin_fallback);
        assert_eq!(out1.response.move_mode.as_deref(), Some("sfu_move"));

        // Case 2: join token present, 403 move_permission_denied -> fallback
        let out2 = execute_participant_move_with_fallback(
            &client,
            "root",
            "mumbo-root",
            "bob",
            "ops",
            Some("relocate"),
            None,
            Some("join-jwt"),
            true,
            Some("admin-tok"),
        )
        .expect("403 admin fallback");
        assert!(out2.used_admin_fallback);
        assert_eq!(out2.response.move_mode.as_deref(), Some("rpc_switch"));

        // Case 3: non-moderator -> returns error without calling admin endpoint
        let err = execute_participant_move_with_fallback(
            &client,
            "root",
            "mumbo-root",
            "bob",
            "ops",
            None,
            None,
            Some("join-jwt"),
            false,
            Some("admin-tok"),
        )
        .expect_err("non-moderator denied");
        assert!(is_move_permission_denied(&err));

        // Case 4: no join token and no moderator -> InvalidArgument
        assert!(execute_participant_move_with_fallback(
            &client,
            "root",
            "mumbo-root",
            "bob",
            "ops",
            None,
            None,
            None,
            false,
            None,
        )
        .is_err());

        let urls = transport.urls();
        assert_eq!(urls.len(), 4);
        assert!(urls[0].ends_with("/api/v1/admin/rooms/mumbo-root/participants/bob/move"));
        assert!(urls[1].ends_with("/api/v1/channels/root/participants/bob/move"));
        assert!(urls[2].ends_with("/api/v1/admin/rooms/mumbo-root/participants/bob/move"));
        assert!(urls[3].ends_with("/api/v1/channels/root/participants/bob/move"));
    }

    #[test]
    fn move_error_mapper_covers_openapi_codes_and_scope_guard_checks_all_5_fields() {
        let cases = [
            (400, "invalid_channel_id"),
            (400, "invalid_identity"),
            (400, "invalid_reason"),
            (400, "invalid_request"),
            (401, "unauthorized"),
            (403, "forbidden"),
            (403, "user_deactivated"),
            (403, "move_permission_denied"),
            (403, "permission_denied"),
            (403, "channel_password_required"),
            (403, "invalid_channel_password"),
            (404, "channel_not_found"),
            (404, "participant_not_found"),
            (409, "channel_full"),
            (409, "rpc_switch_rejected"),
            (429, "rate_limited"),
            (501, "livekit_rpc_unsupported"),
            (502, "livekit_error"),
            (503, "auth_unavailable"),
            (503, "livekit_unavailable"),
            (504, "rpc_timeout"),
        ];
        for (status, code) in cases {
            let err = ApiError::Http {
                status,
                code: code.to_string(),
                message: String::new(),
            };
            assert!(!describe_move_error(&err).is_empty(), "missing {code}");
        }

        let voice = Box::new(MockVoiceTransport::default());
        let mut state = MumboSessionState::new(voice);
        let guard = MoveScopeGuard {
            epoch: state.connection_epoch(),
            scope_gen: state.session_scope_generation(),
            server_key: state.server_key(),
            local_identity: state.local_identity().map(str::to_string),
            active_join_token: state.active_join_token().map(str::to_string),
        };
        assert!(participant_move_scope_matches(&state, &guard));

        let mut wrong_epoch = guard.clone();
        wrong_epoch.epoch += 1;
        assert!(!participant_move_scope_matches(&state, &wrong_epoch));

        let mut wrong_scope = guard.clone();
        wrong_scope.scope_gen += 1;
        assert!(!participant_move_scope_matches(&state, &wrong_scope));

        let mut wrong_server = guard.clone();
        wrong_server.server_key = "http://other:8080".to_string();
        assert!(!participant_move_scope_matches(&state, &wrong_server));

        let mut wrong_id = guard.clone();
        wrong_id.local_identity = Some("other".to_string());
        assert!(!participant_move_scope_matches(&state, &wrong_id));

        let mut wrong_token = guard;
        wrong_token.active_join_token = Some("stale-jwt".to_string());
        assert!(!participant_move_scope_matches(&state, &wrong_token));

        state.set_moderator_move_context(true, Some("secret-admin-tok".to_string()));
        let snap = state.snapshot();
        assert!(snap.can_moderate_participants);
        assert!(!format!("{snap:?}").contains("secret-admin-tok"));
    }

    struct RecordingMockTransport {
        responses: std::sync::Mutex<std::collections::VecDeque<HttpResponse>>,
        urls: std::sync::Mutex<Vec<String>>,
    }

    impl RecordingMockTransport {
        fn new(responses: Vec<HttpResponse>) -> Self {
            Self {
                responses: std::sync::Mutex::new(std::collections::VecDeque::from(responses)),
                urls: std::sync::Mutex::new(Vec::new()),
            }
        }
        fn urls(&self) -> Vec<String> {
            self.urls.lock().unwrap().clone()
        }
    }

    impl HttpTransport for RecordingMockTransport {
        fn send(&self, request: &crate::api::HttpRequest) -> Result<HttpResponse, ApiError> {
            self.urls.lock().unwrap().push(request.url.clone());
            Ok(self
                .responses
                .lock()
                .unwrap()
                .pop_front()
                .unwrap_or(HttpResponse {
                    status: 500,
                    headers: Vec::new(),
                    body: Vec::new(),
                }))
        }
    }
}

#[cfg(test)]
mod join_latency_tests {
    use super::*;
    use crate::api::{HttpRequest, HttpResponse};
    use crate::voice::MockVoiceTransport;
    use std::sync::Mutex;

    fn json_resp(status: u16, body: &str) -> HttpResponse {
        HttpResponse {
            status,
            headers: vec![("Content-Type".to_string(), "application/json".to_string())],
            body: body.as_bytes().to_vec(),
        }
    }

    #[test]
    fn connect_fetches_health_server_channels_and_presence_concurrently() {
        use std::sync::Barrier;

        struct BarrierTransport {
            barrier: Barrier,
        }

        impl HttpTransport for BarrierTransport {
            fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
                // Deadlocks/times out if connect executes these sequentially.
                let _ = self.barrier.wait();
                if request.url.ends_with("/healthz") {
                    Ok(json_resp(200, r#"{"status":"ok"}"#))
                } else if request.url.ends_with("/api/v1/server") {
                    Ok(json_resp(
                        200,
                        r#"{"name":"Parallel","version":"0.1.0","protocol_version":"1","livekit_url":"","root_channel_id":"root","channel_count":1}"#,
                    ))
                } else if request.url.ends_with("/api/v1/channels") {
                    Ok(json_resp(
                        200,
                        r#"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"}]}"#,
                    ))
                } else if request.url.ends_with("/api/v1/presence") {
                    Ok(json_resp(200, r#"{"participants":[]}"#))
                } else {
                    Err(ApiError::Transport(
                        "unexpected URL in parallel connect test".into(),
                    ))
                }
            }
        }

        let transport = Arc::new(BarrierTransport {
            barrier: Barrier::new(4),
        });
        let mut session = MumboSessionState::with_http_transport(
            Box::new(MockVoiceTransport::new()),
            Some(transport),
        );
        session
            .connect(ServerBookmark::default_local())
            .expect("concurrent connect succeeds");
        assert!(session.is_connected());
        assert!(session.active_channel_id().is_none());
        assert!(!session.snapshot().local_mic_preview_active);
        assert!(!session.snapshot().is_transmitting);
        assert!(session.last_join_timing().server_connect_ms.is_some());
    }

    #[test]
    fn speculative_auto_join_commits_when_allowed_and_falls_back_when_denied() {
        let make_transport = |token_resp: HttpResponse| {
            struct SpeculativeTransport {
                token_resp: Mutex<Option<HttpResponse>>,
                token_requests: Mutex<usize>,
            }
            impl HttpTransport for SpeculativeTransport {
                fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
                    if request.url.ends_with("/healthz") {
                        Ok(json_resp(200, r#"{"status":"ok"}"#))
                    } else if request.url.ends_with("/api/v1/server") {
                        Ok(json_resp(
                            200,
                            r#"{"name":"Spec","version":"0.1.0","protocol_version":"1","livekit_url":"","root_channel_id":"root","channel_count":2}"#,
                        ))
                    } else if request.url.ends_with("/api/v1/channels") {
                        Ok(json_resp(
                            200,
                            r#"{"channels":[
                                {"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-24T00:00:00Z"},
                                {"id":"vip","parent_id":"root","name":"VIP","description":"","position":1,"max_users":0,"room_name":"mumbo-vip","created_at":"2026-12-24T00:00:00Z"}
                            ]}"#,
                        ))
                    } else if request.url.ends_with("/api/v1/presence") {
                        Ok(json_resp(200, r#"{"participants":[]}"#))
                    } else if request.url.ends_with("/token") {
                        *self.token_requests.lock().unwrap() += 1;
                        Ok(self.token_resp.lock().unwrap().take().expect("token resp"))
                    } else {
                        Err(ApiError::Transport("unexpected endpoint".into()))
                    }
                }
            }
            Arc::new(SpeculativeTransport {
                token_resp: Mutex::new(Some(token_resp)),
                token_requests: Mutex::new(0),
            })
        };

        // 1. Success path records Server-Timing and enters Ready without touching mic preview.
        let ok_http = make_transport(HttpResponse {
            status: 200,
            headers: vec![
                ("Content-Type".to_string(), "application/json".to_string()),
                (
                    "Server-Timing".to_string(),
                    "acl;dur=1.5, conflict;dur=0.2, mint;dur=3.4".to_string(),
                ),
            ],
            body: br#"{"url":"ws://127.0.0.1:7880?secret_query=1","token":"jwt-secret-val","channel_id":"root","room_name":"mumbo-root","identity":"alice-secret","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#.to_vec(),
        });
        let mut session = MumboSessionState::with_http_transport(
            Box::new(MockVoiceTransport::new()),
            Some(ok_http.clone()),
        );
        let joined = session
            .connect_with_auto_join(ServerBookmark::default_local(), Some("root"))
            .expect("speculative connect ok");
        assert!(joined);
        assert_eq!(*ok_http.token_requests.lock().unwrap(), 1);
        assert_eq!(session.active_channel_id(), Some("root"));
        assert!(!session.snapshot().local_mic_preview_active);
        let diag = session.last_join_timing();
        assert_eq!(diag.server_acl_ms, Some(1.5));
        assert_eq!(diag.server_conflict_ms, Some(0.2));
        assert_eq!(diag.server_mint_ms, Some(3.4));
        assert!(diag.audio_prep_ms.is_some());
        assert!(diag.media_connect_ms.is_some());
        assert!(diag.time_to_enter_ms.is_some());
        assert!(diag.total_ready_ms.is_some());
        let rendered = format!("{diag} | {diag:?}");
        for forbidden in ["jwt-secret-val", "alice-secret", "secret_query"] {
            assert!(!rendered.contains(forbidden), "leaked {forbidden}");
        }

        // 2. Password-gated / unauthorized / deleted fallbacks stay connected in browsing state.
        for (status, body) in [
            (
                403,
                r#"{"error":{"code":"channel_password_required","message":"password required"}}"#,
            ),
            (
                403,
                r#"{"error":{"code":"permission_denied","message":"denied"}}"#,
            ),
            (404, r#"{"error":{"code":"not_found","message":"deleted"}}"#),
        ] {
            let deny_http = make_transport(json_resp(status, body));
            let mut s = MumboSessionState::with_http_transport(
                Box::new(MockVoiceTransport::new()),
                Some(deny_http),
            );
            let joined = s
                .connect_with_auto_join(ServerBookmark::default_local(), Some("vip"))
                .expect("fallback stays connected");
            assert!(!joined);
            assert!(s.is_connected());
            assert!(s.active_channel_id().is_none());
            assert!(!s.snapshot().local_mic_preview_active);
            assert!(!s.snapshot().is_transmitting);
        }

        // 3. Deleted channel missing from channel list discards even a 200 speculative token.
        let missing_http = make_transport(json_resp(
            200,
            r#"{"url":"ws://127.0.0.1:7880","token":"jwt-stale","channel_id":"ghost","room_name":"mumbo-ghost","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#,
        ));
        let mut s = MumboSessionState::with_http_transport(
            Box::new(MockVoiceTransport::new()),
            Some(missing_http),
        );
        let joined = s
            .connect_with_auto_join(ServerBookmark::default_local(), Some("ghost"))
            .expect("missing channel falls back");
        assert!(!joined);
        assert!(s.is_connected());
        assert!(s.active_channel_id().is_none());
        assert!(s.active_join_token().is_none());
    }

    #[test]
    fn post_connect_transmit_respects_epoch_generation_and_mode_guards() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let token = mumbo_core::JoinTokenResponse {
            url: "ws://127.0.0.1:7880".to_string(),
            token: "jwt-post-tx".to_string(),
            channel_id: "ch-1".to_string(),
            room_name: "mumbo-ch-1".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            audio_profile: None,
            audio_preset: None,
            allow_screen_share: true,
            allow_video: true,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-25T00:00:00Z".to_string(),
            audio_mix: None,
        };

        let gen = session.begin_channel_switch("ch-1");
        let epoch = session.connection_epoch();
        let prep_ms = session
            .prepare_audio_for_join()
            .expect("non-capturing prep");
        assert!(!session.snapshot().local_mic_preview_active);
        assert_eq!(session.last_join_timing().audio_prep_ms, Some(prep_ms));

        assert!(session
            .apply_join_token_for_generation(gen, "ch-1", &token)
            .expect("apply token"));
        assert_eq!(
            session.snapshot().switch_status.phase,
            ChannelSwitchPhase::Ready
        );
        assert!(!session.snapshot().is_transmitting);

        // Stale epoch or stale generation is ignored.
        assert!(!session
            .enable_post_connect_transmit_for_generation(epoch.wrapping_add(1), gen)
            .expect("stale epoch ignored"));
        assert!(!session
            .enable_post_connect_transmit_for_generation(epoch, gen.saturating_add(1))
            .expect("stale gen ignored"));
        assert!(!session.snapshot().is_transmitting);

        // Push-to-Talk mode never auto-transmits.
        session.set_transmit_mode(TransmitMode::PushToTalk);
        assert!(!session
            .enable_post_connect_transmit_for_generation(epoch, gen)
            .expect("ptt skips auto transmit"));
        assert!(!session.snapshot().is_transmitting);

        // VoiceActivity with matching (epoch, gen) enables transmit and records timing.
        session.set_transmit_mode(TransmitMode::VoiceActivity);
        assert!(session
            .enable_post_connect_transmit_for_generation(epoch, gen)
            .expect("voice activity enables transmit"));
        assert!(session.snapshot().is_transmitting);
        assert!(session.last_join_timing().mic_publish_ms.is_some());
        assert!(session.toggle_mute().expect("mute"));
        assert!(!session.snapshot().is_transmitting);
        assert!(!session.toggle_mute().expect("unmute"));
        assert!(session.snapshot().is_transmitting);
    }

    #[test]
    fn post_connect_transmit_surfaces_redacted_error_toast() {
        struct FailingTransmitVoice {
            inner: MockVoiceTransport,
        }
        impl VoiceTransport for FailingTransmitVoice {
            fn connection_state(&self) -> &VoiceConnectionState {
                self.inner.connection_state()
            }
            fn active_channel_id(&self) -> Option<&str> {
                self.inner.active_channel_id()
            }
            fn active_room_name(&self) -> Option<&str> {
                self.inner.active_room_name()
            }
            fn is_muted(&self) -> bool {
                self.inner.is_muted()
            }
            fn is_deafened(&self) -> bool {
                self.inner.is_deafened()
            }
            fn is_transmitting(&self) -> bool {
                self.inner.is_transmitting()
            }
            fn participants(&self) -> &[ParticipantState] {
                self.inner.participants()
            }
            fn connect(&mut self, token: &mumbo_core::JoinTokenResponse) -> Result<(), VoiceError> {
                self.inner.connect(token)
            }
            fn disconnect(&mut self) -> Result<(), VoiceError> {
                self.inner.disconnect()
            }
            fn set_muted(&mut self, muted: bool) -> Result<(), VoiceError> {
                self.inner.set_muted(muted)
            }
            fn set_deafened(&mut self, deafened: bool) -> Result<(), VoiceError> {
                self.inner.set_deafened(deafened)
            }
            fn set_transmitting(&mut self, transmitting: bool) -> Result<(), VoiceError> {
                if transmitting {
                    return Err(VoiceError::Transport(
                        "mic denied for wss://host/rtc?access_token=supersecretjwt".to_string(),
                    ));
                }
                self.inner.set_transmitting(false)
            }
            fn begin_channel_switch(&mut self, id: &str, room: &str, url: &str) -> u64 {
                self.inner.begin_channel_switch(id, room, url)
            }
            fn switch_channel_warm(
                &mut self,
                gen: u64,
                token: &mumbo_core::JoinTokenResponse,
            ) -> Result<bool, VoiceError> {
                self.inner.switch_channel_warm(gen, token)
            }
            fn channel_switch_status(&self) -> ChannelSwitchStatus {
                self.inner.channel_switch_status()
            }
        }

        let mut session = MumboSessionState::new(Box::new(FailingTransmitVoice {
            inner: MockVoiceTransport::new(),
        }));
        let token = mumbo_core::JoinTokenResponse {
            url: "ws://127.0.0.1:7880".to_string(),
            token: "jwt-fail-tx".to_string(),
            channel_id: "ch-1".to_string(),
            room_name: "mumbo-ch-1".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            audio_profile: None,
            audio_preset: None,
            allow_screen_share: true,
            allow_video: true,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-25T00:00:00Z".to_string(),
            audio_mix: None,
        };
        let gen = session.begin_channel_switch("ch-1");
        let epoch = session.connection_epoch();
        assert!(session
            .apply_join_token_for_generation(gen, "ch-1", &token)
            .expect("ready before mic publish"));
        let err = session
            .enable_post_connect_transmit_for_generation(epoch, gen)
            .expect_err("mic failure surfaced");
        assert!(!err.to_string().contains("supersecretjwt"));
        let toast = session.take_latest_toast().expect("warning toast");
        assert_eq!(toast.severity, ToastSeverity::Warning);
        assert!(!toast.message.contains("supersecretjwt"));
        assert!(session.last_join_timing().mic_publish_ms.is_some());
    }

    #[test]
    fn direct_message_sse_isolation_participant_check_sorting_and_disconnect_wipe() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let bookmark = ServerBookmark {
            id: "local".to_string(),
            name: "Local".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: "jordan".to_string(),
            display_name: "Jordan".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let info = ServerInfo {
            name: "Mumbo".to_string(),
            version: "0.1.0".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://127.0.0.1:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 1,
            mcp_endpoint: None,
            capabilities: None,
        };
        let root = Channel {
            id: "root".to_string(),
            parent_id: None,
            name: "General".to_string(),
            description: String::new(),
            position: 0,
            max_users: 0,
            temporary: false,
            has_password: false,
            allow_screen_share: true,
            allow_video: true,
            room_name: "mumbo-root".to_string(),
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            created_at: "2026-12-26T00:00:00Z".to_string(),
            my_permissions: None,
        };
        let client = MumboApiClient::new("http://127.0.0.1:8080").unwrap();
        session
            .apply_connected(client, bookmark, info, vec![root], Vec::new(), 10)
            .expect("connected");

        // Third-party DM event MUST be dropped fail-closed.
        let third_party = DecodedSseEvent::DirectMessageCreated {
            event: crate::api::DirectMessageCreatedEvent {
                id: 0,
                timestamp: "2026-12-26T10:00:00Z".to_string(),
                event_type: "direct_message_created".to_string(),
                identity: Some("jordan".to_string()),
                message: ChatMessage {
                    id: "dm-x".to_string(),
                    seq: 1,
                    client_msg_id: "c-x".to_string(),
                    scope: MessageScope::Direct,
                    channel_id: None,
                    sender_identity: "alice".to_string(),
                    sender_display_name: Some("Alice".to_string()),
                    recipient_identity: Some("bob".to_string()),
                    body: "not for jordan".to_string(),
                    format: MessageFormat::Plain,
                    reply_to_id: None,
                    tree_root_id: None,
                    attachment_ids: Vec::new(),
                    mention_identities: Vec::new(),
                    mention_all: false,
                    created_at: "2026-12-26T10:00:00Z".to_string(),
                    edited_at: None,
                    deleted_at: None,
                    reactions: Vec::new(),
                },
            },
        };
        assert!(!session.apply_sse_event(&third_party));
        assert!(session.direct_conversations().is_empty());

        // Direct message arriving via public channel event MUST NOT enter messages_by_channel.
        let leaked_dto = MessageDto {
            id: "dm-leak".to_string(),
            seq: 2,
            client_msg_id: "c-leak".to_string(),
            scope: crate::attachments::MessageScope::Direct,
            channel_id: Some("root".to_string()),
            sender_identity: "maya".to_string(),
            sender_display_name: "Maya".to_string(),
            recipient_identity: Some("jordan".to_string()),
            body: "should not enter channel".to_string(),
            format: crate::attachments::MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: false,
            created_at: "2026-12-26T10:01:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        };
        assert!(!session.apply_sse_event(&DecodedSseEvent::MessageCreated {
            id: 5,
            channel_id: "root".to_string(),
            message: leaked_dto,
        }));
        assert!(session
            .messages_for_channel("root")
            .iter()
            .all(|m| m.is_system));

        // Valid incoming DM creates conversation, increments unread, never leaks to channel.
        let initial_gen = session.direct_conversations_mutation_generation();
        let valid_dm = DecodedSseEvent::DirectMessageCreated {
            event: crate::api::DirectMessageCreatedEvent {
                id: 0,
                timestamp: "2026-12-26T10:02:00Z".to_string(),
                event_type: "direct_message_created".to_string(),
                identity: Some("jordan".to_string()),
                message: ChatMessage {
                    id: "dm-1".to_string(),
                    seq: 1,
                    client_msg_id: "c-1".to_string(),
                    scope: MessageScope::Direct,
                    channel_id: None,
                    sender_identity: "maya".to_string(),
                    sender_display_name: Some("Maya Chen".to_string()),
                    recipient_identity: Some("jordan".to_string()),
                    body: String::new(),
                    format: MessageFormat::Plain,
                    reply_to_id: None,
                    tree_root_id: None,
                    attachment_ids: vec!["att_0123456789abcdef0123456789abcdef".to_string()],
                    mention_identities: Vec::new(),
                    mention_all: true,
                    created_at: "2026-12-26T10:02:00Z".to_string(),
                    edited_at: None,
                    deleted_at: None,
                    reactions: Vec::new(),
                },
            },
        };
        assert!(session.apply_sse_event(&valid_dm));
        assert!(session.direct_conversations_mutation_generation() > initial_gen);
        assert!(session
            .messages_for_channel("root")
            .iter()
            .all(|m| m.is_system));
        assert_eq!(session.direct_messages_for_peer("maya").len(), 1);
        assert!(!session.direct_messages_for_peer("maya")[0].mention_all);
        assert_eq!(
            session.direct_conversations()[0].last_message_preview,
            "[Image]"
        );
        assert_eq!(session.direct_unread_count("maya"), 1);

        // Stale in-flight GET snapshot must NOT overwrite newer SSE mutation.
        assert!(!session.apply_direct_conversations_snapshot(Vec::new(), initial_gen));
        assert_eq!(session.direct_conversations().len(), 1);

        // Opening DM clears unread and keeps ActiveDirectTarget redacted in Debug.
        assert!(!session.open_direct_message("jordan", Some("Jordan")));
        assert!(session.open_direct_message("maya", None));
        assert_eq!(session.direct_unread_count("maya"), 0);
        let target_dbg = format!("{:?}", session.active_direct_target().unwrap());
        assert!(!target_dbg.contains("maya"));
        assert!(!target_dbg.contains("Maya"));

        // Disconnect wipes all DM state cleanly.
        session.disconnect().expect("disconnect");
        assert!(session.direct_conversations().is_empty());
        assert!(session.direct_messages_for_peer("maya").is_empty());
        assert!(session.active_direct_target().is_none());
    }

    #[test]
    fn channel_mention_counts_respect_self_ignored_and_preference_toggle() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let bookmark = ServerBookmark {
            id: "local".to_string(),
            name: "Local".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: "jordan".to_string(),
            display_name: "Jordan".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let info = ServerInfo {
            name: "Mumbo".to_string(),
            version: "0.1.0".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://127.0.0.1:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 2,
            mcp_endpoint: None,
            capabilities: None,
        };
        let ch = |id: &str, name: &str| Channel {
            id: id.to_string(),
            parent_id: None,
            name: name.to_string(),
            description: String::new(),
            position: 0,
            max_users: 0,
            temporary: false,
            has_password: false,
            allow_screen_share: true,
            allow_video: true,
            room_name: format!("mumbo-{id}"),
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            created_at: "2026-12-26T00:00:00Z".to_string(),
            my_permissions: None,
        };
        let client = MumboApiClient::new("http://127.0.0.1:8080").unwrap();
        session
            .apply_connected(
                client,
                bookmark,
                info,
                vec![ch("root", "General"), ch("studio", "Studio")],
                Vec::new(),
                10,
            )
            .expect("connected");
        session.set_selected_channel_id(Some("root".to_string()));

        let make_msg = |id: &str, sender: &str, mentions: Vec<&str>, all: bool| MessageDto {
            id: id.to_string(),
            seq: 1,
            client_msg_id: format!("c-{id}"),
            scope: crate::attachments::MessageScope::Channel,
            channel_id: Some("studio".to_string()),
            sender_identity: sender.to_string(),
            sender_display_name: sender.to_string(),
            recipient_identity: None,
            body: "ping".to_string(),
            format: crate::attachments::MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: Vec::new(),
            mention_identities: mentions.into_iter().map(str::to_string).collect(),
            mention_all: all,
            created_at: "2026-12-26T10:00:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        };

        // Self-mention does not increment badge or notify.
        assert!(session.upsert_server_message(
            "studio",
            &make_msg("m1", "jordan", vec!["jordan"], true),
            true
        ));
        assert_eq!(session.channel_mention_count("studio"), 0);
        assert!(session.drain_mention_notifications().is_empty());
        assert!(session.drain_message_alerts().is_empty());

        // Ignored sender is suppressed.
        session.set_identity_ignored("spammer", true);
        assert!(session.upsert_server_message(
            "studio",
            &make_msg("m2", "spammer", vec!["jordan"], false),
            true
        ));
        assert_eq!(session.channel_mention_count("studio"), 0);
        assert!(session.drain_mention_notifications().is_empty());
        assert!(session.drain_message_alerts().is_empty());

        // Valid @jordan mention increments badge and emits toast notification.
        assert!(session.upsert_server_message(
            "studio",
            &make_msg("m3", "maya", vec!["jordan"], false),
            true
        ));
        assert_eq!(session.channel_mention_count("studio"), 1);
        assert_eq!(session.drain_mention_notifications().len(), 1);

        // It also raises one system notification, and a replay raises none.
        assert!(!session.upsert_server_message(
            "studio",
            &make_msg("m3", "maya", vec!["jordan"], false),
            true
        ));
        let alerts = session.drain_message_alerts();
        assert_eq!(alerts.len(), 1);
        assert_eq!(alerts[0].title, "maya mentioned you in #Studio");
        assert_eq!(alerts[0].body, "ping");
        assert!(session.can_open_alert_target(&alerts[0].target));
        let deleted_channel = MessageAlertTarget {
            conversation_id: "deleted".to_string(),
            ..alerts[0].target.clone()
        };
        assert!(!session.can_open_alert_target(&deleted_channel));
        let other_server = MessageAlertTarget {
            server_key: "http://other.example".to_string(),
            ..alerts[0].target.clone()
        };
        assert!(!session.can_open_alert_target(&other_server));

        // A plain message and loaded history raise none.
        for (id, mentions, live) in [("m3a", vec![], true), ("m3b", vec!["jordan"], false)] {
            assert!(session.upsert_server_message(
                "studio",
                &make_msg(id, "maya", mentions, false),
                live
            ));
        }
        assert!(session.drain_message_alerts().is_empty());

        // Disabling `notify_chat_mention` keeps unread badge but suppresses toast notification.
        session.audio_settings_mut().notify_chat_mention = false;
        assert!(session.upsert_server_message(
            "studio",
            &make_msg("m4", "alex", vec![], true),
            true
        ));
        assert_eq!(session.channel_mention_count("studio"), 2);
        assert!(session.drain_mention_notifications().is_empty());
        assert!(session.drain_message_alerts().is_empty());

        // Viewing channel clears mention badge.
        session.set_selected_channel_id(Some("studio".to_string()));
        assert_eq!(session.channel_mention_count("studio"), 0);
    }

    #[test]
    fn direct_message_alerts_follow_window_focus_and_privacy_setting() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let mut count = 0;
        let mut receive = |session: &mut MumboSessionState, sender: &str, body: &str| {
            count += 1;
            let dto = MessageDto {
                id: format!("dm-{count}"),
                seq: count,
                client_msg_id: format!("c-{count}"),
                scope: crate::attachments::MessageScope::Direct,
                channel_id: None,
                sender_identity: sender.to_string(),
                sender_display_name: "Maya".to_string(),
                recipient_identity: Some("jordan".to_string()),
                body: body.to_string(),
                format: crate::attachments::MessageFormat::Plain,
                reply_to_id: None,
                tree_root_id: None,
                attachment_ids: Vec::new(),
                mention_identities: Vec::new(),
                mention_all: false,
                created_at: "2026-12-26T10:00:00Z".to_string(),
                edited_at: None,
                deleted_at: None,
                reactions: Vec::new(),
            };
            session.upsert_direct_message("maya", &dto, true);
            session.upsert_direct_message("maya", &dto, true);
            session.drain_message_alerts()
        };

        let alerts = receive(&mut session, "maya", "hello");
        assert_eq!(alerts.len(), 1);
        assert_eq!(alerts[0].title, "Maya");
        assert_eq!(alerts[0].body, "hello");
        assert!(alerts[0].target.is_direct);
        assert_eq!(alerts[0].target.conversation_id, "maya");

        assert!(session.open_direct_message("maya", None));
        assert!(receive(&mut session, "maya", "being read").is_empty());
        session.set_window_active(false);
        assert_eq!(receive(&mut session, "maya", "minimized").len(), 1);

        session.audio_settings_mut().show_message_text_in_alerts = false;
        assert_eq!(
            receive(&mut session, "maya", "private")[0].body,
            "New message"
        );
        session.set_identity_ignored("maya", true);
        assert!(receive(&mut session, "maya", "ignored").is_empty());
    }

    #[test]
    fn retention_policy_and_dm_attachment_metadata_clear_on_disconnect() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let bookmark = ServerBookmark {
            id: "studio".to_string(),
            name: "Studio".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: "jordan".to_string(),
            display_name: "Jordan".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let info = ServerInfo {
            name: "Studio".to_string(),
            version: "1.0.0".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "wss://live.example.com".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 1,
            mcp_endpoint: None,
            capabilities: None,
        };
        let ch = Channel {
            id: "root".to_string(),
            parent_id: None,
            name: "Lobby".to_string(),
            description: String::new(),
            position: 0,
            max_users: 0,
            temporary: false,
            has_password: false,
            allow_screen_share: true,
            allow_video: true,
            room_name: "mumbo-root".to_string(),
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            created_at: "2026-12-26T00:00:00Z".to_string(),
            my_permissions: None,
        };
        let client = MumboApiClient::new("http://127.0.0.1:8080").unwrap();
        session
            .apply_connected(client, bookmark, info, vec![ch], Vec::new(), 12)
            .expect("connected");
        session.set_server_capabilities(ServerCapabilities {
            server_loopback_enabled: Some(true),
            retention_policy: Some(crate::api::RetentionPolicyInfo {
                message_retention_seconds: 2_592_000,
                attachment_retention_seconds: 604_800,
                max_retention_seconds: 7_776_000,
            }),
            ..ServerCapabilities::default()
        });

        assert_eq!(session.attachment_retention_seconds(), Some(604_800));
        assert_eq!(
            session.snapshot().attachment_retention_seconds(),
            Some(604_800)
        );

        let dm_att_id = "att_fedcba9876543210fedcba9876543210";
        session.record_attachment_metadata(AttachmentResponse {
            id: dm_att_id.to_string(),
            mime_type: "image/jpeg".to_string(),
            width: 800,
            height: 600,
            size_bytes: 2048,
            url: format!("/api/v1/attachments/{dm_att_id}?variant=original"),
            thumb_url: format!("/api/v1/attachments/{dm_att_id}?variant=thumb"),
            is_hdr: Some(true),
            hdr_format: Some("gain_map_jpeg".to_string()),
            media_kind: Some("live_photo".to_string()),
            live_video_mime_type: Some("video/mp4".to_string()),
            live_video_size_bytes: Some(512),
            live_video_etag: None,
            live_video_duration_ms: Some(1200),
            live_video_url: Some(format!(
                "/api/v1/attachments/{dm_att_id}?variant=live_video"
            )),
            created_at: "2026-12-26T00:00:00Z".to_string(),
            expires_at: None,
        });
        assert!(session
            .attachment_metadata(dm_att_id)
            .is_some_and(AttachmentResponse::is_live_photo));

        session.disconnect().expect("disconnect");
        assert_eq!(session.attachment_retention_seconds(), None);
        assert!(session.attachment_metadata(dm_att_id).is_none());
        assert!(!session.is_voice_connected());
    }

    #[test]
    fn typing_tracker_enforces_dm_privacy_ignores_ttl_clear_and_name_fallback() {
        let base_ms = mumbo_core::channel_switch::parse_rfc3339_millis("2026-12-26T09:00:00Z")
            .expect("valid timestamp");
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let bookmark = ServerBookmark {
            id: "local".to_string(),
            name: "Local".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let info = ServerInfo {
            name: "Mumbo".to_string(),
            version: "0.1.0".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://127.0.0.1:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 1,
            mcp_endpoint: None,
            capabilities: None,
        };
        let root = Channel {
            id: "root".to_string(),
            parent_id: None,
            name: "General".to_string(),
            description: String::new(),
            position: 0,
            max_users: 0,
            temporary: false,
            has_password: false,
            allow_screen_share: true,
            allow_video: true,
            room_name: "mumbo-root".to_string(),
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            created_at: "2026-12-26T00:00:00Z".to_string(),
            my_permissions: None,
        };
        let client = MumboApiClient::new("http://127.0.0.1:8080").unwrap();
        session
            .apply_connected(client, bookmark, info, vec![root], Vec::new(), 0)
            .expect("connect");

        let make_ch_event = |identity: &str,
                             channel_id: &str,
                             is_typing: bool,
                             display_name: Option<&str>,
                             expires_at: Option<&str>| {
            TypingUpdatedEvent {
                id: 0,
                timestamp: "2026-12-26T09:00:00Z".to_string(),
                event_type: mumbo_core::TYPING_UPDATED_EVENT_TYPE.to_string(),
                channel_id: Some(channel_id.to_string()),
                room_name: Some(format!("mumbo-{channel_id}")),
                identity: Some(identity.to_string()),
                typing: TypingUpdatedPayload {
                    scope: "channel".to_string(),
                    identity: identity.to_string(),
                    channel_id: Some(channel_id.to_string()),
                    peer_identity: None,
                    is_typing,
                    expires_at: expires_at.map(str::to_string),
                    updated_at: "2026-12-26T09:00:00Z".to_string(),
                    display_name: display_name.map(str::to_string),
                    has_avatar: Some(false),
                    avatar_etag: None,
                },
            }
        };

        // Ignore self and ignored_identities.
        assert!(!session.apply_typing_event_at(
            &make_ch_event("alice", "root", true, Some("Alice"), None),
            base_ms
        ));
        session.set_identity_ignored("eve", true);
        assert!(!session.apply_typing_event_at(
            &make_ch_event("eve", "root", true, Some("Eve"), None),
            base_ms
        ));

        // Reject malformed scopes and blank channel_id.
        let mut bad_scope = make_ch_event("bob", "root", true, Some("Bob"), None);
        bad_scope.typing.scope = "unknown".to_string();
        assert!(!session.apply_typing_event_at(&bad_scope, base_ms));
        let mut blank_ch = make_ch_event("bob", "", true, Some("Bob"), None);
        blank_ch.channel_id = None;
        blank_ch.typing.channel_id = Some("  ".to_string());
        assert!(!session.apply_typing_event_at(&blank_ch, base_ms));

        // Expired expires_at rejected immediately.
        assert!(!session.apply_typing_event_at(
            &make_ch_event(
                "bob",
                "root",
                true,
                Some("Bob"),
                Some("2026-12-26T08:59:59Z")
            ),
            base_ms
        ));

        // TTL clamping: 500ms future gets clamped up to 2_000ms; 60s future clamped down to 10_000ms.
        assert!(session.apply_typing_event_at(
            &make_ch_event("bob", "root", true, None, Some("2026-12-26T09:00:00.500Z")),
            base_ms
        ));
        assert_eq!(
            session
                .active_typing_for_channel_at("root", base_ms + 1_500)
                .len(),
            1
        );
        assert!(session.prune_expired_typing(base_ms + 2_000));
        assert!(session
            .active_typing_for_channel_at("root", base_ms + 2_000)
            .is_empty());

        assert!(session.apply_typing_event_at(
            &make_ch_event("bob", "root", true, None, Some("2026-12-26T09:01:00Z")),
            base_ms
        ));
        assert_eq!(
            session
                .active_typing_for_channel_at("root", base_ms + 9_999)
                .len(),
            1
        );
        assert!(session.prune_expired_typing(base_ms + 10_000));

        // 5-step fallback name chain: alias -> payload -> presence -> history -> identity.
        assert!(session
            .apply_typing_event_at(&make_ch_event("carol", "root", true, None, None), base_ms));
        assert_eq!(
            session.active_typing_for_channel_at("root", base_ms)[0]
                .display_name
                .as_deref(),
            Some("carol")
        );
        let _ = session.upsert_server_message(
            "root",
            &MessageDto {
                id: "m-hist".to_string(),
                seq: 1,
                client_msg_id: "c-hist".to_string(),
                scope: crate::attachments::MessageScope::Channel,
                channel_id: Some("root".to_string()),
                sender_identity: "carol".to_string(),
                sender_display_name: "Carol Hist".to_string(),
                recipient_identity: None,
                body: "hi".to_string(),
                format: crate::attachments::MessageFormat::Plain,
                reply_to_id: None,
                tree_root_id: None,
                attachment_ids: Vec::new(),
                mention_identities: Vec::new(),
                mention_all: false,
                created_at: "2026-12-26T08:59:00Z".to_string(),
                edited_at: None,
                deleted_at: None,
                reactions: Vec::new(),
            },
            false,
        );
        assert_eq!(
            session.active_typing_for_channel_at("root", base_ms)[0]
                .display_name
                .as_deref(),
            Some("Carol Hist")
        );
        session.presence.push(PresenceParticipant {
            identity: "carol".to_string(),
            display_name: "Carol Live".to_string(),
            channel_id: "root".to_string(),
            room_name: "mumbo-root".to_string(),
            is_muted: false,
            server_muted: false,
            server_deafened: false,
            joined_at: "2026-12-26T08:58:00Z".to_string(),
        });
        assert_eq!(
            session.active_typing_for_channel_at("root", base_ms)[0]
                .display_name
                .as_deref(),
            Some("Carol Live")
        );
        assert!(session.apply_typing_event_at(
            &make_ch_event("carol", "root", true, Some("Carol Payload"), None),
            base_ms
        ));
        assert_eq!(
            session.active_typing_for_channel_at("root", base_ms)[0]
                .display_name
                .as_deref(),
            Some("Carol Payload")
        );
        session.set_social_alias("carol", Some("Carol Alias"));
        assert_eq!(
            session.active_typing_for_channel_at("root", base_ms)[0]
                .display_name
                .as_deref(),
            Some("Carol Alias")
        );

        // message_created immediately clears channel typing for sender.
        assert!(session.apply_sse_event(&DecodedSseEvent::MessageCreated {
            id: 5,
            channel_id: "root".to_string(),
            message: MessageDto {
                id: "m-clear".to_string(),
                seq: 2,
                client_msg_id: "c-clear".to_string(),
                scope: crate::attachments::MessageScope::Channel,
                channel_id: Some("root".to_string()),
                sender_identity: "carol".to_string(),
                sender_display_name: "Carol".to_string(),
                recipient_identity: None,
                body: "sent!".to_string(),
                format: crate::attachments::MessageFormat::Plain,
                reply_to_id: None,
                tree_root_id: None,
                attachment_ids: Vec::new(),
                mention_identities: Vec::new(),
                mention_all: false,
                created_at: "2026-12-26T09:00:01Z".to_string(),
                edited_at: None,
                deleted_at: None,
                reactions: Vec::new(),
            },
        }));
        assert!(session
            .active_typing_for_channel_at("root", base_ms)
            .is_empty());

        // Fail-closed bidirectional DM guard rejects third-party DM typing events.
        let third_party_dm = TypingUpdatedEvent {
            id: 0,
            timestamp: "2026-12-26T09:00:00Z".to_string(),
            event_type: mumbo_core::TYPING_UPDATED_EVENT_TYPE.to_string(),
            channel_id: None,
            room_name: None,
            identity: Some("bob".to_string()),
            typing: TypingUpdatedPayload {
                scope: "direct".to_string(),
                identity: "bob".to_string(),
                channel_id: None,
                peer_identity: Some("carol".to_string()),
                is_typing: true,
                expires_at: None,
                updated_at: "2026-12-26T09:00:00Z".to_string(),
                display_name: Some("Bob".to_string()),
                has_avatar: Some(false),
                avatar_etag: None,
            },
        };
        assert!(!session.apply_typing_event_at(&third_party_dm, base_ms));

        let valid_dm = TypingUpdatedEvent {
            id: 0,
            timestamp: "2026-12-26T09:00:00Z".to_string(),
            event_type: mumbo_core::TYPING_UPDATED_EVENT_TYPE.to_string(),
            channel_id: None,
            room_name: None,
            identity: Some("secret_peer".to_string()),
            typing: TypingUpdatedPayload {
                scope: "direct".to_string(),
                identity: "secret_peer".to_string(),
                channel_id: None,
                peer_identity: Some("alice".to_string()),
                is_typing: true,
                expires_at: None,
                updated_at: "2026-12-26T09:00:00Z".to_string(),
                display_name: Some("Secret Name".to_string()),
                has_avatar: Some(false),
                avatar_etag: None,
            },
        };
        let redacted = format!("{valid_dm:?}");
        assert!(!redacted.contains("secret_peer"));
        assert!(!redacted.contains("Secret Name"));
        assert!(!redacted.contains("alice"));

        assert!(session.apply_typing_event_at(&valid_dm, base_ms));
        assert_eq!(
            session
                .active_typing_for_direct_at("secret_peer", base_ms)
                .len(),
            1
        );

        // direct_message_created clears DM typing immediately.
        assert!(
            session.apply_sse_event(&DecodedSseEvent::DirectMessageCreated {
                event: mumbo_core::DirectMessageCreatedEvent {
                    id: 0,
                    timestamp: "2026-12-26T09:00:01Z".to_string(),
                    event_type: mumbo_core::DIRECT_MESSAGE_CREATED_EVENT_TYPE.to_string(),
                    identity: Some("alice".to_string()),
                    message: ChatMessage {
                        id: "dm-1".to_string(),
                        seq: 1,
                        client_msg_id: "c-dm-1".to_string(),
                        scope: MessageScope::Direct,
                        channel_id: None,
                        sender_identity: "secret_peer".to_string(),
                        sender_display_name: Some("Secret Name".to_string()),
                        recipient_identity: Some("alice".to_string()),
                        body: "hello".to_string(),
                        format: MessageFormat::Plain,
                        reply_to_id: None,
                        tree_root_id: None,
                        attachment_ids: Vec::new(),
                        mention_identities: Vec::new(),
                        mention_all: false,
                        created_at: "2026-12-26T09:00:01Z".to_string(),
                        edited_at: None,
                        deleted_at: None,
                        reactions: Vec::new(),
                    },
                },
            })
        );
        assert!(session
            .active_typing_for_direct_at("secret_peer", base_ms)
            .is_empty());

        // disconnect() wipes all tracked typing entries.
        assert!(session.apply_typing_event_at(&valid_dm, base_ms));
        assert!(session.apply_typing_event_at(
            &make_ch_event("bob", "root", true, Some("Bob"), None),
            base_ms
        ));
        session.disconnect().expect("disconnect");
        assert!(session
            .active_typing_for_channel_at("root", base_ms)
            .is_empty());
        assert!(session
            .active_typing_for_direct_at("secret_peer", base_ms)
            .is_empty());
    }

    #[test]
    fn voice_poll_telemetry_separates_meter_speaking_and_structural_deltas() {
        let session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let base = session.voice_poll_telemetry();
        let (d0, _) = session.poll_voice_delta(&base);
        assert_eq!(d0, VoicePollDelta::Unchanged);

        let mut meter_next = base.clone();
        meter_next.meter.local_input_monitor_level = 0.25;
        assert!(matches!(
            base.diff(&meter_next),
            VoicePollDelta::MeterOnly(_)
        ));

        let mut speak_next = meter_next.clone();
        speak_next.local_speaking = true;
        assert!(matches!(
            base.diff(&speak_next),
            VoicePollDelta::SpeakingOnly {
                local_speaking: true,
                ..
            }
        ));

        let mut member_next = base.clone();
        member_next
            .participant_membership
            .push(("bob".to_string(), "Bob".to_string(), false));
        assert_eq!(base.diff(&member_next), VoicePollDelta::SnapshotRequired);
    }

    fn make_test_channel(
        id: &str,
        parent_id: Option<&str>,
        name: &str,
        has_password: bool,
        my_permissions: Option<EffectivePermissions>,
    ) -> Channel {
        Channel {
            id: id.to_string(),
            parent_id: parent_id.map(str::to_string),
            name: name.to_string(),
            description: String::new(),
            position: 0,
            max_users: 0,
            temporary: false,
            has_password,
            allow_screen_share: true,
            allow_video: true,
            room_name: format!("room-{id}"),
            e2ee_enabled: false,
            e2ee_mode: String::new(),
            created_at: "2026-12-27T00:00:00Z".to_string(),
            my_permissions: my_permissions.map(|p| mumbo_core::EffectivePermissions {
                traverse: p.traverse,
                enter: p.enter,
                speak: p.speak,
                text_message: p.text_message,
                screen_share: p.screen_share,
                screen_share_audio: p.screen_share_audio,
                camera: p.camera,
                write_acl: p.write_acl,
                manage_messages: false,
                create_invite: p.create_invite,
            }),
        }
    }

    fn restricted_perms() -> EffectivePermissions {
        EffectivePermissions {
            traverse: true,
            enter: false,
            ..EffectivePermissions::default()
        }
    }

    fn enterable_perms() -> EffectivePermissions {
        EffectivePermissions {
            traverse: true,
            enter: true,
            ..EffectivePermissions::default()
        }
    }

    #[test]
    fn channel_presentation_kind_matches_four_state_matrix_and_edge_cases() {
        // Missing permissions default to enterable to avoid false lockouts.
        let missing_perms = make_test_channel("open-nil", None, "Lobby", false, None);
        assert!(channel_is_enterable(&missing_perms));
        assert_eq!(
            channel_presentation_kind(&missing_perms, false),
            ChannelPresentationKind::Channel
        );
        assert_eq!(
            channel_presentation_kind(&missing_perms, true),
            ChannelPresentationKind::Channel
        );

        let pw_nil = make_test_channel("pw-nil", None, "VIP", true, None);
        assert_eq!(
            channel_presentation_kind(&pw_nil, false),
            ChannelPresentationKind::PasswordChannel
        );
        assert_eq!(
            channel_presentation_kind(&pw_nil, true),
            ChannelPresentationKind::PasswordChannel
        );

        let open_enter = make_test_channel("open", None, "General", false, Some(enterable_perms()));
        assert_eq!(
            channel_presentation_kind(&open_enter, true),
            ChannelPresentationKind::Channel
        );

        // Restricted takes precedence over password-protected.
        let restricted_pw_parent =
            make_test_channel("cat", None, "Voice Lounges", true, Some(restricted_perms()));
        assert!(!channel_is_enterable(&restricted_pw_parent));
        assert_eq!(
            channel_presentation_kind(&restricted_pw_parent, true),
            ChannelPresentationKind::CategoryFolder
        );
        assert_eq!(
            channel_presentation_kind(&restricted_pw_parent, false),
            ChannelPresentationKind::RestrictedChannel
        );

        let restricted_leaf = make_test_channel(
            "staff",
            Some("cat"),
            "Staff Only",
            false,
            Some(restricted_perms()),
        );
        assert_eq!(
            channel_presentation_kind(&restricted_leaf, false),
            ChannelPresentationKind::RestrictedChannel
        );
    }

    #[test]
    fn channel_row_presentation_tokens_match_apple_reference() {
        let open = ChannelRowPresentation::resolve(ChannelPresentationKind::Channel, false, false);
        assert!(!open.uses_flat_surface_when_unselected);
        assert!(!open.shows_trailing_password_badge);
        assert!(open.shows_join_menu_action);
        assert_eq!(open.resting_opacity, 1.0);
        assert_eq!(open.top_margin_px, 0);

        let active_open =
            ChannelRowPresentation::resolve(ChannelPresentationKind::Channel, true, false);
        assert_eq!(active_open.leading_icon_name, "audio-speakers-symbolic");

        let pw =
            ChannelRowPresentation::resolve(ChannelPresentationKind::PasswordChannel, false, false);
        assert!(!pw.uses_flat_surface_when_unselected);
        assert!(pw.shows_trailing_password_badge);
        assert!(pw.shows_join_menu_action);

        let cat_expanded =
            ChannelRowPresentation::resolve(ChannelPresentationKind::CategoryFolder, false, false);
        assert_eq!(cat_expanded.leading_icon_name, "folder-open-symbolic");
        assert!(cat_expanded.uses_flat_surface_when_unselected);
        assert!(!cat_expanded.shows_trailing_password_badge);
        assert!(!cat_expanded.shows_join_menu_action);
        assert_eq!(cat_expanded.resting_opacity, 1.0);
        assert_eq!(cat_expanded.top_margin_px, 2);

        let cat_collapsed =
            ChannelRowPresentation::resolve(ChannelPresentationKind::CategoryFolder, false, true);
        assert_eq!(cat_collapsed.leading_icon_name, "folder-symbolic");

        let restricted = ChannelRowPresentation::resolve(
            ChannelPresentationKind::RestrictedChannel,
            false,
            false,
        );
        assert_eq!(restricted.leading_icon_name, "action-unavailable-symbolic");
        assert!(restricted.uses_flat_surface_when_unselected);
        assert!(!restricted.shows_trailing_password_badge);
        assert!(!restricted.shows_join_menu_action);
        assert!((restricted.resting_opacity - 0.78).abs() < f64::EPSILON);
        assert_eq!(restricted.top_margin_px, 0);
    }

    #[test]
    fn channel_row_tap_gating_blocks_joining_non_enterable_nodes() {
        assert_eq!(
            resolve_channel_row_tap(ChannelPresentationKind::Channel, false),
            ChannelRowTapAction::Select
        );
        assert_eq!(
            resolve_channel_row_tap(ChannelPresentationKind::Channel, true),
            ChannelRowTapAction::SelectAndJoin
        );
        assert_eq!(
            resolve_channel_row_tap(ChannelPresentationKind::PasswordChannel, false),
            ChannelRowTapAction::Select
        );
        assert_eq!(
            resolve_channel_row_tap(ChannelPresentationKind::PasswordChannel, true),
            ChannelRowTapAction::SelectAndJoin
        );
        assert_eq!(
            resolve_channel_row_tap(ChannelPresentationKind::CategoryFolder, false),
            ChannelRowTapAction::ToggleCollapse
        );
        assert_eq!(
            resolve_channel_row_tap(ChannelPresentationKind::CategoryFolder, true),
            ChannelRowTapAction::ToggleCollapse
        );
        assert_eq!(
            resolve_channel_row_tap(ChannelPresentationKind::RestrictedChannel, false),
            ChannelRowTapAction::Select
        );
        assert_eq!(
            resolve_channel_row_tap(ChannelPresentationKind::RestrictedChannel, true),
            ChannelRowTapAction::Select
        );
    }

    #[test]
    fn visible_channel_entries_collapse_category_and_respect_search_and_acl_changes() {
        let flat = vec![
            FlatChannelEntry {
                channel: make_test_channel("cat", None, "Events", false, Some(restricted_perms())),
                depth: 0,
            },
            FlatChannelEntry {
                channel: make_test_channel(
                    "townhall",
                    Some("cat"),
                    "Town Hall",
                    false,
                    Some(enterable_perms()),
                ),
                depth: 1,
            },
            FlatChannelEntry {
                channel: make_test_channel(
                    "nested",
                    Some("townhall"),
                    "Backstage",
                    false,
                    Some(enterable_perms()),
                ),
                depth: 2,
            },
            FlatChannelEntry {
                channel: make_test_channel(
                    "leaf",
                    None,
                    "Staff Only",
                    false,
                    Some(restricted_perms()),
                ),
                depth: 0,
            },
            FlatChannelEntry {
                channel: make_test_channel("parent-open", None, "Lounge", false, None),
                depth: 0,
            },
            FlatChannelEntry {
                channel: make_test_channel("child-open", Some("parent-open"), "Chill", false, None),
                depth: 1,
            },
        ];

        let mut collapsed = HashSet::new();
        assert!(toggle_channel_collapsed(&mut collapsed, "cat"));
        let collapsed_view = visible_channel_entries(&flat, &collapsed, false);
        let ids: Vec<&str> = collapsed_view
            .iter()
            .map(|v| v.entry.channel.id.as_str())
            .collect();
        assert_eq!(ids, vec!["cat", "leaf", "parent-open", "child-open"]);
        assert!(collapsed_view[0].is_collapsed);
        assert!(collapsed_view[0].has_children);
        assert_eq!(
            collapsed_view[0].kind,
            ChannelPresentationKind::CategoryFolder
        );
        assert_eq!(
            collapsed_view[1].kind,
            ChannelPresentationKind::RestrictedChannel
        );

        // Search keeps descendants visible even if folder was collapsed.
        let search_view = visible_channel_entries(&flat, &collapsed, true);
        assert_eq!(search_view.len(), flat.len());
        assert!(!search_view[0].is_collapsed);

        // Enterable parents do not stay collapsed if ACL flips from restricted to enterable.
        assert!(toggle_channel_collapsed(&mut collapsed, "parent-open"));
        let open_parent_view = visible_channel_entries(&flat, &collapsed, false);
        assert!(open_parent_view
            .iter()
            .any(|v| v.entry.channel.id == "child-open"));

        // Expanding category restores all descendants.
        assert!(!toggle_channel_collapsed(&mut collapsed, "cat"));
        let expanded_view = visible_channel_entries(&flat, &collapsed, false);
        assert_eq!(expanded_view.len(), flat.len());
        assert!(!expanded_view[0].is_collapsed);
    }
}

#[cfg(test)]
mod message_edit_tests {
    use super::*;
    use crate::api::{
        decode_sse_frame, should_advance_public_event_id, DecodedSseEvent, HttpRequest,
        HttpResponse, MumboApiClient, SseEventReader, SseFrame, SseParser, UpdateMessageRequest,
        MAX_MESSAGE_BODY_BYTES, SSE_EVENT_DIRECT_MESSAGE_EDITED_ALIAS,
        SSE_EVENT_DIRECT_MESSAGE_UPDATED, SSE_EVENT_MESSAGE_EDITED_ALIAS,
        SSE_EVENT_MESSAGE_UPDATED,
    };
    use crate::attachments::{MessageDto, MessageFormat, MessageScope as WireMessageScope};
    use crate::voice::MockVoiceTransport;
    use std::io::Cursor;
    use std::sync::Mutex;

    struct EditMockTransport {
        requests: Mutex<Vec<HttpRequest>>,
        response: HttpResponse,
    }

    impl EditMockTransport {
        fn new(response: HttpResponse) -> Self {
            Self {
                requests: Mutex::new(Vec::new()),
                response,
            }
        }
        fn take_requests(&self) -> Vec<HttpRequest> {
            std::mem::take(&mut *self.requests.lock().unwrap())
        }
    }

    impl HttpTransport for EditMockTransport {
        fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
            self.requests.lock().unwrap().push(request.clone());
            Ok(self.response.clone())
        }
    }

    fn connected_state(identity: &str) -> MumboSessionState {
        let mut state = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        state.active_bookmark = Some(ServerBookmark {
            id: "bm-1".to_string(),
            name: "Local".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: identity.to_string(),
            display_name: identity.to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        });
        state.is_connected = true;
        state.selected_channel_id = Some("ch-1".to_string());
        state
    }

    #[test]
    fn message_dto_edit_roundtrip_preserves_edited_and_deleted_at() {
        let dto = MessageDto {
            id: "msg-1".to_string(),
            seq: 42,
            client_msg_id: "c-1".to_string(),
            scope: WireMessageScope::Channel,
            channel_id: Some("ch-1".to_string()),
            sender_identity: "alice".to_string(),
            sender_display_name: "Alice".to_string(),
            recipient_identity: None,
            body: "updated text".to_string(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: Vec::new(),
            mention_identities: vec!["bob".to_string()],
            mention_all: false,
            created_at: "2026-12-27T01:00:00Z".to_string(),
            edited_at: Some("2026-12-27T01:05:00Z".to_string()),
            deleted_at: Some("2026-12-27T01:10:00Z".to_string()),
            reactions: Vec::new(),
        };
        let core = dto.to_core_chat_message();
        assert_eq!(core.edited_at.as_deref(), Some("2026-12-27T01:05:00Z"));
        assert_eq!(core.deleted_at.as_deref(), Some("2026-12-27T01:10:00Z"));
        let back = MessageDto::from_core_chat_message(&core);
        assert_eq!(back.edited_at, dto.edited_at);
        assert_eq!(back.deleted_at, dto.deleted_at);
        let json = serde_json::to_string(&back).unwrap();
        assert!(json.contains("\"edited_at\":\"2026-12-27T01:05:00Z\""));
        assert!(json.contains("\"deleted_at\":\"2026-12-27T01:10:00Z\""));
    }

    #[test]
    fn api_update_channel_and_dm_enforce_contract_and_no_store() {
        let resp_body = r#"{
            "message": {
                "id": "msg-9",
                "seq": 9,
                "client_msg_id": "c-9",
                "scope": "channel",
                "channel_id": "ch/1",
                "sender_identity": "alice",
                "sender_display_name": "Alice",
                "body": "hello edited",
                "format": "plain",
                "attachment_ids": [],
                "mention_identities": ["bob"],
                "mention_all": false,
                "created_at": "2026-12-27T01:00:00Z",
                "edited_at": "2026-12-27T01:02:00Z"
            },
            "deduplicated": false
        }"#;
        let transport = Arc::new(EditMockTransport::new(HttpResponse {
            status: 200,
            headers: vec![("Content-Type".to_string(), "application/json".to_string())],
            body: resp_body.as_bytes().to_vec(),
        }));
        let client =
            MumboApiClient::with_transport("http://127.0.0.1:8080", transport.clone()).unwrap();

        let req = UpdateMessageRequest {
            body: "hello edited".to_string(),
            format: None,
            mention_identities: Some(vec![]),
            mention_all: None,
        };
        let encoded_req = serde_json::to_string(&req).unwrap();
        assert!(encoded_req.contains("\"mention_identities\":[]"));
        assert!(!encoded_req.contains("\"mention_all\""));
        assert!(!encoded_req.contains("\"format\""));

        let res = client
            .update_channel_message("jwt-secret", "ch/1", "msg-9", &req)
            .unwrap();
        assert_eq!(
            res.message.edited_at.as_deref(),
            Some("2026-12-27T01:02:00Z")
        );
        let reqs = transport.take_requests();
        assert_eq!(reqs.len(), 1);
        assert_eq!(reqs[0].method, "PATCH");
        assert!(reqs[0]
            .url
            .ends_with("/api/v1/channels/ch%2F1/messages/msg-9"));

        // DM rejects mention_all: Some(true) client-side before sending.
        let bad_dm = UpdateMessageRequest {
            body: "hi".to_string(),
            format: None,
            mention_identities: None,
            mention_all: Some(true),
        };
        assert!(matches!(
            client.update_direct_message("jwt-secret", "bob", "dm-1", &bad_dm),
            Err(ApiError::InvalidArgument(_))
        ));
        assert!(transport.take_requests().is_empty());

        // Oversized UTF-8 body rejected client-side.
        let too_big = UpdateMessageRequest {
            body: "a".repeat(MAX_MESSAGE_BODY_BYTES + 1),
            format: None,
            mention_identities: None,
            mention_all: None,
        };
        assert!(matches!(
            client.update_channel_message("jwt-secret", "ch-1", "msg-1", &too_big),
            Err(ApiError::InvalidArgument(_))
        ));
        assert!(matches!(
            client.update_direct_message("jwt-secret", "bob", "dm-1", &too_big),
            Err(ApiError::InvalidArgument(_))
        ));

        // Valid DM sends Cache-Control: no-store and PATCH.
        let dm_req = UpdateMessageRequest {
            body: "updated dm".to_string(),
            format: Some(MessageFormat::Plain),
            mention_identities: None,
            mention_all: None,
        };
        let _ = client
            .update_direct_message("jwt-secret", "bob", "dm-1", &dm_req)
            .unwrap();
        let dm_reqs = transport.take_requests();
        assert_eq!(dm_reqs.len(), 1);
        assert_eq!(dm_reqs[0].method, "PATCH");
        assert!(dm_reqs[0]
            .url
            .ends_with("/api/v1/direct-messages/bob/messages/dm-1"));
        assert!(dm_reqs[0]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("Cache-Control") && v == "no-store"));
    }

    #[test]
    fn sse_decode_and_cursor_guard_for_message_and_dm_edits() {
        for ev_name in [SSE_EVENT_MESSAGE_UPDATED, SSE_EVENT_MESSAGE_EDITED_ALIAS] {
            let frame = SseFrame {
                id: Some("15".to_string()),
                event: Some(ev_name.to_string()),
                data: serde_json::json!({
                    "id": 15,
                    "type": ev_name,
                    "channel_id": "ch-1",
                    "message": {
                        "id": "m-1",
                        "seq": 2,
                        "client_msg_id": "c-1",
                        "scope": "channel",
                        "channel_id": "ch-1",
                        "sender_identity": "bob",
                        "sender_display_name": "Bob",
                        "body": "edited public",
                        "format": "plain",
                        "attachment_ids": [],
                        "created_at": "2026-12-27T01:00:00Z",
                        "edited_at": "2026-12-27T01:04:00Z"
                    }
                })
                .to_string(),
            };
            let decoded = decode_sse_frame(&frame).expect("decode public edit");
            assert!(should_advance_public_event_id(&decoded));
            assert!(matches!(
                decoded,
                DecodedSseEvent::MessageUpdated { id: 15, .. }
            ));
        }

        for ev_name in [
            SSE_EVENT_DIRECT_MESSAGE_UPDATED,
            SSE_EVENT_DIRECT_MESSAGE_EDITED_ALIAS,
        ] {
            let raw = format!(
                "id: 99\nevent: {ev_name}\ndata: {}\n\n",
                serde_json::json!({
                    "id": 99,
                    "timestamp": "2026-12-27T01:04:00Z",
                    "type": ev_name,
                    "identity": "bob",
                    "message": {
                        "id": "dm-1",
                        "seq": 3,
                        "client_msg_id": "cdm-1",
                        "scope": "direct",
                        "sender_identity": "bob",
                        "recipient_identity": "alice",
                        "body": "secret edit",
                        "format": "plain",
                        "mention_all": true,
                        "created_at": "2026-12-27T01:00:00Z",
                        "edited_at": "2026-12-27T01:04:00Z"
                    }
                })
            );
            let mut parser = SseParser::new();
            let frames = parser.push(raw.as_bytes()).unwrap();
            assert_eq!(frames.len(), 1);
            let decoded = decode_sse_frame(&frames[0]).expect("decode DM edit");
            assert!(!should_advance_public_event_id(&decoded));
            match &decoded {
                DecodedSseEvent::DirectMessageUpdated { event } => {
                    assert_eq!(event.id, 0);
                    assert!(!event.message.mention_all);
                    let dbg = format!("{event:?}");
                    assert!(!dbg.contains("secret edit"));
                    assert!(!dbg.contains("bob"));
                }
                other => panic!("unexpected event: {other:?}"),
            }

            // Ensure SseEventReader::enqueue_frame never advances Last-Event-ID.
            let stream_bytes = format!(
                "id: 42\nevent: {SSE_EVENT_MESSAGE_UPDATED}\ndata: {}\n\n{raw}",
                serde_json::json!({
                    "id": 42,
                    "type": SSE_EVENT_MESSAGE_UPDATED,
                    "channel_id": "ch-1",
                    "message": {
                        "id": "m-42",
                        "seq": 4,
                        "client_msg_id": "c-42",
                        "scope": "channel",
                        "channel_id": "ch-1",
                        "sender_identity": "bob",
                        "body": "ok",
                        "format": "plain",
                        "created_at": "2026-12-27T01:00:00Z"
                    }
                })
            );
            let mut reader =
                SseEventReader::from_reader(Box::new(Cursor::new(stream_bytes.into_bytes())), None);
            let _ = reader.next_event().unwrap();
            assert_eq!(reader.last_event_id(), Some("42"));
            let _ = reader.next_event().unwrap();
            assert_eq!(reader.last_event_id(), Some("42"));
        }
    }

    #[test]
    fn state_edit_sse_isolation_preview_unread_and_optimistic_rollback() {
        let mut state = connected_state("alice");
        state.selected_channel_id = Some("other-ch".to_string());

        let pub_dto = MessageDto {
            id: "m-1".to_string(),
            seq: 5,
            client_msg_id: "c-1".to_string(),
            scope: WireMessageScope::Channel,
            channel_id: Some("ch-1".to_string()),
            sender_identity: "alice".to_string(),
            sender_display_name: "Alice".to_string(),
            recipient_identity: None,
            body: "orig public".to_string(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: false,
            created_at: "2026-12-27T01:00:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        };
        assert!(state.upsert_server_message("ch-1", &pub_dto, false));

        // Optimistic edit + rollback restores exact snapshot.
        let prev = state
            .begin_local_edit(false, "ch-1", "m-1", "  draft edited  ", None, None)
            .expect("optimistic edit succeeds");
        assert_eq!(state.messages_by_channel["ch-1"][0].body, "draft edited");
        assert!(state
            .begin_local_edit(false, "ch-1", "m-1", "draft edited", None, None)
            .is_none());
        assert!(state.rollback_local_edit(prev));
        assert_eq!(state.messages_by_channel["ch-1"][0].body, "orig public");

        // Non-author cannot begin_local_edit.
        let bob_dto = MessageDto {
            id: "m-2".to_string(),
            client_msg_id: "c-2".to_string(),
            sender_identity: "bob".to_string(),
            ..pub_dto.clone()
        };
        assert!(state.upsert_server_message("ch-1", &bob_dto, false));
        assert!(state
            .begin_local_edit(false, "ch-1", "m-2", "hacked", None, None)
            .is_none());

        // SSE MessageUpdated does not bump unread counts.
        let unread_before = state
            .channel_unread_counts
            .get("ch-1")
            .copied()
            .unwrap_or(0);
        let mut bob_edited = bob_dto;
        bob_edited.body = "bob fixed".to_string();
        bob_edited.edited_at = Some("2026-12-27T01:06:00Z".to_string());
        bob_edited.seq = 0; // Must not downgrade existing seq 5.
        assert!(state.apply_sse_event(&DecodedSseEvent::MessageUpdated {
            id: 20,
            channel_id: "ch-1".to_string(),
            message: bob_edited,
        }));
        assert_eq!(
            state
                .channel_unread_counts
                .get("ch-1")
                .copied()
                .unwrap_or(0),
            unread_before
        );
        let m2 = state.messages_by_channel["ch-1"]
            .iter()
            .find(|m| m.server_id.as_deref() == Some("m-2"))
            .unwrap();
        assert_eq!(m2.body, "bob fixed");
        assert_eq!(m2.seq, Some(5));
        assert_eq!(m2.edited_at.as_deref(), Some("2026-12-27T01:06:00Z"));

        // DM isolation & latest-only preview update on edit.
        let dm1 = MessageDto {
            id: "dm-1".to_string(),
            seq: 1,
            client_msg_id: "cdm-1".to_string(),
            scope: WireMessageScope::Direct,
            channel_id: None,
            sender_identity: "bob".to_string(),
            sender_display_name: "Bob".to_string(),
            recipient_identity: Some("alice".to_string()),
            body: "first dm".to_string(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: Vec::new(),
            mention_identities: Vec::new(),
            mention_all: false,
            created_at: "2026-12-27T01:00:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        };
        let dm2 = MessageDto {
            id: "dm-2".to_string(),
            seq: 2,
            client_msg_id: "cdm-2".to_string(),
            body: "latest dm".to_string(),
            created_at: "2026-12-27T01:01:00Z".to_string(),
            ..dm1.clone()
        };
        assert!(state.upsert_direct_message("bob", &dm1, false));
        assert!(state.upsert_direct_message("bob", &dm2, false));
        let dm_unread_before = state.direct_unread_counts.get("bob").copied().unwrap_or(0);

        // Editing older dm-1 must NOT overwrite latest preview ("latest dm") or bump unread.
        let mut dm1_edited = dm1.to_core_chat_message();
        dm1_edited.body = "older edited".to_string();
        dm1_edited.edited_at = Some("2026-12-27T01:02:00Z".to_string());
        assert!(
            state.apply_sse_event(&DecodedSseEvent::DirectMessageUpdated {
                event: crate::api::DirectMessageUpdatedEvent {
                    id: 0,
                    timestamp: "2026-12-27T01:02:00Z".to_string(),
                    event_type: SSE_EVENT_DIRECT_MESSAGE_UPDATED.to_string(),
                    identity: "bob".to_string(),
                    message: dm1_edited,
                },
            })
        );
        assert_eq!(
            state.direct_conversations[0].last_message_preview,
            "latest dm"
        );
        assert_eq!(
            state.direct_unread_counts.get("bob").copied().unwrap_or(0),
            dm_unread_before
        );

        // Editing latest dm-2 DOES update conversation preview.
        let mut dm2_edited = dm2.to_core_chat_message();
        dm2_edited.body = "latest edited".to_string();
        dm2_edited.edited_at = Some("2026-12-27T01:03:00Z".to_string());
        assert!(
            state.apply_sse_event(&DecodedSseEvent::DirectMessageUpdated {
                event: crate::api::DirectMessageUpdatedEvent {
                    id: 0,
                    timestamp: "2026-12-27T01:03:00Z".to_string(),
                    event_type: SSE_EVENT_DIRECT_MESSAGE_UPDATED.to_string(),
                    identity: "bob".to_string(),
                    message: dm2_edited,
                },
            })
        );
        assert_eq!(
            state.direct_conversations[0].last_message_preview,
            "latest edited"
        );

        // Third-party DM edit is fail-closed rejected.
        let mut foreign_dm = dm2.to_core_chat_message();
        foreign_dm.sender_identity = "eve".to_string();
        foreign_dm.recipient_identity = Some("mallory".to_string());
        foreign_dm.body = "should not leak".to_string();
        assert!(
            !state.apply_sse_event(&DecodedSseEvent::DirectMessageUpdated {
                event: crate::api::DirectMessageUpdatedEvent {
                    id: 0,
                    timestamp: "2026-12-27T01:04:00Z".to_string(),
                    event_type: SSE_EVENT_DIRECT_MESSAGE_UPDATED.to_string(),
                    identity: "eve".to_string(),
                    message: foreign_dm,
                },
            })
        );
        assert!(!state.direct_messages_by_peer.contains_key("eve"));
        assert!(!state.direct_messages_by_peer.contains_key("mallory"));
    }

    #[test]
    fn api_reactions_and_delete_enforce_contract_percent_encoding_and_no_store() {
        let reaction_body = r#"{
            "message_id": "m-1",
            "scope": "channel",
            "channel_id": "ch/1",
            "emoji": "👍",
            "count": 2,
            "action": "added",
            "changed": true,
            "reactions": [
                { "emoji": "👍", "count": 2, "reacted_by_me": true }
            ]
        }"#;
        let reaction_transport = Arc::new(EditMockTransport::new(HttpResponse {
            status: 200,
            headers: vec![("Content-Type".to_string(), "application/json".to_string())],
            body: reaction_body.as_bytes().to_vec(),
        }));
        let reaction_client =
            MumboApiClient::with_transport("http://127.0.0.1:8080", reaction_transport.clone())
                .unwrap();

        // Channel PUT + DELETE percent-encode UTF-8 emoji bytes.
        let put_res = reaction_client
            .set_channel_message_reaction("jwt-secret", "ch/1", "m-1", "👍", true)
            .unwrap();
        assert_eq!(put_res.reactions.len(), 1);
        assert_eq!(put_res.reactions[0].count, 2);
        let del_res = reaction_client
            .set_channel_message_reaction("jwt-secret", "ch/1", "m-1", "👍", false)
            .unwrap();
        assert_eq!(del_res.message_id, "m-1");

        let reqs = reaction_transport.take_requests();
        assert_eq!(reqs.len(), 2);
        assert_eq!(reqs[0].method, "PUT");
        assert!(reqs[0]
            .url
            .ends_with("/api/v1/channels/ch%2F1/messages/m-1/reactions/%F0%9F%91%8D"));
        assert_eq!(reqs[1].method, "DELETE");
        assert!(reqs[1]
            .url
            .ends_with("/api/v1/channels/ch%2F1/messages/m-1/reactions/%F0%9F%91%8D"));

        // DM reaction sends Cache-Control: no-store.
        let _ = reaction_client
            .set_direct_message_reaction("jwt-secret", "bob", "dm-1", "👍", true)
            .unwrap();
        let dm_reqs = reaction_transport.take_requests();
        assert_eq!(dm_reqs.len(), 1);
        assert_eq!(dm_reqs[0].method, "PUT");
        assert!(dm_reqs[0]
            .url
            .ends_with("/api/v1/direct-messages/bob/messages/dm-1/reactions/%F0%9F%91%8D"));
        assert!(dm_reqs[0]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("Cache-Control") && v == "no-store"));

        // Empty or oversized emoji rejected client-side without network call.
        assert!(matches!(
            reaction_client.set_channel_message_reaction("jwt-secret", "ch-1", "m-1", "   ", true),
            Err(ApiError::InvalidArgument(_))
        ));
        let oversized = "👍".repeat(17); // 68 bytes > MAX_REACTION_EMOJI_BYTES (64)
        assert!(matches!(
            reaction_client.set_direct_message_reaction(
                "jwt-secret",
                "bob",
                "dm-1",
                &oversized,
                true
            ),
            Err(ApiError::InvalidArgument(_))
        ));
        assert!(reaction_transport.take_requests().is_empty());

        // Channel & DM DELETE endpoints.
        let delete_body = r#"{
            "message": {
                "id": "m-1",
                "seq": 5,
                "client_msg_id": "c-1",
                "scope": "channel",
                "channel_id": "ch-1",
                "sender_identity": "alice",
                "sender_display_name": "Alice",
                "body": "",
                "format": "plain",
                "attachment_ids": [],
                "created_at": "2026-12-27T01:00:00Z",
                "deleted_at": "2026-12-27T01:09:00Z"
            },
            "deleted": true,
            "already_deleted": false
        }"#;
        let del_transport = Arc::new(EditMockTransport::new(HttpResponse {
            status: 200,
            headers: vec![("Content-Type".to_string(), "application/json".to_string())],
            body: delete_body.as_bytes().to_vec(),
        }));
        let del_client =
            MumboApiClient::with_transport("http://127.0.0.1:8080", del_transport.clone()).unwrap();
        let ch_del = del_client
            .delete_channel_message("jwt-secret", "ch-1", "m-1")
            .unwrap();
        assert!(ch_del.message.deleted_at.is_some());
        let _ = del_client
            .delete_direct_message("jwt-secret", "bob", "dm-1")
            .unwrap();
        let del_reqs = del_transport.take_requests();
        assert_eq!(del_reqs.len(), 2);
        assert_eq!(del_reqs[0].method, "DELETE");
        assert!(del_reqs[0]
            .url
            .ends_with("/api/v1/channels/ch-1/messages/m-1"));
        assert_eq!(del_reqs[1].method, "DELETE");
        assert!(del_reqs[1]
            .url
            .ends_with("/api/v1/direct-messages/bob/messages/dm-1"));
        assert!(del_reqs[1]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("Cache-Control") && v == "no-store"));
    }

    #[test]
    fn sse_decode_and_cursor_guard_for_reactions_and_deletes() {
        use crate::api::{
            SSE_EVENT_DIRECT_MESSAGE_DELETED, SSE_EVENT_MESSAGE_DELETED,
            SSE_EVENT_MESSAGE_REACTIONS_UPDATED,
        };

        // Public channel reaction event advances cursor.
        let ch_rx_frame = SseFrame {
            id: Some("50".to_string()),
            event: Some(SSE_EVENT_MESSAGE_REACTIONS_UPDATED.to_string()),
            data: serde_json::json!({
                "id": 50,
                "type": SSE_EVENT_MESSAGE_REACTIONS_UPDATED,
                "channel_id": "ch-1",
                "reaction": {
                    "message_id": "m-1",
                    "scope": "channel",
                    "channel_id": "ch-1",
                    "emoji": "👍",
                    "count": 2,
                    "action": "added",
                    "actor": "bob",
                    "updated_at": "2026-12-27T01:05:00Z"
                }
            })
            .to_string(),
        };
        let decoded_ch_rx = decode_sse_frame(&ch_rx_frame).expect("decode channel reaction");
        assert!(should_advance_public_event_id(&decoded_ch_rx));

        // Ephemeral direct reaction event (id == 0) NEVER advances cursor.
        let dm_rx_raw = format!(
            "id: 99\nevent: {SSE_EVENT_MESSAGE_REACTIONS_UPDATED}\ndata: {}\n\n",
            serde_json::json!({
                "id": 0,
                "type": SSE_EVENT_MESSAGE_REACTIONS_UPDATED,
                "reaction": {
                    "message_id": "dm-1",
                    "scope": "direct",
                    "peer_identity": "alice",
                    "emoji": "❤️",
                    "count": 1,
                    "action": "added",
                    "actor": "bob",
                    "updated_at": "2026-12-27T01:06:00Z"
                }
            })
        );
        let dm_del_raw = format!(
            "id: 100\nevent: {SSE_EVENT_DIRECT_MESSAGE_DELETED}\ndata: {}\n\n",
            serde_json::json!({
                "id": 100,
                "timestamp": "2026-12-27T01:10:00Z",
                "type": SSE_EVENT_DIRECT_MESSAGE_DELETED,
                "identity": "bob",
                "message": {
                    "id": "dm-1",
                    "seq": 1,
                    "client_msg_id": "cdm-1",
                    "scope": "direct",
                    "sender_identity": "bob",
                    "recipient_identity": "alice",
                    "body": "",
                    "format": "plain",
                    "created_at": "2026-12-27T01:00:00Z",
                    "deleted_at": "2026-12-27T01:10:00Z"
                }
            })
        );
        let pub_del_raw = format!(
            "id: 51\nevent: {SSE_EVENT_MESSAGE_DELETED}\ndata: {}\n\n",
            serde_json::json!({
                "id": 51,
                "type": SSE_EVENT_MESSAGE_DELETED,
                "channel_id": "ch-1",
                "message": {
                    "id": "m-1",
                    "seq": 1,
                    "client_msg_id": "c-1",
                    "scope": "channel",
                    "channel_id": "ch-1",
                    "sender_identity": "alice",
                    "body": "",
                    "format": "plain",
                    "created_at": "2026-12-27T01:00:00Z",
                    "deleted_at": "2026-12-27T01:10:00Z"
                }
            })
        );
        let stream_bytes = format!("{pub_del_raw}{dm_rx_raw}{dm_del_raw}");
        let mut reader =
            SseEventReader::from_reader(Box::new(Cursor::new(stream_bytes.into_bytes())), None);
        let ev1 = reader.next_event().unwrap().unwrap();
        assert!(matches!(
            ev1,
            DecodedSseEvent::MessageDeleted { id: 51, .. }
        ));
        assert_eq!(reader.last_event_id(), Some("51"));
        let ev2 = reader.next_event().unwrap().unwrap();
        assert!(matches!(
            ev2,
            DecodedSseEvent::MessageReactionsUpdated { id: 0, .. }
        ));
        assert_eq!(reader.last_event_id(), Some("51"));
        let ev3 = reader.next_event().unwrap().unwrap();
        assert!(matches!(ev3, DecodedSseEvent::DirectMessageDeleted { .. }));
        assert_eq!(reader.last_event_id(), Some("51"));
    }

    #[test]
    fn state_reactions_and_delete_optimistic_rollback_and_dm_isolation() {
        use crate::api::{MessageReactionsUpdatedPayload, ReactionSummary};

        let mut state = connected_state("alice");
        let img_dto = MessageDto {
            id: "m-img".to_string(),
            seq: 1,
            client_msg_id: "c-img".to_string(),
            scope: WireMessageScope::Channel,
            channel_id: Some("ch-1".to_string()),
            sender_identity: "bob".to_string(),
            sender_display_name: "Bob".to_string(),
            recipient_identity: None,
            body: String::new(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: vec!["att_0123456789abcdef0123456789abcdef".to_string()],
            mention_identities: Vec::new(),
            mention_all: false,
            created_at: "2026-12-27T01:00:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        };
        assert!(state.upsert_server_message("ch-1", &img_dto, false));

        // Optimistic toggle on image-only message -> add -> rollback -> re-add -> confirm.
        let (adding, prev) = state
            .begin_local_reaction_toggle(false, "ch-1", "m-img", "👍")
            .expect("optimistic add");
        assert!(adding);
        assert!(prev.is_empty());
        assert_eq!(state.messages_by_channel["ch-1"][0].reactions.len(), 1);
        assert!(state.messages_by_channel["ch-1"][0].reactions[0].reacted_by_me);
        assert!(state.rollback_local_reaction(false, "ch-1", "m-img", prev));
        assert!(state.messages_by_channel["ch-1"][0].reactions.is_empty());

        let (adding2, _) = state
            .begin_local_reaction_toggle(false, "ch-1", "m-img", "👍")
            .expect("optimistic add 2");
        assert!(adding2);
        assert!(!state.confirm_local_reaction(
            false,
            "ch-1",
            "m-img",
            vec![ReactionSummary {
                emoji: "👍".to_string(),
                count: 1,
                reacted_by_me: true,
            }],
        )); // identical to optimistic state

        // Another user reacts with the same emoji via SSE: count increments while viewer's `reacted_by_me` stays true.
        assert!(
            state.apply_sse_event(&DecodedSseEvent::MessageReactionsUpdated {
                id: 70,
                reaction: MessageReactionsUpdatedPayload {
                    message_id: "m-img".to_string(),
                    scope: "channel".to_string(),
                    channel_id: Some("ch-1".to_string()),
                    peer_identity: None,
                    emoji: "👍".to_string(),
                    count: 2,
                    action: "added".to_string(),
                    actor: "bob".to_string(),
                    updated_at: "2026-12-27T01:07:00Z".to_string(),
                },
            })
        );
        let rx = &state.messages_by_channel["ch-1"][0].reactions[0];
        assert_eq!(rx.count, 2);
        assert!(rx.reacted_by_me);

        // Non-moderator cannot delete bob's channel message; moderator CAN delete and rollback cleanly.
        assert!(state.begin_local_delete(false, "ch-1", "m-img").is_none());
        state.set_moderator_move_context(true, None);
        let snap = state
            .begin_local_delete(false, "ch-1", "m-img")
            .expect("moderator delete succeeds");
        assert!(state.messages_by_channel["ch-1"][0].deleted_at.is_some());
        assert!(state.messages_by_channel["ch-1"][0]
            .attachment_ids
            .is_empty());
        assert!(state.messages_by_channel["ch-1"][0].reactions.is_empty());
        assert!(state.rollback_local_delete(snap));
        assert!(state.messages_by_channel["ch-1"][0].deleted_at.is_none());
        assert_eq!(
            state.messages_by_channel["ch-1"][0].attachment_ids,
            vec!["att_0123456789abcdef0123456789abcdef".to_string()]
        );

        // DM reaction & delete isolation: even with moderator flag, alice cannot delete bob's DM.
        let dm_bob = MessageDto {
            id: "dm-img".to_string(),
            seq: 1,
            client_msg_id: "cdm-img".to_string(),
            scope: WireMessageScope::Direct,
            channel_id: None,
            sender_identity: "bob".to_string(),
            sender_display_name: "Bob".to_string(),
            recipient_identity: Some("alice".to_string()),
            body: String::new(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: vec!["att_fedcba9876543210fedcba9876543210".to_string()],
            mention_identities: Vec::new(),
            mention_all: false,
            created_at: "2026-12-27T01:00:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        };
        assert!(state.upsert_direct_message("bob", &dm_bob, false));
        assert!(state.begin_local_delete(true, "bob", "dm-img").is_none());

        // DM SSE reaction from bob targeting alice updates bob's DM thread; third-party DM reaction rejected.
        assert!(
            state.apply_sse_event(&DecodedSseEvent::MessageReactionsUpdated {
                id: 0,
                reaction: MessageReactionsUpdatedPayload {
                    message_id: "dm-img".to_string(),
                    scope: "direct".to_string(),
                    channel_id: None,
                    peer_identity: Some("alice".to_string()),
                    emoji: "🔥".to_string(),
                    count: 1,
                    action: "added".to_string(),
                    actor: "bob".to_string(),
                    updated_at: "2026-12-27T01:08:00Z".to_string(),
                },
            })
        );
        assert_eq!(state.direct_messages_by_peer["bob"][0].reactions.len(), 1);
        assert!(!state.direct_messages_by_peer["bob"][0].reactions[0].reacted_by_me);

        // Foreign DM reaction is fail-closed rejected.
        assert!(
            !state.apply_sse_event(&DecodedSseEvent::MessageReactionsUpdated {
                id: 0,
                reaction: MessageReactionsUpdatedPayload {
                    message_id: "dm-img".to_string(),
                    scope: "direct".to_string(),
                    channel_id: None,
                    peer_identity: Some("mallory".to_string()),
                    emoji: "🔥".to_string(),
                    count: 9,
                    action: "added".to_string(),
                    actor: "eve".to_string(),
                    updated_at: "2026-12-27T01:08:01Z".to_string(),
                },
            })
        );
        assert_eq!(
            state.direct_messages_by_peer["bob"][0].reactions[0].count,
            1
        );
    }

    #[test]
    fn split_node_live_stream_lifecycle_fallback_and_non_destructive_error() {
        use std::sync::Mutex;

        struct SplitNodeHttp {
            live_tokens: Mutex<Vec<(u16, String)>>,
            voice_jwt: String,
        }

        fn resp(status: u16, body: String) -> crate::api::HttpResponse {
            crate::api::HttpResponse {
                status,
                headers: vec![("Content-Type".to_string(), "application/json".to_string())],
                body: body.into_bytes(),
            }
        }

        impl HttpTransport for SplitNodeHttp {
            fn send(
                &self,
                request: &crate::api::HttpRequest,
            ) -> Result<crate::api::HttpResponse, ApiError> {
                if request.url.ends_with("/healthz") || request.url.ends_with("/api/v1/health") {
                    Ok(resp(200, r#"{"status":"ok"}"#.to_string()))
                } else if request.url.ends_with("/api/v1/server") {
                    Ok(resp(
                        200,
                        r#"{"name":"Mumbo","version":"0.1.0","protocol_version":"1","root_channel_id":"root","channel_count":2,"livekit_url":"wss://node-a.example.invalid"}"#.to_string(),
                    ))
                } else if request.url.ends_with("/api/v1/channels") {
                    Ok(resp(
                        200,
                        r#"{"channels":[
                            {"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","e2ee_enabled":false,"e2ee_mode":"none","created_at":"2026-12-28T00:00:00Z"},
                            {"id":"stage","parent_id":"root","name":"Stage","description":"","position":1,"max_users":0,"room_name":"mumbo-stage","e2ee_enabled":false,"e2ee_mode":"none","created_at":"2026-12-28T00:00:00Z","voice_node_id":"node-a","stream_node_id":"node-b"}
                        ]}"#.to_string(),
                    ))
                } else if request.url.ends_with("/api/v1/presence") {
                    Ok(resp(200, r#"{"participants":[]}"#.to_string()))
                } else if request.url.ends_with("/api/v1/channels/stage/token") {
                    Ok(resp(
                        200,
                        format!(
                            r#"{{"url":"wss://node-a.example.invalid","token":"{}","channel_id":"stage","room_name":"mumbo-stage","identity":"alice","display_name":"Alice","allow_screen_share":true,"e2ee_enabled":false,"e2ee_mode":"none","voice_node_id":"node-a","voice_node_region":"us-west","stream_node_id":"node-b","stream_node_region":"eu-central","stream_split":true,"live_room_name":"mumbo-live-stage","expires_at":"2026-12-28T01:00:00Z"}}"#,
                            self.voice_jwt
                        ),
                    ))
                } else if request.url.ends_with("/api/v1/channels/stage/live/token") {
                    let mut list = self.live_tokens.lock().unwrap();
                    let (status, body) = list.remove(0);
                    Ok(resp(status, body))
                } else {
                    Err(ApiError::Transport(format!(
                        "unexpected URL: {}",
                        request.url
                    )))
                }
            }
        }

        let secret_live_jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdHJlYW0iOiJub2RlLWIifQ.bGl2ZXNpZw";
        let voice_jwt = "eyJhbGciOiJIUzI1NiJ9.eyJ2b2ljZSI6Im5vZGUtYSJ9.dm9pY2VzaWc";
        let http = Arc::new(SplitNodeHttp {
            voice_jwt: voice_jwt.to_string(),
            live_tokens: Mutex::new(vec![
                (
                    503,
                    format!(
                        r#"{{"error":{{"code":"node_unavailable","message":"node-b down for Bearer {secret_live_jwt}"}}}}"#
                    ),
                ),
                (
                    200,
                    format!(
                        r#"{{"url":"wss://node-b.example.invalid","token":"{secret_live_jwt}","channel_id":"stage","room_name":"mumbo-live-stage","stream_node_id":"node-b","stream_node_region":"eu-central","role":"viewer","identity":"alice","display_name":"Alice","expires_at":"2026-12-28T01:00:00Z","token_ttl_seconds":3600,"server_time":"2026-12-28T00:00:00Z"}}"#
                    ),
                ),
                (
                    409,
                    r#"{"error":{"code":"stream_not_split","message":"single node"}}"#.to_string(),
                ),
            ]),
        });

        let voice = Box::new(crate::voice::MockVoiceTransport::new());
        let mut state = MumboSessionState::with_http_transport(voice, Some(http));
        state
            .connect_with_auto_join(ServerBookmark::default_local(), None)
            .expect("connect");
        assert_eq!(
            state
                .channel_node_routing("stage")
                .stream_node_id
                .as_deref(),
            Some("node-b")
        );

        state.join_channel("stage").expect("join stage");
        assert!(state.active_node_routing().stream_split);
        let snap = state.snapshot();
        assert_eq!(
            snap.active_routing.voice_badge_label().as_deref(),
            Some("Voice · us-west")
        );
        assert_eq!(
            snap.split_node_badge_label("stage").as_deref(),
            Some("Stream · eu-central")
        );
        assert!(!format!("{snap:?}").contains(voice_jwt));

        // 1. Node B error surfaces non-destructively while primary Voice stays connected.
        let err = state
            .connect_split_stream_if_needed("stage", LiveStreamTokenRole::Viewer)
            .expect_err("expected Node B 503");
        assert!(!err.to_string().contains(secret_live_jwt));
        assert!(state.split_stream_error().is_some());
        assert!(!state
            .split_stream_error()
            .unwrap()
            .contains(secret_live_jwt));
        assert!(matches!(
            state.voice.connection_state(),
            VoiceConnectionState::Connected { .. }
        ));
        assert_eq!(state.voice.active_channel_id(), Some("stage"));

        // 2. Retry succeeds and clears error banner.
        assert!(state.retry_split_stream_connection().expect("retry"));
        assert!(state.split_stream_error().is_none());
        assert!(state.voice.is_stream_room_split());
        let snap_after = state.snapshot();
        assert!(snap_after.active_routing.stream_room_connected);
        assert!(!format!("{snap_after:?}").contains(secret_live_jwt));
        assert!(!format!("{snap_after:?}").contains(voice_jwt));

        // 3. Broadcaster upgrade hitting 409 stream_not_split degrades cleanly (zero banner).
        assert!(!state
            .connect_split_stream_if_needed("stage", LiveStreamTokenRole::Broadcaster)
            .expect("409 stream_not_split fallback"));
        assert!(!state.active_node_routing().stream_split);
        assert!(!state.voice.is_stream_room_split());
        assert!(state.split_stream_error().is_none());

        // 4. disconnect clears routing metadata and error state.
        state.disconnect().expect("disconnect");
        assert!(!state.active_node_routing().stream_split);
        assert!(state.channel_node_routing("stage").voice_node_id.is_none());

        // 5. unwatch_live_stream tears down secondary room once empty.
        let mut watch_transport = crate::voice::MockVoiceTransport::new();
        watch_transport
            .connect(&JoinTokenResponse {
                url: "wss://node-a.example.invalid".to_string(),
                token: "jwt-a-watch".to_string(),
                channel_id: "stage".to_string(),
                room_name: "mumbo-stage".to_string(),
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
            })
            .expect("connect watch voice");
        watch_transport.seed_remote_video_track(
            "TR_1",
            "presenter",
            "Presenter",
            LiveVideoTrackSource::ScreenShare,
            1280,
            720,
        );
        let mut watch_state =
            MumboSessionState::with_http_transport(Box::new(watch_transport), None);
        watch_state.active_node_routing.stream_split = true;
        watch_state
            .voice
            .connect_stream_room(StreamRoomJoinParams {
                url: "wss://node-b.example.invalid".to_string(),
                token: "jwt-b-teardown".to_string(),
                channel_id: "stage".to_string(),
                room_name: "mumbo-live-stage".to_string(),
                stream_node_id: Some("node-b".to_string()),
                stream_node_region: Some("eu-central".to_string()),
                identity: "alice".to_string(),
                display_name: "Alice".to_string(),
                role: Some("viewer".to_string()),
            })
            .expect("connect stream for unwatch");
        assert!(watch_state.voice.is_stream_room_split());
        watch_state.watch_live_stream("TR_1").expect("watch");
        assert!(watch_state.voice.is_stream_room_split());
        watch_state.unwatch_live_stream("TR_1").expect("unwatch");
        assert!(!watch_state.voice.is_stream_room_split());
    }
}

#[cfg(test)]
mod server_status_probe_tests {
    use super::*;
    use crate::api::{HttpRequest, HttpResponse};
    use crate::voice::MockVoiceTransport;
    use std::collections::VecDeque;
    use std::sync::Mutex;

    struct ProbeQueueTransport {
        responses: Mutex<VecDeque<HttpResponse>>,
    }

    impl ProbeQueueTransport {
        fn new(responses: Vec<HttpResponse>) -> Arc<Self> {
            Arc::new(Self {
                responses: Mutex::new(responses.into()),
            })
        }
    }

    impl HttpTransport for ProbeQueueTransport {
        fn send(&self, _request: &HttpRequest) -> Result<HttpResponse, ApiError> {
            self.responses
                .lock()
                .unwrap()
                .pop_front()
                .ok_or_else(|| ApiError::Transport("no queued probe response".to_string()))
        }
    }

    fn json_resp(status: u16, body: &str) -> HttpResponse {
        HttpResponse {
            status,
            headers: vec![("Content-Type".to_string(), "application/json".to_string())],
            body: body.as_bytes().to_vec(),
        }
    }

    #[test]
    fn normalize_probe_url_canonicalizes_and_rejects_unsafe_inputs() {
        assert_eq!(
            normalize_probe_url("HTTP://Demo.Example.ORG:80/").unwrap(),
            "http://demo.example.org"
        );
        assert_eq!(
            normalize_probe_url("https://LAB.example.org:443/mumbo/?a=1#frag").unwrap(),
            "https://lab.example.org/mumbo"
        );
        assert_eq!(
            normalize_probe_url("http://[::1]:8080/api/").unwrap(),
            "http://[::1]:8080/api"
        );
        assert_eq!(
            normalize_probe_url("https://[::1]:443/").unwrap(),
            "https://[::1]"
        );
        assert!(normalize_probe_url("").is_err());
        assert!(normalize_probe_url("ftp://demo.example.org").is_err());
        assert!(normalize_probe_url("http://user:pass@demo.example.org").is_err());
        assert!(normalize_probe_url("http://demo.example.org:0").is_err());
        assert!(normalize_probe_url("demo.example.org").is_err());
    }

    #[test]
    fn server_probe_snapshot_formatting_and_full_detection() {
        let populated = ServerProbeSnapshot {
            rtt_ms: Some(12),
            active_users: Some(8),
            max_users: Some(64),
            failed: false,
            rate_limited_until_ms: None,
        };
        assert!(!populated.is_full());
        assert_eq!(
            populated.user_count_label(),
            Some(("8/64".to_string(), false))
        );
        assert_eq!(
            populated.user_count_accessibility_label().as_deref(),
            Some("8 of 64 online")
        );

        let zero_unlimited = ServerProbeSnapshot {
            rtt_ms: Some(18),
            active_users: Some(0),
            max_users: Some(0),
            failed: false,
            rate_limited_until_ms: None,
        };
        assert!(!zero_unlimited.is_full());
        assert_eq!(
            zero_unlimited.user_count_label(),
            Some(("0".to_string(), false))
        );
        assert_eq!(
            zero_unlimited.user_count_accessibility_label().as_deref(),
            Some("0 online")
        );

        let hidden = ServerProbeSnapshot {
            rtt_ms: Some(15),
            active_users: None,
            max_users: Some(16),
            failed: false,
            rate_limited_until_ms: None,
        };
        assert!(!hidden.is_full());
        assert_eq!(hidden.user_count_label(), None);
        assert_eq!(hidden.user_count_accessibility_label(), None);

        let full = ServerProbeSnapshot {
            rtt_ms: Some(22),
            active_users: Some(16),
            max_users: Some(16),
            failed: false,
            rate_limited_until_ms: None,
        };
        assert!(full.is_full());
        assert_eq!(full.user_count_label(), Some(("16/16".to_string(), true)));
        assert_eq!(
            full.user_count_accessibility_label().as_deref(),
            Some("16 of 16 online")
        );
    }

    #[test]
    fn server_probe_state_generation_dedup_fallback_429_and_zero_voice_touch() {
        let http = ProbeQueueTransport::new(vec![
            json_resp(
                200,
                r#"{"status":"ok","version":"0.1.0","channel_count":3,"active_users":4,"max_users":10,"allow_anonymous":true,"server_time":"2026-12-28T00:00:00Z"}"#,
            ),
            json_resp(404, r#"{"error":{"code":"not_found","message":"missing"}}"#),
            json_resp(200, r#"{"status":"ok"}"#),
            HttpResponse {
                status: 429,
                headers: vec![
                    ("Content-Type".to_string(), "application/json".to_string()),
                    ("Retry-After".to_string(), "30".to_string()),
                ],
                body: br#"{"error":{"code":"rate_limited","message":"wait"}}"#.to_vec(),
            },
        ]);
        let transport: Arc<dyn HttpTransport> = http.clone();
        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));
        let bookmarks_before = session.bookmarks().to_vec();

        // Deduplicates canonical URLs and rejects invalid URLs.
        let targets = session.prepare_server_probe_targets(
            vec![
                "HTTP://Demo.Example.ORG:80/".to_string(),
                "http://demo.example.org".to_string(),
                "http://user:pw@secret.example.invalid".to_string(),
                "http://legacy.example.invalid/".to_string(),
            ],
            1_000,
        );
        assert_eq!(targets.len(), 2);
        assert_eq!(targets[0].0, "http://demo.example.org");
        assert_eq!(targets[1].0, "http://legacy.example.invalid");

        // Stale generation is ignored.
        let stale_gen = targets[0].1;
        let newer_gen = session.next_probe_generation(&targets[0].0);
        let first_res = probe_server_url_with_transport(&targets[0].0, Arc::clone(&transport));
        assert!(!session.apply_server_probe_result_with_retry_info(
            &targets[0].0,
            stale_gen,
            first_res.clone(),
            1_000,
        ));
        assert!(session.server_probe(&targets[0].0).is_none());

        // Matching generation updates snapshot and last_ping_ms.
        assert!(session.apply_server_probe_result_with_retry_info(
            &targets[0].0,
            newer_gen,
            first_res,
            1_000,
        ));
        let snap = session.snapshot();
        let demo_probe = snap
            .server_probes
            .get("http://demo.example.org")
            .expect("demo probe");
        assert_eq!(demo_probe.active_users, Some(4));
        assert_eq!(demo_probe.max_users, Some(10));
        assert!(!demo_probe.failed);
        assert!(snap.last_ping_ms.contains_key("http://demo.example.org"));

        // 404 fallback preserves active_users = None and max_users = None.
        let legacy_res = probe_server_url_with_transport(&targets[1].0, Arc::clone(&transport));
        assert!(session.apply_server_probe_result_with_retry_info(
            &targets[1].0,
            targets[1].1,
            legacy_res,
            1_000,
        ));
        let legacy_probe = session
            .server_probe("http://legacy.example.invalid")
            .expect("legacy probe");
        assert!(!legacy_probe.failed);
        assert_eq!(legacy_probe.active_users, None);
        assert_eq!(legacy_probe.max_users, None);
        assert_eq!(legacy_probe.user_count_label(), None);

        // 429 records backoff and suppresses tight retries until expiry.
        let limited_gen = session.next_probe_generation("http://demo.example.org");
        let limited_res =
            probe_server_url_with_transport("http://demo.example.org", Arc::clone(&transport));
        assert!(session.apply_server_probe_result_with_retry_info(
            "http://demo.example.org",
            limited_gen,
            limited_res,
            1_000,
        ));
        let limited_probe = session
            .server_probe("http://demo.example.org")
            .expect("limited probe");
        assert!(limited_probe.failed);
        assert_eq!(limited_probe.rate_limited_until_ms, Some(31_000));
        assert!(limited_probe.is_rate_limited_at(10_000));
        assert!(!limited_probe.is_rate_limited_at(31_000));

        assert!(session
            .prepare_server_probe_targets(vec!["http://demo.example.org".to_string()], 10_000)
            .is_empty());
        assert_eq!(
            session
                .prepare_server_probe_targets(vec!["http://demo.example.org".to_string()], 31_000)
                .len(),
            1
        );

        // Invalidate drops any in-flight completions.
        let inflight_gen = session.next_probe_generation("http://legacy.example.invalid");
        session.invalidate_all_server_probes();
        assert!(!session.apply_server_probe_result(
            "http://legacy.example.invalid",
            inflight_gen,
            Err(ApiError::Transport("late".to_string())),
        ));
        assert!(
            !session
                .server_probe("http://legacy.example.invalid")
                .unwrap()
                .failed
        );

        // Zero voice/auth/bookmark side effects.
        assert!(!session.is_connected());
        assert!(session.api_client().is_none());
        assert!(session.active_join_token().is_none());
        assert_eq!(session.bookmarks(), bookmarks_before.as_slice());
        assert!(matches!(
            session.snapshot().voice_state,
            VoiceConnectionState::Disconnected
        ));
    }

    #[test]
    fn health_probe_preserves_cached_counts_clears_on_error_and_records_headers() {
        struct RecordingTransport {
            requests: Mutex<Vec<HttpRequest>>,
            responses: Mutex<VecDeque<Result<HttpResponse, ApiError>>>,
        }

        impl HttpTransport for RecordingTransport {
            fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
                self.requests.lock().unwrap().push(request.clone());
                self.responses
                    .lock()
                    .unwrap()
                    .pop_front()
                    .unwrap_or_else(|| Err(ApiError::Transport("empty".to_string())))
            }
        }

        let http = Arc::new(RecordingTransport {
            requests: Mutex::new(Vec::new()),
            responses: Mutex::new(
                vec![
                    Ok(json_resp(
                        200,
                        r#"{"status":"ok","version":"0.1.0","channel_count":3,"active_users":8,"max_users":64,"allow_anonymous":true,"server_time":"2026-12-29T00:00:00Z"}"#,
                    )),
                    Ok(json_resp(200, r#"{"status":"ok"}"#)),
                ]
                .into(),
            ),
        });
        let http_ref = Arc::clone(&http);
        let transport: Arc<dyn HttpTransport> = http.clone();
        let mut session =
            MumboSessionState::with_http_transport(Box::new(MockVoiceTransport::new()), Some(http));

        // Seed cached active_users/max_users via /api/v1/status.
        let status_targets = session
            .prepare_server_probe_targets(vec!["http://demo.example.org".to_string()], 1_000);
        let status_res =
            probe_server_url_with_transport(&status_targets[0].0, Arc::clone(&transport));
        assert!(session.apply_server_probe_result_with_retry_info(
            &status_targets[0].0,
            status_targets[0].1,
            status_res,
            1_000,
        ));

        // Deduplicates canonical URLs and rejects invalid ones.
        let health_targets = session.prepare_health_probe_targets(vec![
            "HTTP://Demo.Example.ORG:80/".to_string(),
            "http://demo.example.org/".to_string(),
            "http://user:pw@secret.example.invalid".to_string(),
        ]);
        assert_eq!(health_targets.len(), 1);
        assert_eq!(health_targets[0].0, "http://demo.example.org");

        // Stale health generation is ignored without clobbering state.
        let stale_gen = health_targets[0].1;
        let active_gen = session.next_health_probe_generation(&health_targets[0].0);
        let _measured =
            probe_health_url_with_transport(&health_targets[0].0, Arc::clone(&transport))
                .expect("healthz probe ok");
        let stale_out =
            session.apply_health_probe_result(&health_targets[0].0, stale_gen, Ok(42), 2_000);
        assert!(!stale_out.applied);
        assert!(!stale_out.recovered);
        assert!(!stale_out.should_refresh_status);

        // Verify /healthz request headers and shared probe_transport Arc.
        assert!(Arc::ptr_eq(&session.probe_transport(), &transport));
        let recorded = http_ref.requests.lock().unwrap();
        assert_eq!(recorded.len(), 2);
        assert_eq!(recorded[1].method, "GET");
        assert_eq!(recorded[1].url, "http://demo.example.org/healthz");
        assert!(recorded[1]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("cache-control") && v == "no-cache"));
        assert!(recorded[1]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("accept") && v == "application/json"));
        assert!(recorded[1]
            .headers
            .iter()
            .all(|(k, _)| !k.eq_ignore_ascii_case("authorization")
                && !k.eq_ignore_ascii_case("cookie")));
        drop(recorded);

        // Matching generation preserves active_users/max_users and updates RTT + last_ping_ms.
        let ok_out =
            session.apply_health_probe_result(&health_targets[0].0, active_gen, Ok(9), 2_000);
        assert_eq!(
            ok_out,
            HealthProbeApplyOutcome {
                applied: true,
                recovered: false,
                should_refresh_status: false,
            }
        );
        let probe = session.server_probe("http://demo.example.org").unwrap();
        assert_eq!(probe.rtt_ms, Some(9));
        assert_eq!(probe.active_users, Some(8));
        assert_eq!(probe.max_users, Some(64));
        assert!(!probe.failed);
        assert_eq!(session.last_ping_ms("http://demo.example.org"), Some(9));

        // Confirmed /healthz failure clears RTT and cached user counts.
        let err_gen = session.next_health_probe_generation(&health_targets[0].0);
        let err_out = session.apply_health_probe_result(
            &health_targets[0].0,
            err_gen,
            Err(ApiError::Transport("refused".to_string())),
            3_000,
        );
        assert_eq!(
            err_out,
            HealthProbeApplyOutcome {
                applied: true,
                recovered: false,
                should_refresh_status: false,
            }
        );
        let failed_probe = session.server_probe("http://demo.example.org").unwrap();
        assert!(failed_probe.failed);
        assert_eq!(failed_probe.rtt_ms, None);
        assert_eq!(failed_probe.active_users, None);
        assert_eq!(failed_probe.max_users, None);
    }

    #[test]
    fn health_probe_verifies_no_cache_and_zero_auth_headers() {
        struct CaptureTransport(Mutex<Vec<HttpRequest>>);
        impl HttpTransport for CaptureTransport {
            fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
                self.0.lock().unwrap().push(request.clone());
                Ok(json_resp(200, r#"{"status":"ok"}"#))
            }
        }
        let capture = Arc::new(CaptureTransport(Mutex::new(Vec::new())));
        let rtt = probe_health_url_with_transport("HTTP://Demo.Example.ORG:80/", capture.clone())
            .expect("health ok");
        assert!(rtt < 5_000);
        let recorded = capture.0.lock().unwrap();
        assert_eq!(recorded.len(), 1);
        assert_eq!(recorded[0].method, "GET");
        assert_eq!(recorded[0].url, "http://demo.example.org/healthz");
        assert!(recorded[0]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("cache-control") && v == "no-cache"));
        assert!(recorded[0]
            .headers
            .iter()
            .any(|(k, v)| k.eq_ignore_ascii_case("accept") && v == "application/json"));
        assert!(recorded[0]
            .headers
            .iter()
            .all(|(k, _)| !k.eq_ignore_ascii_case("authorization")
                && !k.eq_ignore_ascii_case("cookie")));
    }

    #[test]
    fn health_probe_recovery_cooldown_pending_and_429_backoff() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let url = "http://demo.example.org";

        // Start failed (non-429).
        let g = session.next_health_probe_generation(url);
        let _ = session.apply_health_probe_result(
            url,
            g,
            Err(ApiError::Transport("down".to_string())),
            10_000,
        );

        // First offline -> online recovery fires /api/v1/status refresh immediately.
        let g = session.next_health_probe_generation(url);
        assert_eq!(
            session.apply_health_probe_result(url, g, Ok(12), 11_000),
            HealthProbeApplyOutcome {
                applied: true,
                recovered: true,
                should_refresh_status: true,
            }
        );

        // Flap offline then online inside 5 s cooldown: recovery reported, refresh deferred.
        let g = session.next_health_probe_generation(url);
        let _ = session.apply_health_probe_result(
            url,
            g,
            Err(ApiError::Transport("down".to_string())),
            12_000,
        );
        let g = session.next_health_probe_generation(url);
        assert_eq!(
            session.apply_health_probe_result(url, g, Ok(11), 13_000),
            HealthProbeApplyOutcome {
                applied: true,
                recovered: true,
                should_refresh_status: false,
            }
        );

        // Still inside cooldown at +4.999 s.
        let g = session.next_health_probe_generation(url);
        assert_eq!(
            session.apply_health_probe_result(url, g, Ok(10), 15_999),
            HealthProbeApplyOutcome {
                applied: true,
                recovered: false,
                should_refresh_status: false,
            }
        );

        // Once 5 s cooldown elapses, deferred recovery fires once.
        let g = session.next_health_probe_generation(url);
        assert_eq!(
            session.apply_health_probe_result(url, g, Ok(8), 16_000),
            HealthProbeApplyOutcome {
                applied: true,
                recovered: false,
                should_refresh_status: true,
            }
        );
        let g = session.next_health_probe_generation(url);
        assert_eq!(
            session.apply_health_probe_result(url, g, Ok(8), 17_000),
            HealthProbeApplyOutcome {
                applied: true,
                recovered: false,
                should_refresh_status: false,
            }
        );

        // Separate generation maps: health tick must not invalidate in-flight status probe.
        let status_gen = session.next_probe_generation(url);
        let health_gen = session.next_health_probe_generation(url);
        assert!(
            session
                .apply_health_probe_result(url, health_gen, Ok(7), 18_000)
                .applied
        );
        assert!(session.apply_server_probe_result_with_retry_info(
            url,
            status_gen,
            Ok((
                PublicStatusResponse {
                    status: "ok".to_string(),
                    version: "0.1.0".to_string(),
                    channel_count: 1,
                    active_users: Some(5),
                    max_users: Some(32),
                    allow_anonymous: true,
                    server_loopback_enabled: None,
                    server_time: String::new(),
                },
                14,
            )),
            18_000,
        ));

        // 429 backoff suppresses status recovery refresh while keeping /healthz alive.
        let limited_gen = session.next_probe_generation(url);
        assert!(session.apply_server_probe_result_with_retry_info(
            url,
            limited_gen,
            Err(ServerProbeError {
                error: ApiError::Http {
                    status: 429,
                    code: "rate_limited".to_string(),
                    message: "slow down".to_string(),
                },
                retry_after_secs: Some(30),
            }),
            20_000,
        ));
        // /healthz target prep still includes 429-backed-off URL; /api/v1/status skips it.
        assert!(session
            .prepare_server_probe_targets(vec![url.to_string()], 26_000)
            .is_empty());
        let h_targets = session.prepare_health_probe_targets(vec![url.to_string()]);
        assert_eq!(h_targets.len(), 1);
        let out_during_429 = session.apply_health_probe_result(url, h_targets[0].1, Ok(7), 26_000);
        assert_eq!(
            out_during_429,
            HealthProbeApplyOutcome {
                applied: true,
                recovered: true,
                should_refresh_status: false,
            }
        );
        let during = session.server_probe(url).unwrap();
        assert!(!during.failed);
        assert_eq!(during.rtt_ms, Some(7));
        assert_eq!(during.rate_limited_until_ms, Some(50_000));

        // Failure during 429 preserves active backoff window.
        let g = session.next_health_probe_generation(url);
        let _ = session.apply_health_probe_result(
            url,
            g,
            Err(ApiError::Transport("flap".to_string())),
            27_000,
        );
        assert_eq!(
            session.server_probe(url).unwrap().rate_limited_until_ms,
            Some(50_000)
        );

        // Once 429 window expires, offline -> online clears backoff and allows status refresh.
        let g = session.next_health_probe_generation(url);
        assert_eq!(
            session.apply_health_probe_result(url, g, Ok(6), 50_000),
            HealthProbeApplyOutcome {
                applied: true,
                recovered: true,
                should_refresh_status: true,
            }
        );
        assert_eq!(
            session.server_probe(url).unwrap().rate_limited_until_ms,
            None
        );

        // invalidate_all_server_probes invalidates health probes too.
        let inflight = session.next_health_probe_generation(url);
        session.invalidate_all_server_probes();
        assert!(
            !session
                .apply_health_probe_result(url, inflight, Ok(1), 51_000)
                .applied
        );
    }

    #[test]
    fn in_channel_latency_updates_only_latency_ms_and_guards_epoch_and_scope() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        assert!(!session.apply_in_channel_latency(0, 0, 15));
        assert_eq!(session.latency_ms(), None);

        let bookmark1 = ServerBookmark {
            id: "s1".to_string(),
            name: "Demo One".to_string(),
            base_url: "http://one.example.org".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let client1 = MumboApiClient::new(&bookmark1.base_url).unwrap();
        let info1 = ServerInfo {
            name: "Demo One".to_string(),
            version: "0.1.0".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://one.example.org:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 1,
            mcp_endpoint: None,
            capabilities: None,
        };
        let root = Channel {
            id: "root".to_string(),
            parent_id: None,
            name: "Root".to_string(),
            description: String::new(),
            room_name: "mumbo-root".to_string(),
            position: 0,
            max_users: 0,
            allow_screen_share: false,
            allow_video: false,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            temporary: false,
            has_password: false,
            created_at: "2026-12-29T00:00:00Z".to_string(),
            my_permissions: None,
        };
        session
            .apply_connected(
                client1,
                bookmark1.clone(),
                info1.clone(),
                vec![root.clone()],
                Vec::new(),
                20,
            )
            .unwrap();
        let epoch1 = session.connection_epoch();
        let scope1 = session.session_scope_generation();
        let last_ping_before = session.last_ping_ms(&bookmark1.base_url);
        let msg_count_before = session.snapshot().messages.len();

        // Wrong epoch or wrong scope_gen is rejected.
        assert!(!session.apply_in_channel_latency(epoch1 + 1, scope1, 5));
        assert!(!session.apply_in_channel_latency(epoch1, scope1 + 1, 5));
        assert_eq!(session.latency_ms(), Some(20));

        // Matching epoch + scope_gen updates ONLY latency_ms.
        assert!(session.apply_in_channel_latency(epoch1, scope1, 7));
        assert_eq!(session.latency_ms(), Some(7));
        assert_eq!(session.last_ping_ms(&bookmark1.base_url), last_ping_before);
        assert_eq!(session.snapshot().messages.len(), msg_count_before);

        // Server switch bumps epoch and rejects stale in-flight latency.
        let bookmark2 = ServerBookmark {
            id: "s2".to_string(),
            name: "Demo Two".to_string(),
            base_url: "http://two.example.org".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let client2 = MumboApiClient::new(&bookmark2.base_url).unwrap();
        let info2 = ServerInfo {
            name: "Demo Two".to_string(),
            ..info1
        };
        session
            .apply_connected(client2, bookmark2, info2, vec![root], Vec::new(), 33)
            .unwrap();
        let epoch2 = session.connection_epoch();
        let scope2 = session.session_scope_generation();
        assert_ne!(epoch1, epoch2);
        assert!(!session.apply_in_channel_latency(epoch1, scope1, 9));
        assert_eq!(session.latency_ms(), Some(33));
        assert!(session.apply_in_channel_latency(epoch2, scope2, 11));
        assert_eq!(session.latency_ms(), Some(11));

        // Disconnect clears latency_ms and rejects stale completions.
        session.disconnect().unwrap();
        assert_eq!(session.latency_ms(), None);
        assert!(!session.apply_in_channel_latency(epoch2, scope2, 4));
    }

    #[test]
    fn probe_transport_reuses_shared_instance() {
        let session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        assert!(Arc::ptr_eq(
            &session.probe_transport(),
            &session.probe_transport()
        ));
    }

    #[test]
    fn effective_local_identity_prefers_token_then_auth_account_then_guest() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let bookmark = ServerBookmark {
            id: "b1".to_string(),
            name: "Local".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: "guest-alice".to_string(),
            display_name: "Guest Alice".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let info = ServerInfo {
            name: "Local".to_string(),
            version: "0.2.0".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://127.0.0.1:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 1,
            mcp_endpoint: None,
            capabilities: None,
        };
        let root = Channel {
            id: "root".to_string(),
            parent_id: None,
            name: "General".to_string(),
            description: String::new(),
            position: 0,
            max_users: 0,
            temporary: false,
            has_password: false,
            allow_screen_share: true,
            allow_video: true,
            room_name: "mumbo-root".to_string(),
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            created_at: "2026-12-29T00:00:00Z".to_string(),
            my_permissions: None,
        };
        let client = MumboApiClient::new("http://127.0.0.1:8080").unwrap();
        session
            .apply_connected(client, bookmark, info, vec![root], Vec::new(), 10)
            .unwrap();
        assert_eq!(session.effective_local_identity(), Some("guest-alice"));
        assert_eq!(session.local_identity(), Some("guest-alice"));

        let guest_msg = session
            .send_local_direct_message("bob", "hi", Vec::new(), Vec::new(), None)
            .unwrap();
        assert_eq!(guest_msg.sender_identity, "guest-alice");

        let scope = session.capture_auth_scope();
        let auth_resp = AuthSessionResponse {
            user: mumbo_core::AuthUser {
                user_id: "usr_alice".to_string(),
                display_name: "Alice Account".to_string(),
                username: Some("alice".to_string()),
                provider: mumbo_core::AuthIdentityProvider::Local,
                external_identities: Vec::new(),
                created_at: "2026-12-29T00:00:00Z".to_string(),
                updated_at: "2026-12-29T00:00:00Z".to_string(),
                last_seen_at: "2026-12-29T00:00:00Z".to_string(),
            },
            access_token: "mbs_tok_1".to_string(),
            access_expires_at: "2026-12-29T01:00:00Z".to_string(),
            refresh_token: "mbr_tok_1".to_string(),
            refresh_expires_at: "2027-01-28T00:00:00Z".to_string(),
            family_id: "fam_1".to_string(),
            auth_method: "local_login".to_string(),
        };
        assert_eq!(
            session.apply_auth_session(&scope, &auth_resp).unwrap(),
            None
        );
        assert_eq!(session.effective_local_identity(), Some("usr_alice"));
        assert_eq!(
            session.effective_local_display_name(),
            Some("Alice Account")
        );
        assert!(session.is_signed_in_account());

        let authed_msg = session
            .send_local_direct_message("bob", "hi again", Vec::new(), Vec::new(), None)
            .unwrap();
        assert_eq!(authed_msg.sender_identity, "usr_alice");
        assert_eq!(authed_msg.sender_display_name, "Alice Account");

        // Snapshot exposes secret-free auth summary only.
        let snap_dbg = format!("{:?}", session.snapshot());
        assert!(!snap_dbg.contains("mbs_tok_1"));
        assert!(!snap_dbg.contains("mbr_tok_1"));

        // Server-confirmed join token identity takes precedence over account summary.
        let post_scope = session.capture_auth_scope();
        let join_tok = JoinTokenResponse {
            url: "ws://127.0.0.1:7880".to_string(),
            token: "lk-jwt-alice".to_string(),
            channel_id: "root".to_string(),
            room_name: "mumbo-root".to_string(),
            identity: "usr_server_confirmed".to_string(),
            display_name: "Alice".to_string(),
            audio_profile: None,
            audio_preset: None,
            allow_screen_share: true,
            allow_video: true,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-29T01:00:00Z".to_string(),
            audio_mix: None,
        };
        assert!(session
            .apply_post_auth_join_token(
                &post_scope,
                "root",
                &join_tok,
                &JoinTokenNodeRouting::default(),
                TokenServerTiming::default(),
                5,
            )
            .unwrap());
        assert_eq!(
            session.effective_local_identity(),
            Some("usr_server_confirmed")
        );
        assert!(!session.open_direct_message("usr_server_confirmed", None));
    }

    #[test]
    fn auth_session_clears_stale_guest_token_and_guards_stale_responses() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let store = Arc::new(InMemoryCredentialStore::new());
        let store_trait: Arc<dyn SecureCredentialStore> =
            Arc::clone(&store) as Arc<dyn SecureCredentialStore>;
        session.set_credential_store(store_trait);

        let bookmark = ServerBookmark {
            id: "b1".to_string(),
            name: "Local".to_string(),
            base_url: "http://127.0.0.1:8080".to_string(),
            identity: "guest-bob".to_string(),
            display_name: "Guest Bob".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let info = ServerInfo {
            name: "Local".to_string(),
            version: "0.2.0".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://127.0.0.1:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 1,
            mcp_endpoint: None,
            capabilities: None,
        };
        let root = Channel {
            id: "root".to_string(),
            parent_id: None,
            name: "General".to_string(),
            description: String::new(),
            position: 0,
            max_users: 0,
            temporary: false,
            has_password: false,
            allow_screen_share: true,
            allow_video: true,
            room_name: "mumbo-root".to_string(),
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            created_at: "2026-12-29T00:00:00Z".to_string(),
            my_permissions: None,
        };
        let client = MumboApiClient::new("http://127.0.0.1:8080").unwrap();
        session
            .apply_connected(
                client.clone(),
                bookmark.clone(),
                info.clone(),
                vec![root.clone()],
                Vec::new(),
                10,
            )
            .unwrap();
        let guest_join = JoinTokenResponse {
            url: "ws://127.0.0.1:7880".to_string(),
            token: "guest-jwt".to_string(),
            channel_id: "root".to_string(),
            room_name: "mumbo-root".to_string(),
            identity: "guest-bob".to_string(),
            display_name: "Guest Bob".to_string(),
            audio_profile: None,
            audio_preset: None,
            allow_screen_share: true,
            allow_video: true,
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            expires_at: "2026-12-29T01:00:00Z".to_string(),
            audio_mix: None,
        };
        session.apply_join_token("root", &guest_join).unwrap();
        assert_eq!(session.active_join_token(), Some("guest-jwt"));
        assert_eq!(session.active_join_token_identity(), Some("guest-bob"));

        let scope_before_auth = session.capture_auth_scope();
        let scope_gen_before = session.session_scope_generation();
        let auth_resp = AuthSessionResponse {
            user: mumbo_core::AuthUser {
                user_id: "usr_bob".to_string(),
                display_name: "Bob".to_string(),
                username: Some("bob".to_string()),
                provider: mumbo_core::AuthIdentityProvider::Local,
                external_identities: Vec::new(),
                created_at: "2026-12-29T00:00:00Z".to_string(),
                updated_at: "2026-12-29T00:00:00Z".to_string(),
                last_seen_at: "2026-12-29T00:00:00Z".to_string(),
            },
            access_token: "mbs_bob".to_string(),
            access_expires_at: "2026-12-29T01:00:00Z".to_string(),
            refresh_token: "mbr_bob".to_string(),
            refresh_expires_at: "2027-01-28T00:00:00Z".to_string(),
            family_id: "fam_bob".to_string(),
            auth_method: "local_login".to_string(),
        };
        let remint_ch = session
            .apply_auth_session(&scope_before_auth, &auth_resp)
            .unwrap();
        assert_eq!(remint_ch.as_deref(), Some("root"));
        assert!(session.active_join_token().is_none());
        assert!(session.active_join_token_identity().is_none());
        assert_ne!(session.session_scope_generation(), scope_gen_before);

        // Stale scope must be rejected without modifying credentials or identity.
        assert_eq!(
            session
                .apply_auth_session(&scope_before_auth, &auth_resp)
                .unwrap(),
            None
        );

        // If re-mint fails, stale Guest token stays cleared and voice disconnects.
        let post_scope = session.capture_auth_scope();
        assert!(session.clear_stale_session_after_remint_failure(&post_scope));
        assert!(session.active_join_token().is_none());
        assert!(!session.is_voice_connected());
        assert!(session.is_signed_in_account());

        // Transient credential-store lock preserves cached account identity (no Guest downgrade).
        store.set_simulated_read_error(Some(CredentialStoreError::InteractionNotAllowed));
        session.disconnect().unwrap();
        session
            .apply_connected(client, bookmark, info, vec![root], Vec::new(), 10)
            .unwrap();
        assert_eq!(session.effective_local_identity(), Some("usr_bob"));
        assert!(session.is_signed_in_account());
        assert!(session.is_credential_store_locked());

        // Stale logout scope after reconnect must be ignored.
        assert!(!session.apply_logout(&post_scope).unwrap());
        assert_eq!(session.effective_local_identity(), Some("usr_bob"));

        // Explicit logout with current scope wipes stored creds & reverts to Guest.
        store.set_simulated_read_error(None);
        let cur_scope = session.capture_auth_scope();
        assert!(session.apply_logout(&cur_scope).unwrap());
        assert!(!session.is_signed_in_account());
        assert_eq!(session.effective_local_identity(), Some("guest-bob"));
        assert!(store
            .load_auth_session("http://127.0.0.1:8080")
            .unwrap()
            .is_none());
    }

    fn test_server_info(name: &str) -> ServerInfo {
        ServerInfo {
            name: name.to_string(),
            version: "0.2.0".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://127.0.0.1:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 1,
            mcp_endpoint: None,
            capabilities: None,
        }
    }

    fn test_root_channel() -> Channel {
        Channel {
            id: "root".to_string(),
            parent_id: None,
            name: "General".to_string(),
            description: String::new(),
            position: 0,
            max_users: 0,
            temporary: false,
            has_password: false,
            allow_screen_share: true,
            allow_video: true,
            room_name: "mumbo-root".to_string(),
            e2ee_enabled: false,
            e2ee_mode: "none".to_string(),
            created_at: "2026-12-29T00:00:00Z".to_string(),
            my_permissions: None,
        }
    }

    fn test_auth_response(
        user_id: &str,
        username: &str,
        display_name: &str,
        access_token: &str,
        access_expires_at: &str,
        refresh_token: &str,
    ) -> AuthSessionResponse {
        AuthSessionResponse {
            user: mumbo_core::AuthUser {
                user_id: user_id.to_string(),
                display_name: display_name.to_string(),
                username: Some(username.to_string()),
                provider: mumbo_core::AuthIdentityProvider::Local,
                external_identities: Vec::new(),
                created_at: "2026-12-29T00:00:00Z".to_string(),
                updated_at: "2026-12-29T00:00:00Z".to_string(),
                last_seen_at: "2026-12-29T00:00:00Z".to_string(),
            },
            access_token: access_token.to_string(),
            access_expires_at: access_expires_at.to_string(),
            refresh_token: refresh_token.to_string(),
            refresh_expires_at: "2027-01-28T00:00:00Z".to_string(),
            family_id: "fam_test".to_string(),
            auth_method: "local_login".to_string(),
        }
    }

    type RecordedHttpCall = (String, String, Option<String>, Option<String>);
    type MockHttpHandler = dyn Fn(&crate::api::HttpRequest) -> Result<crate::api::HttpResponse, ApiError>
        + Send
        + Sync;

    struct ScriptedAuthTransport {
        calls: std::sync::Mutex<Vec<RecordedHttpCall>>,
        handler: Box<MockHttpHandler>,
    }

    impl crate::api::HttpTransport for ScriptedAuthTransport {
        fn send(
            &self,
            request: &crate::api::HttpRequest,
        ) -> Result<crate::api::HttpResponse, ApiError> {
            let auth_hdr = request
                .headers
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case("authorization"))
                .map(|(_, v)| v.clone());
            let body_str = request
                .body
                .as_ref()
                .map(|b| String::from_utf8_lossy(b).into_owned());
            self.calls.lock().unwrap().push((
                request.method.clone(),
                request.url.clone(),
                auth_hdr,
                body_str,
            ));
            (self.handler)(request)
        }
    }

    #[test]
    fn disconnect_preserves_creds_while_logout_clears_session_and_password() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let store = Arc::new(InMemoryCredentialStore::new());
        session.set_credential_store(Arc::clone(&store) as Arc<dyn SecureCredentialStore>);

        let bm = ServerBookmark {
            id: "acc-1".to_string(),
            name: "Main".to_string(),
            base_url: "HTTPS://Voice.Example.COM:443/team/".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Account,
            saved_username: Some("alice".to_string()),
            remember_password: true,
        };
        session.add_or_update_bookmark(bm.clone());
        let client = MumboApiClient::new(&bm.base_url).unwrap();
        session
            .apply_connected(
                client,
                bm,
                test_server_info("Main"),
                vec![test_root_channel()],
                Vec::new(),
                8,
            )
            .unwrap();

        let scope = session.capture_auth_scope();
        let resp = test_auth_response(
            "usr_alice",
            "alice",
            "usr_alice",
            "mbs_1",
            "2026-12-29T13:00:00Z",
            "mbr_1",
        );
        session.apply_auth_session(&scope, &resp).unwrap();
        // Display name must prefer username over raw usr_ ID.
        assert_eq!(session.effective_local_display_name(), Some("alice"));
        // Canonicalized URL stored in credential store.
        let stored = store
            .load_auth_session("https://voice.example.com/team")
            .unwrap()
            .expect("canonical stored session");
        assert_eq!(
            stored.canonical_server_url,
            "https://voice.example.com/team"
        );

        session
            .save_remembered_account_password(
                "https://voice.example.com/team",
                "alice",
                "pw-secret",
            )
            .unwrap();

        // Leave Server / disconnect MUST keep both session and remembered password.
        session.disconnect().unwrap();
        assert!(store
            .load_auth_session("https://voice.example.com/team")
            .unwrap()
            .is_some());
        assert_eq!(
            store
                .load_account_password("https://voice.example.com/team")
                .unwrap()
                .as_deref(),
            Some("pw-secret")
        );
        assert!(session
            .hydrated_identities()
            .contains_key("https://voice.example.com/team"));

        // Explicit Sign Out clears BOTH session AND saved password + bookmark remember flag.
        session
            .apply_logout_for_server("https://voice.example.com/team")
            .unwrap();
        assert!(store
            .load_auth_session("https://voice.example.com/team")
            .unwrap()
            .is_none());
        assert_eq!(
            store
                .load_account_password("https://voice.example.com/team")
                .unwrap(),
            None
        );
        assert!(!session.bookmarks()[0].remember_password);
    }

    #[test]
    fn multi_bookmark_ref_counted_cleanup_and_owner_binding_fail_closed() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let store = Arc::new(InMemoryCredentialStore::new());
        session.set_credential_store(Arc::clone(&store) as Arc<dyn SecureCredentialStore>);

        let bm1 = ServerBookmark {
            id: "bm-1".to_string(),
            name: "One".to_string(),
            base_url: "https://voice.example.com/team".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Account,
            saved_username: Some("alice".to_string()),
            remember_password: true,
        };
        let bm2 = ServerBookmark {
            id: "bm-2".to_string(),
            name: "Two".to_string(),
            base_url: "HTTPS://VOICE.EXAMPLE.COM:443/team/".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice Alt".to_string(),
            auth_mode: BookmarkAuthMode::Account,
            saved_username: Some("alice".to_string()),
            remember_password: true,
        };
        let bm_bob = ServerBookmark {
            id: "bm-bob".to_string(),
            name: "Bob".to_string(),
            base_url: "https://voice.example.com/team".to_string(),
            identity: "bob".to_string(),
            display_name: "Bob".to_string(),
            auth_mode: BookmarkAuthMode::Account,
            saved_username: Some("bob".to_string()),
            remember_password: true,
        };
        session.add_or_update_bookmark(bm1.clone());
        session.add_or_update_bookmark(bm2.clone());
        session.add_or_update_bookmark(bm_bob);
        session
            .save_remembered_account_password("https://voice.example.com/team", "alice", "alice-pw")
            .unwrap();

        // Owner binding: alice gets password; bob and empty username fail closed!
        assert_eq!(
            session
                .load_bound_account_password("https://voice.example.com/team", "alice")
                .unwrap()
                .as_deref(),
            Some("alice-pw")
        );
        assert_eq!(
            session
                .load_bound_account_password("https://voice.example.com/team", "bob")
                .unwrap(),
            None
        );
        assert_eq!(
            session
                .load_bound_account_password("https://voice.example.com/team", "")
                .unwrap(),
            None
        );

        // Removing bob's bookmark MUST NOT delete alice's password.
        assert!(session.remove_bookmark("bm-bob"));
        assert_eq!(
            store
                .load_account_password("https://voice.example.com/team")
                .unwrap()
                .as_deref(),
            Some("alice-pw")
        );

        // Removing bm-1 while bm-2 still opts in MUST keep alice's password.
        assert!(session.remove_bookmark("bm-1"));
        assert_eq!(
            store
                .load_account_password("https://voice.example.com/team")
                .unwrap()
                .as_deref(),
            Some("alice-pw")
        );

        // Unchecking remember_password on the LAST opted-in bookmark (bm-2) deletes immediately.
        let mut bm2_off = bm2;
        bm2_off.remember_password = false;
        session.add_or_update_bookmark(bm2_off);
        assert_eq!(
            store
                .load_account_password("https://voice.example.com/team")
                .unwrap(),
            None
        );
        assert!(session
            .remembered_password_owner("https://voice.example.com/team")
            .is_none());

        // Raw password stored without owner metadata MUST fail closed (no cross-account reuse).
        store
            .save_account_password("https://voice.example.com/team", "orphan-pw")
            .unwrap();
        assert_eq!(
            session
                .load_bound_account_password("https://voice.example.com/team", "alice")
                .unwrap(),
            None
        );
    }

    #[test]
    fn guest_quick_connect_preserves_password_and_connect_gen_blocks_stale_writeback() {
        let mut session = MumboSessionState::new(Box::new(MockVoiceTransport::new()));
        let store = Arc::new(InMemoryCredentialStore::new());
        session.set_credential_store(Arc::clone(&store) as Arc<dyn SecureCredentialStore>);

        let url = "https://a.example.com";
        session
            .save_remembered_account_password(url, "alice", "alice-pw")
            .unwrap();

        // Guest mode prepare_pre_connect_auth MUST NOT delete saved account password.
        let guest_bm = ServerBookmark {
            id: "guest-a".to_string(),
            name: "A".to_string(),
            base_url: url.to_string(),
            identity: "visitor".to_string(),
            display_name: "Visitor".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let client_a = MumboApiClient::new(url).unwrap();
        let pre = prepare_pre_connect_auth(
            &client_a,
            &guest_bm,
            None,
            None,
            store.as_ref(),
            Some("alice"),
            true,
            0,
        )
        .unwrap();
        assert_eq!(pre.password_action, PreConnectPasswordAction::None);
        assert_eq!(
            store.load_account_password(url).unwrap().as_deref(),
            Some("alice-pw")
        );

        // Connect to Server A first.
        session
            .apply_connected(
                client_a.clone(),
                guest_bm.clone(),
                test_server_info("Server A"),
                vec![test_root_channel()],
                Vec::new(),
                12,
            )
            .unwrap();
        let gen_b = session.begin_connect_attempt();
        // Disconnect invalidates gen_b!
        session.disconnect().unwrap();
        assert!(!session.is_connect_attempt_current(gen_b));

        let stale_resp = test_auth_response(
            "usr_b",
            "bob",
            "Bob",
            "mbs_b",
            "2026-12-29T13:00:00Z",
            "mbr_b",
        );
        let stale_pre = PreConnectAuthResult {
            canonical_server_url: "https://b.example.com".to_string(),
            session_to_save: Some(build_stored_session_from_response(
                "https://b.example.com",
                &stale_resp,
                Vec::new(),
            )),
            summary: None,
            access_token: Some("mbs_b".to_string()),
            password_action: PreConnectPasswordAction::Save {
                username: "bob".to_string(),
                password: "bob-pw".to_string(),
            },
            is_credential_store_locked: false,
            persistence_warning: None,
        };
        let client_b = MumboApiClient::new("https://b.example.com").unwrap();
        let committed = session
            .apply_connected_with_pre_auth(
                gen_b,
                client_b,
                ServerBookmark {
                    id: "b".to_string(),
                    name: "B".to_string(),
                    base_url: "https://b.example.com".to_string(),
                    identity: "bob".to_string(),
                    display_name: "Bob".to_string(),
                    auth_mode: BookmarkAuthMode::Account,
                    saved_username: Some("bob".to_string()),
                    remember_password: true,
                },
                test_server_info("Server B"),
                vec![test_root_channel()],
                Vec::new(),
                10,
                Some(stale_pre),
            )
            .unwrap();
        assert!(!committed);
        assert!(!session.is_connected());
        assert!(store
            .load_auth_session("https://b.example.com")
            .unwrap()
            .is_none());
        assert!(store
            .load_account_password("https://b.example.com")
            .unwrap()
            .is_none());

        // Rollback check: failing pre-connect auth to B keeps A active and intact.
        session
            .apply_connected(
                client_a,
                guest_bm,
                test_server_info("Server A"),
                vec![test_root_channel()],
                Vec::new(),
                12,
            )
            .unwrap();
        let failing_transport = Arc::new(ScriptedAuthTransport {
            calls: std::sync::Mutex::new(Vec::new()),
            handler: Box::new(|_| {
                Ok(crate::api::HttpResponse {
                    status: 401,
                    headers: Vec::new(),
                    body: br#"{"error":"invalid_credentials","message":"bad"}"#.to_vec(),
                })
            }),
        });
        let failing_client =
            MumboApiClient::with_transport("https://b.example.com", failing_transport).unwrap();
        let bm_b = ServerBookmark {
            id: "b".to_string(),
            name: "B".to_string(),
            base_url: "https://b.example.com".to_string(),
            identity: "bob".to_string(),
            display_name: "Bob".to_string(),
            auth_mode: BookmarkAuthMode::Account,
            saved_username: Some("bob".to_string()),
            remember_password: false,
        };
        let err = prepare_pre_connect_auth(
            &failing_client,
            &bm_b,
            Some("wrong-pw"),
            Some(false),
            store.as_ref(),
            None,
            false,
            0,
        )
        .unwrap_err();
        assert!(matches!(err, PreConnectAuthError::AuthFailed(_)));
        assert!(session.is_connected());
        assert_eq!(
            session.server_info().map(|s| s.name.as_str()),
            Some("Server A")
        );
    }

    #[test]
    fn auto_refresh_and_remembered_password_reauth_fallback() {
        let now_ms =
            mumbo_core::channel_switch::parse_rfc3339_millis("2026-12-29T12:00:00Z").unwrap();
        let store = InMemoryCredentialStore::new();
        let url = "https://voice.example.com";
        let near_expiry = test_auth_response(
            "usr_alice",
            "alice",
            "Alice",
            "mbs_old",
            "2026-12-29T12:00:45Z", // 45s <= 60s triggers refresh!
            "mbr_old",
        );
        store
            .save_auth_session(&build_stored_session_from_response(
                url,
                &near_expiry,
                vec!["member".to_string()],
            ))
            .unwrap();
        let bm = ServerBookmark {
            id: "bm".to_string(),
            name: "Main".to_string(),
            base_url: url.to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Account,
            saved_username: Some("alice".to_string()),
            remember_password: true,
        };

        // Case 1: Refresh succeeds and rotates tokens.
        let refresh_transport = Arc::new(ScriptedAuthTransport {
            calls: std::sync::Mutex::new(Vec::new()),
            handler: Box::new(|req| {
                assert!(req.url.ends_with("/api/v1/auth/refresh"));
                let resp = test_auth_response(
                    "usr_alice",
                    "alice",
                    "Alice",
                    "mbs_rotated",
                    "2026-12-29T13:00:00Z",
                    "mbr_rotated",
                );
                Ok(crate::api::HttpResponse {
                    status: 200,
                    headers: Vec::new(),
                    body: serde_json::to_vec(&resp).unwrap(),
                })
            }),
        });
        let client_ok = MumboApiClient::with_transport(url, refresh_transport).unwrap();
        let res = prepare_pre_connect_auth(
            &client_ok,
            &bm,
            None,
            None,
            &store,
            Some("alice"),
            true,
            now_ms,
        )
        .unwrap();
        assert_eq!(res.access_token.as_deref(), Some("mbs_rotated"));
        assert_eq!(
            res.session_to_save
                .as_ref()
                .map(|s| s.refresh_token.as_str()),
            Some("mbr_rotated")
        );

        // Case 2: Refresh rejected (401) + mismatched owner MUST fail closed (no cross-account reauth!).
        store.save_account_password(url, "bob-pw").unwrap();
        let fail_refresh_transport = Arc::new(ScriptedAuthTransport {
            calls: std::sync::Mutex::new(Vec::new()),
            handler: Box::new(|req| {
                if req.url.ends_with("/api/v1/auth/refresh") {
                    return Ok(crate::api::HttpResponse {
                        status: 401,
                        headers: Vec::new(),
                        body: br#"{"error":"session_revoked","message":"revoked"}"#.to_vec(),
                    });
                }
                panic!("must not call login with mismatched owner!");
            }),
        });
        let client_mismatch = MumboApiClient::with_transport(url, fail_refresh_transport).unwrap();
        let err_mismatch = prepare_pre_connect_auth(
            &client_mismatch,
            &bm,
            None,
            None,
            &store,
            Some("bob"),
            true,
            now_ms,
        )
        .unwrap_err();
        assert_eq!(err_mismatch, PreConnectAuthError::SessionExpired);

        // Case 3: Refresh rejected (401) + matching owner ("alice") transparently calls local_login.
        store.save_account_password(url, "alice-pw").unwrap();
        let reauth_transport = Arc::new(ScriptedAuthTransport {
            calls: std::sync::Mutex::new(Vec::new()),
            handler: Box::new(|req| {
                if req.url.ends_with("/api/v1/auth/refresh") {
                    return Ok(crate::api::HttpResponse {
                        status: 401,
                        headers: Vec::new(),
                        body: br#"{"error":"session_revoked","message":"revoked"}"#.to_vec(),
                    });
                }
                assert!(req.url.ends_with("/api/v1/auth/session"));
                let body = String::from_utf8_lossy(req.body.as_deref().unwrap());
                assert!(body.contains(r#""mode":"local_login""#));
                assert!(body.contains(r#""username":"alice""#));
                assert!(body.contains(r#""password":"alice-pw""#));
                let resp = test_auth_response(
                    "usr_alice",
                    "alice",
                    "Alice",
                    "mbs_reauthed",
                    "2026-12-29T13:00:00Z",
                    "mbr_reauthed",
                );
                Ok(crate::api::HttpResponse {
                    status: 200,
                    headers: Vec::new(),
                    body: serde_json::to_vec(&resp).unwrap(),
                })
            }),
        });
        let client_reauth = MumboApiClient::with_transport(url, reauth_transport).unwrap();
        let reauth_res = prepare_pre_connect_auth(
            &client_reauth,
            &bm,
            None,
            None,
            &store,
            Some("alice"),
            true,
            now_ms,
        )
        .unwrap();
        assert_eq!(reauth_res.access_token.as_deref(), Some("mbs_reauthed"));
    }

    #[test]
    fn pre_connect_account_login_runs_before_join_token_and_passes_bearer() {
        let url = "https://voice.example.com";
        let store = InMemoryCredentialStore::new();
        let transport = Arc::new(ScriptedAuthTransport {
            calls: std::sync::Mutex::new(Vec::new()),
            handler: Box::new(|req| {
                if req.url.ends_with("/api/v1/auth/session") {
                    let resp = test_auth_response(
                        "usr_alice",
                        "alice",
                        "Alice",
                        "mbs_pre",
                        "2026-12-29T13:00:00Z",
                        "mbr_pre",
                    );
                    return Ok(crate::api::HttpResponse {
                        status: 200,
                        headers: Vec::new(),
                        body: serde_json::to_vec(&resp).unwrap(),
                    });
                }
                if req.url.ends_with("/healthz") {
                    return Ok(crate::api::HttpResponse {
                        status: 200,
                        headers: Vec::new(),
                        body: br#"{"status":"ok"}"#.to_vec(),
                    });
                }
                if req.url.ends_with("/api/v1/server") {
                    return Ok(crate::api::HttpResponse {
                        status: 200,
                        headers: Vec::new(),
                        body: serde_json::to_vec(&test_server_info("Main")).unwrap(),
                    });
                }
                if req.url.ends_with("/api/v1/channels") {
                    return Ok(crate::api::HttpResponse {
                        status: 200,
                        headers: Vec::new(),
                        body: serde_json::to_vec(&serde_json::json!({
                            "channels": [test_root_channel()]
                        }))
                        .unwrap(),
                    });
                }
                if req.url.ends_with("/api/v1/presence") {
                    return Ok(crate::api::HttpResponse {
                        status: 200,
                        headers: Vec::new(),
                        body: br#"{"participants":[]}"#.to_vec(),
                    });
                }
                if req.url.contains("/token") {
                    let tok = JoinTokenResponse {
                        url: "ws://127.0.0.1:7880".to_string(),
                        token: "lk-jwt-authed".to_string(),
                        channel_id: "root".to_string(),
                        room_name: "mumbo-root".to_string(),
                        identity: "usr_alice".to_string(),
                        display_name: "Alice".to_string(),
                        audio_profile: None,
                        audio_preset: None,
                        allow_screen_share: true,
                        allow_video: true,
                        e2ee_enabled: false,
                        e2ee_mode: "none".to_string(),
                        expires_at: "2026-12-29T13:00:00Z".to_string(),
                        audio_mix: None,
                    };
                    return Ok(crate::api::HttpResponse {
                        status: 200,
                        headers: Vec::new(),
                        body: serde_json::to_vec(&tok).unwrap(),
                    });
                }
                Ok(crate::api::HttpResponse {
                    status: 404,
                    headers: Vec::new(),
                    body: br#"{"error":"not_found"}"#.to_vec(),
                })
            }),
        });
        let client =
            MumboApiClient::with_transport(url, Arc::clone(&transport) as Arc<dyn HttpTransport>)
                .unwrap();
        let bm = ServerBookmark {
            id: "bm".to_string(),
            name: "Main".to_string(),
            base_url: url.to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Account,
            saved_username: Some("alice".to_string()),
            remember_password: true,
        };
        let pre = prepare_pre_connect_auth(
            &client,
            &bm,
            Some("pw-123"),
            Some(true),
            &store,
            None,
            true,
            0,
        )
        .unwrap();
        assert_eq!(pre.access_token.as_deref(), Some("mbs_pre"));
        assert!(matches!(
            pre.password_action,
            PreConnectPasswordAction::Save { .. }
        ));
        let _bundle = fetch_connect_bundle_with_auth(
            &client,
            &bm,
            Some("root"),
            pre.access_token.as_deref(),
            pre.summary.as_ref().map(|s| s.user_id.as_str()),
            pre.summary.as_ref().map(|s| s.preferred_display_label()),
        )
        .unwrap();

        let calls = transport.calls.lock().unwrap();
        let login_idx = calls
            .iter()
            .position(|(_, u, _, _)| u.ends_with("/api/v1/auth/session"))
            .expect("login call");
        let token_idx = calls
            .iter()
            .position(|(_, u, _, _)| u.contains("/token"))
            .expect("token call");
        assert!(login_idx < token_idx);
        assert_eq!(calls[token_idx].2.as_deref(), Some("Bearer mbs_pre"));
        let token_calls = calls
            .iter()
            .filter(|(_, u, _, _)| u.contains("/token"))
            .count();
        assert_eq!(token_calls, 1);
    }

    #[test]
    fn bookmark_json_backward_compat_permissions_and_secret_stripping() {
        let legacy_json = r#"[
            {"id":"old-1","name":"Legacy","base_url":"https://legacy.example.com","identity":"pat","display_name":"Pat"}
        ]"#;
        let parsed = import_bookmarks_json(legacy_json).unwrap();
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].auth_mode, BookmarkAuthMode::Guest);
        assert_eq!(parsed[0].saved_username, None);
        assert!(!parsed[0].remember_password);

        let account_bm = ServerBookmark {
            id: "acc-1".to_string(),
            name: "Account".to_string(),
            base_url: "https://voice.example.com".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Account,
            saved_username: Some("alice".to_string()),
            remember_password: true,
        };
        let exported = export_bookmarks_json(std::slice::from_ref(&account_bm)).unwrap();
        assert!(exported.contains(r#""remember_password": false"#));
        assert!(!exported.contains("\"password\""));

        let bad_import = r#"[{"id":"x","name":"X","base_url":"https://x.test","identity":"a","display_name":"A","password":"leak"}]"#;
        assert_eq!(
            import_bookmarks_json(bad_import),
            Err(BookmarkImportError::ForbiddenSecretField(
                "password".to_string()
            ))
        );
        for key in ["accessToken", "refreshToken", "accountPassword"] {
            let bad = format!(
                r#"[{{"id":"x","name":"X","base_url":"https://x.test","identity":"a","display_name":"A","{key}":"leak"}}]"#
            );
            assert_eq!(
                import_bookmarks_json(&bad),
                Err(BookmarkImportError::ForbiddenSecretField(key.to_string()))
            );
        }
        let usr_bm = ServerBookmark {
            id: "u-1".to_string(),
            name: "Usr".to_string(),
            base_url: "https://voice.example.com".to_string(),
            identity: "usr_abc".to_string(),
            display_name: "usr_abc".to_string(),
            auth_mode: BookmarkAuthMode::Account,
            saved_username: None,
            remember_password: false,
        };
        assert_eq!(usr_bm.display_subtitle_identity(), "Account");

        let tmp_dir = std::env::temp_dir().join(format!(
            "mumbo-linux-bookmarks-test-{}-{}",
            std::process::id(),
            current_unix_ms()
        ));
        let path = tmp_dir.join("bookmarks.json");
        let mut owners = HashMap::new();
        owners.insert("https://voice.example.com".to_string(), "alice".to_string());
        save_bookmarks_to_path(&path, &[account_bm], &owners).unwrap();
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let file_mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            let dir_mode = std::fs::metadata(&tmp_dir).unwrap().permissions().mode() & 0o777;
            assert_eq!(file_mode, 0o600);
            assert_eq!(dir_mode, 0o700);
        }
        let (loaded, loaded_owners) = load_bookmarks_from_path(&path).unwrap();
        assert_eq!(loaded.len(), 1);
        assert!(loaded[0].remember_password);
        assert_eq!(
            loaded_owners
                .get("https://voice.example.com")
                .map(String::as_str),
            Some("alice")
        );
        let _ = std::fs::remove_dir_all(&tmp_dir);
    }
}

#[cfg(test)]
mod audio_mix_tests {
    use super::*;
    use crate::api::{HttpRequest, HttpResponse};
    use crate::voice::{MockVoiceTransport, AUDIO_MIX_ACK_TIMEOUT_MS, AUDIO_MIX_GRACE_MS};
    use std::sync::{Arc, Mutex};

    struct ScriptedHttp {
        responses: Mutex<std::collections::VecDeque<HttpResponse>>,
        recorded: Mutex<Vec<HttpRequest>>,
    }

    impl ScriptedHttp {
        fn new(responses: Vec<HttpResponse>) -> Arc<Self> {
            Arc::new(Self {
                responses: Mutex::new(responses.into()),
                recorded: Mutex::new(Vec::new()),
            })
        }

        fn recorded(&self) -> Vec<HttpRequest> {
            self.recorded.lock().unwrap().clone()
        }
    }

    impl HttpTransport for ScriptedHttp {
        fn send(&self, request: &HttpRequest) -> Result<HttpResponse, ApiError> {
            self.recorded.lock().unwrap().push(request.clone());
            self.responses
                .lock()
                .unwrap()
                .pop_front()
                .ok_or_else(|| ApiError::Transport("no scripted HTTP response".to_string()))
        }
    }

    fn json_resp(status: u16, body: &str) -> HttpResponse {
        HttpResponse {
            status,
            headers: vec![("Content-Type".to_string(), "application/json".to_string())],
            body: body.as_bytes().to_vec(),
        }
    }

    fn make_mixed_token(
        channel_id: &str,
        mode: DownlinkAudioMode,
        reason: AudioMixReason,
        e2ee: bool,
        expires_at: &str,
    ) -> JoinTokenResponse {
        JoinTokenResponse {
            url: "ws://127.0.0.1:7880".to_string(),
            token: format!("jwt-{channel_id}-secret"),
            channel_id: channel_id.to_string(),
            room_name: format!("mumbo-{channel_id}"),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            audio_profile: Some("voice".to_string()),
            audio_preset: None,
            allow_screen_share: false,
            allow_video: false,
            e2ee_enabled: e2ee,
            e2ee_mode: if e2ee {
                "sframe_shared_key".to_string()
            } else {
                "none".to_string()
            },
            expires_at: expires_at.to_string(),
            audio_mix: Some(TokenAudioMixConfig {
                mode,
                reason,
                mixer_identity: DEFAULT_MIXER_IDENTITY.to_string(),
                mix_track_name: mix_track_name_for("alice"),
                sample_rate_hz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
                channels: DEFAULT_AUDIO_MIX_CHANNELS,
            }),
        }
    }

    fn connected_session_with_http(
        http: Arc<ScriptedHttp>,
        server_url: &str,
        server_audio_mix: bool,
    ) -> MumboSessionState {
        let mut session = MumboSessionState::with_http_transport(
            Box::new(MockVoiceTransport::new()),
            Some(http.clone()),
        );
        let client = MumboApiClient::with_transport(server_url, http).unwrap();
        let bookmark = ServerBookmark {
            id: "test-bm".to_string(),
            name: "Test".to_string(),
            base_url: server_url.to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let info = ServerInfo {
            name: "Test".to_string(),
            version: "0.2.0".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://127.0.0.1:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 2,
            mcp_endpoint: None,
            capabilities: server_audio_mix.then_some(mumbo_core::ServerCapabilities {
                server_audio_mix: true,
                default_downlink_audio_mode: Some(DownlinkAudioMode::Mixed),
            }),
        };
        let channels = vec![
            Channel {
                id: "root".to_string(),
                parent_id: None,
                name: "Lobby".to_string(),
                description: String::new(),
                position: 0,
                max_users: 0,
                allow_screen_share: false,
                allow_video: false,
                temporary: false,
                room_name: "mumbo-root".to_string(),
                e2ee_enabled: false,
                e2ee_mode: "none".to_string(),
                has_password: false,
                created_at: "2027-01-01T00:00:00Z".to_string(),
                my_permissions: None,
            },
            Channel {
                id: "e2ee-ch".to_string(),
                parent_id: None,
                name: "Encrypted".to_string(),
                description: String::new(),
                position: 1,
                max_users: 0,
                allow_screen_share: false,
                allow_video: false,
                temporary: false,
                room_name: "mumbo-e2ee-ch".to_string(),
                e2ee_enabled: true,
                e2ee_mode: "sframe_shared_key".to_string(),
                has_password: false,
                created_at: "2027-01-01T00:00:00Z".to_string(),
                my_permissions: None,
            },
        ];
        let gen = session.begin_connect_attempt();
        assert!(session
            .apply_connected_with_pre_auth(gen, client, bookmark, info, channels, vec![], 12, None)
            .unwrap());
        session.set_server_capabilities(ServerCapabilities {
            server_audio_mix: server_audio_mix.then_some(true),
            default_downlink_audio_mode: server_audio_mix.then(|| "mixed".to_string()),
            ..ServerCapabilities::default()
        });
        session
    }

    #[test]
    fn audio_mix_debounced_volume_mute_coalesces_50ms_and_cancels_on_room_switch() {
        let http = ScriptedHttp::new(vec![json_resp(
            200,
            r#"{"mode":"mixed","reason":"default","revision":1,"applied_revision":1,"sync_state":"applied","speakers":{"bob":{"volume":2.1,"muted":true,"split":false}}}"#,
        )]);
        let mut session = connected_session_with_http(http.clone(), "http://127.0.0.1:8080", true);
        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            10,
        );
        let _ = session
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixTrackSubscribed, 12);
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            15,
        );
        session.tick_audio_mix_at(16);

        // Rapid slider drags + mute toggle within <50ms must coalesce into a single PUT.
        session.set_user_volume_at("bob", 1.2, 100);
        session.set_user_volume_at("bob", 1.5, 115);
        session.set_user_volume_at("bob", 2.1, 130);
        session.set_user_muted_at("bob", true, 140);

        // Before 140 + 50ms debounce window expires: nothing dispatched.
        assert!(!session.flush_due_audio_mix_network_work_at(180));
        assert!(http.recorded().is_empty());

        // At t = 190ms (140 + 50): single coalesced PUT fires with final values.
        assert!(session.flush_due_audio_mix_network_work_at(190));
        let reqs = http.recorded();
        assert_eq!(reqs.len(), 1);
        assert_eq!(reqs[0].method, "PUT");
        assert!(reqs[0]
            .url
            .ends_with("/api/v1/channels/root/audio-mix/preferences"));
        let body = String::from_utf8(reqs[0].body.clone().unwrap()).unwrap();
        assert!(body.contains("\"muted\":true"));
        assert!(body.contains("2.1"));

        // Non-split speaker in Mixed mode never writes local gain directly.
        assert_eq!(session.voice.remote_speaker_local_gain("bob"), None);

        // Pending debounce is cancelled immediately on channel switch / leave.
        session.set_user_volume_at("bob", 0.5, 250);
        let _ = session.begin_channel_switch("e2ee-ch");
        assert!(session.take_due_audio_mix_network_work_at(500).is_none());
    }

    #[test]
    fn audio_mix_persisted_per_server_split_hydrates_on_join_late_join_and_disk_roundtrip() {
        let tmp_dir = std::env::temp_dir().join(format!(
            "mumbo-linux-audio-mix-prefs-{}-{}",
            std::process::id(),
            current_unix_ms()
        ));
        let prefs_path = tmp_dir.join("audio_preferences.json");

        let http_a = ScriptedHttp::new(vec![
            // Join hydration PUT returns server_rev=6 while applied=5 (reconnected room!).
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":6,"applied_revision":5,"sync_state":"pending","speakers":{"bob":{"volume":1.6,"muted":false,"split":true}}}"#,
            ),
            // Late-join hydration PUT returns server_rev=7, applied=6 (still pending -> must NOT subscribe raw track yet!).
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":7,"applied_revision":6,"sync_state":"pending","speakers":{"bob":{"volume":1.6,"muted":false,"split":true}}}"#,
            ),
            // Follow-up GET ACK returns applied_revision=7 -> NOW bob subscribes cleanly!
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":7,"applied_revision":7,"sync_state":"applied","speakers":{"bob":{"volume":1.6,"muted":false,"split":true}}}"#,
            ),
        ]);
        let mut session =
            connected_session_with_http(http_a.clone(), "http://server-a.local:8080", true);
        session.set_audio_preferences_path(Some(prefs_path.clone()));
        session.set_user_volume_at("bob", 1.6, 10);
        session.set_user_manual_split_at("bob", true, 12);

        // Verify disk persistence round-trip & isolation across servers.
        let (loaded_mode, loaded_map) = load_audio_preferences_from_path(&prefs_path).unwrap();
        assert_eq!(loaded_mode, DownlinkAudioMode::Mixed);
        let server_a_key = normalize_server_key("http://server-a.local:8080");
        assert!(loaded_map[&server_a_key]["bob"].manual_split);
        assert!((loaded_map[&server_a_key]["bob"].volume - 1.6).abs() < 1e-6);

        // Join channel in Mixed mode -> immediately hydrates persisted bob preference.
        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        assert!(session.flush_due_audio_mix_network_work_at(20));

        // Even though server returned applied_revision=5 (> local_rev 1), server_rev was 6 so
        // local_rev 1 was NOT prematurely ACKed!
        assert!(!session
            .downlink_audio_status()
            .split_identities
            .contains("bob"));

        // Bob late-joins the room -> triggers hydration PUT and waits for server_rev=7 ACK.
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            30,
        );
        session.tick_audio_mix_at(35);
        assert!(session.flush_due_audio_mix_network_work_at(35));
        assert!(
            !session
                .downlink_audio_status()
                .split_identities
                .contains("bob"),
            "anti-double-audio: bob must remain unsubscribed while server_rev=7 is pending"
        );

        // Poll GET at +100ms receives applied_revision=7 -> coordinator emits SubscribeDirect!
        assert!(session.flush_due_audio_mix_network_work_at(140));
        assert!(session
            .downlink_audio_status()
            .split_identities
            .contains("bob"));

        // Once direct track subscribes, local gain is seeded to persisted 1.6.
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::DirectTrackSubscribed {
                identity: "bob".to_string(),
            },
            150,
        );
        session.tick_audio_mix_at(155);
        assert!((session.voice.remote_speaker_local_gain("bob").unwrap() - 1.6).abs() < 1e-4);

        // Connecting to a different server isolates server A's split preference.
        let http_b = ScriptedHttp::new(vec![]);
        let mut session_b = connected_session_with_http(http_b, "http://server-b.local:8080", true);
        session_b.set_audio_preferences_path(Some(prefs_path.clone()));
        session_b.load_audio_preferences_from_disk().unwrap();
        assert!(!session_b.user_audio_setting("bob").manual_split);

        let _ = std::fs::remove_dir_all(&tmp_dir);
    }

    #[test]
    fn audio_mix_auto_split_on_remote_user_effects_and_auto_refold_anti_double_audio() {
        let http = ScriptedHttp::new(vec![
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":1,"applied_revision":1,"sync_state":"applied","speakers":{"bob":{"volume":1.0,"muted":false,"split":true}}}"#,
            ),
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":2,"applied_revision":2,"sync_state":"applied","speakers":{"bob":{"volume":1.0,"muted":false,"split":false}}}"#,
            ),
        ]);
        let mut session = connected_session_with_http(http.clone(), "http://127.0.0.1:8080", true);
        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            10,
        );
        session.tick_audio_mix_at(12);

        // Adding enabled local FX on remoteUser:bob triggers automatic split-out.
        let fx_id = session.add_remote_user_effect_at("remoteUser:bob", "Vocal De-Esser", true, 20);
        assert!(session.has_enabled_remote_user_effects("bob"));
        // Pending before ACK: raw track is NOT subscribed yet (anti-double-audio).
        assert!(session
            .downlink_audio_status()
            .pending_split_identities
            .contains("bob"));
        assert!(!session
            .downlink_audio_status()
            .split_identities
            .contains("bob"));

        // Dispatch PUT and receive ACK -> bob transitions to split.
        assert!(session.flush_due_audio_mix_network_work_at(20));
        assert!(session
            .downlink_audio_status()
            .split_identities
            .contains("bob"));
        let ctrl = session.per_user_audio_mix_control_state("bob");
        assert_eq!(ctrl.badge_kind, AudioMixBadgeKind::SplitTrackLocalFx);
        assert!(ctrl.is_toggle_disabled);
        assert_eq!(
            ctrl.tooltip,
            Some("Disable or remove local effects to return to Server Mix.")
        );

        // Bypassing/removing last enabled FX while manual_split == false auto re-folds:
        // raw track is unsubscribed FIRST, THEN PUT { split: false } is dispatched.
        assert!(session.remove_remote_user_effect_at("bob", &fx_id, 40));
        assert!(
            !session
                .downlink_audio_status()
                .split_identities
                .contains("bob"),
            "anti-double-audio: raw track must be dropped BEFORE PUT split:false"
        );
        assert!(session.flush_due_audio_mix_network_work_at(40));
        let reqs = http.recorded();
        assert_eq!(reqs.len(), 2);
        let body2 = String::from_utf8(reqs[1].body.clone().unwrap()).unwrap();
        assert!(body2.contains("\"split\":false"));
    }

    #[test]
    fn audio_mix_live_hot_switch_mixed_direct_zero_reconnect_and_grace_timeout() {
        let http = ScriptedHttp::new(vec![
            // Join hydration PUT (carol is manually split).
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":1,"applied_revision":1,"sync_state":"applied","speakers":{"carol":{"volume":1.0,"muted":false,"split":true}}}"#,
            ),
            // Mixed -> Direct PUT.
            json_resp(
                200,
                r#"{"mode":"direct","reason":"client_override","revision":2,"applied_revision":2,"sync_state":"applied","speakers":{"carol":{"volume":1.0,"muted":false,"split":true}}}"#,
            ),
            // Direct -> Mixed PUT.
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":3,"applied_revision":3,"sync_state":"applied","speakers":{"carol":{"volume":1.0,"muted":false,"split":true}}}"#,
            ),
            // Second Mixed -> Direct PUT, then Direct -> Mixed that will time out at grace.
            json_resp(
                200,
                r#"{"mode":"direct","reason":"client_override","revision":4,"applied_revision":4,"sync_state":"applied","speakers":{"carol":{"volume":1.0,"muted":false,"split":true}}}"#,
            ),
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":5,"applied_revision":4,"sync_state":"pending","speakers":{"carol":{"volume":1.0,"muted":false,"split":true}}}"#,
            ),
        ]);
        let mut session = connected_session_with_http(http.clone(), "http://127.0.0.1:8080", true);
        session.set_user_manual_split_at("carol", true, 5);
        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix_1".to_string(),
            },
            10,
        );
        let _ = session
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixTrackSubscribed, 12);
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            14,
        );
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "carol".to_string(),
            },
            14,
        );
        session.tick_audio_mix_at(15);
        assert!(session.flush_due_audio_mix_network_work_at(15));
        assert_eq!(
            format_downlink_audio_stats_primary(&session.downlink_audio_status()),
            "Mixed: 1 track (+1 split)"
        );

        let token_before = session.active_join_token().unwrap().to_string();

        // Live hot-switch Mixed -> Direct (zero reconnect, zero token re-mint).
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Direct, 50);
        assert!(session.flush_due_audio_mix_network_work_at(50));
        assert_eq!(session.active_join_token(), Some(token_before.as_str()));
        let direct_status = session.downlink_audio_status();
        assert_eq!(direct_status.effective_mode, DownlinkAudioMode::Direct);
        assert_eq!(direct_status.reason, AudioMixReason::ClientOverride);
        assert_eq!(
            format_downlink_audio_fallback_reason(&direct_status),
            Some("Client Override")
        );

        // Non-E2EE Direct Per-User keeps per-user split preference editable + 1-click Switch to Server Mixed!
        let bob_ctrl = session.per_user_audio_mix_control_state("bob");
        assert!(matches!(
            bob_ctrl.interaction_mode,
            PerUserAudioMixInteractionMode::DirectClientOverride {
                persisted_manual_split: false,
                ..
            }
        ));
        assert!(bob_ctrl.shows_quick_switch_to_mixed);
        assert!(!bob_ctrl.is_toggle_disabled);

        // Live hot-switch Direct -> Mixed preserves carol's persisted split!
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Mixed, 100);
        assert!(session.downlink_audio_status().is_mode_switch_in_flight);
        assert!(session.flush_due_audio_mix_network_work_at(100));
        let _ = session
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixTrackSubscribed, 110);
        session.tick_audio_mix_at(115);
        let back_mixed = session.downlink_audio_status();
        assert_eq!(back_mixed.effective_mode, DownlinkAudioMode::Mixed);
        assert!(!back_mixed.is_mode_switch_in_flight);
        assert!(back_mixed.split_identities.contains("carol"));

        // Grace timeout (3000ms) when mix track never arrives keeps room cleanly in Direct.
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Direct, 200);
        assert!(session.flush_due_audio_mix_network_work_at(200));
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackUnpublished {
                sid: Some("TR_mix_1".to_string()),
            },
            210,
        );
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Mixed, 300);
        assert!(session.flush_due_audio_mix_network_work_at(300));
        session.tick_audio_mix_at(300 + AUDIO_MIX_GRACE_MS + 10);
        let timed_out = session.downlink_audio_status();
        assert_eq!(timed_out.effective_mode, DownlinkAudioMode::Direct);
        assert!(!timed_out.is_mode_switch_in_flight);
    }

    #[test]
    fn audio_mix_single_speaker_ack_timeout_and_http_error_strictly_isolated() {
        let http = ScriptedHttp::new(vec![
            // bob split PUT fails with HTTP 500 -> strictly isolated to bob!
            json_resp(
                500,
                r#"{"error":{"code":"internal_error","message":"transient mixer error"}}"#,
            ),
            // carol split PUT succeeds as pending (never ACKed -> hits ACK timeout).
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":1,"applied_revision":0,"sync_state":"pending","speakers":{"carol":{"volume":1.0,"muted":false,"split":true}}}"#,
            ),
        ]);
        let mut session = connected_session_with_http(http, "http://127.0.0.1:8080", true);
        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix_1".to_string(),
            },
            10,
        );
        let _ = session
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixTrackSubscribed, 12);
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            14,
        );
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "carol".to_string(),
            },
            14,
        );
        session.tick_audio_mix_at(15);

        // 1. Single-speaker HTTP failure for bob: bob records scoped error & stays unsubscribed,
        //    room stays Mixed (NEVER drops to Direct!).
        session.set_user_manual_split_at("bob", true, 20);
        assert!(session.flush_due_audio_mix_network_work_at(20));
        let st1 = session.downlink_audio_status();
        assert_eq!(st1.effective_mode, DownlinkAudioMode::Mixed);
        assert!(st1.failed_split_errors.contains_key("bob"));
        assert!(!st1.split_identities.contains("bob"));
        assert!(!st1.failed_split_errors.contains_key("carol"));

        // 2. Single-speaker ACK timeout for carol: strictly isolated to carol, room stays Mixed!
        session.set_user_manual_split_at("carol", true, 50);
        assert!(session.flush_due_audio_mix_network_work_at(50));
        session.tick_audio_mix_at(50 + AUDIO_MIX_ACK_TIMEOUT_MS + 10);
        let st2 = session.downlink_audio_status();
        assert_eq!(
            st2.effective_mode,
            DownlinkAudioMode::Mixed,
            "single-speaker ACK timeout MUST NEVER drop the whole room to Direct"
        );
        assert!(st2.split_identities.contains("carol"));
    }

    #[test]
    fn audio_mix_cross_room_e2ee_reset_mixer_disconnect_and_legacy_fallback() {
        let http = ScriptedHttp::new(vec![]);
        let mut session = connected_session_with_http(http, "http://127.0.0.1:8080", true);

        // 1. Join E2EE channel -> fail closed to Direct(E2ee) and disable picker.
        let e2ee_tok = make_mixed_token(
            "e2ee-ch",
            DownlinkAudioMode::Direct,
            AudioMixReason::E2ee,
            true,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("e2ee-ch", &e2ee_tok).unwrap();
        let e2ee_picker = session.downlink_audio_picker_state();
        assert!(e2ee_picker.is_disabled);
        assert_eq!(
            e2ee_picker.disabled_reason,
            Some(DownlinkAudioPickerDisabledReason::E2ee)
        );
        assert_eq!(
            format_downlink_audio_fallback_reason(&session.downlink_audio_status()),
            Some("E2EE")
        );

        // 2. Switch to non-E2EE channel -> MUST reset old-room E2EE lock cleanly!
        let mixed_tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &mixed_tok).unwrap();
        let ok_picker = session.downlink_audio_picker_state();
        assert!(!ok_picker.is_disabled);
        assert_eq!(
            session.downlink_audio_status().effective_mode,
            DownlinkAudioMode::Mixed
        );

        // 3. Mixer disconnects -> seamless fallback to Direct (Mixer Unavailable).
        let _ = session
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixerPresence { present: false }, 100);
        session.tick_audio_mix_at(105);
        let fallback_status = session.downlink_audio_status();
        assert_eq!(fallback_status.effective_mode, DownlinkAudioMode::Direct);
        assert_eq!(fallback_status.reason, AudioMixReason::MixerUnavailable);
        assert_eq!(
            format_downlink_audio_fallback_reason(&fallback_status),
            Some("Mixer Unavailable")
        );
        assert_eq!(
            session.downlink_audio_picker_state().disabled_reason,
            Some(DownlinkAudioPickerDisabledReason::MixerUnavailable)
        );

        // 4. Legacy server (no server_audio_mix capability, no audio_mix token block).
        let legacy_http = ScriptedHttp::new(vec![]);
        let mut legacy =
            connected_session_with_http(legacy_http, "http://legacy.local:8080", false);
        let mut legacy_tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Direct,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        legacy_tok.audio_mix = None;
        legacy.apply_join_token("root", &legacy_tok).unwrap();
        assert_eq!(
            legacy.downlink_audio_picker_state().disabled_reason,
            Some(DownlinkAudioPickerDisabledReason::ServerUnsupported)
        );
        assert_eq!(
            legacy.downlink_audio_status().effective_mode,
            DownlinkAudioMode::Direct
        );
    }

    #[test]
    fn audio_mix_dynamic_join_token_refresh_reads_latest_user_preference() {
        let http = ScriptedHttp::new(vec![
            // PUT for Mixed -> Direct hot-switch
            json_resp(
                200,
                r#"{"mode":"direct","reason":"client_override","revision":1,"applied_revision":1,"sync_state":"applied","speakers":{}}"#,
            ),
            // POST /token/refresh response
            json_resp(
                200,
                r#"{"url":"ws://127.0.0.1:7880","token":"jwt-refreshed-2","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2027-01-02T06:00:00Z","audio_mix":{"mode":"direct","reason":"client_override","mixer_identity":"mumbo-mixer","mix_track_name":"mumbo-mix:alice","sample_rate_hz":48000,"channels":2}}"#,
            ),
        ]);
        let mut session = connected_session_with_http(http.clone(), "http://127.0.0.1:8080", true);
        let now_ms = parse_rfc3339_millis("2027-01-02T04:59:30Z").unwrap();
        session.set_now_provider(Arc::new(move || now_ms));

        // Join initially with preferred_mode = Mixed and token expiring in 30s (within 60s refresh window).
        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2027-01-02T05:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();

        // User changes preference to Direct BEFORE the refresh runs!
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Direct, 10);
        assert!(session.flush_due_audio_mix_network_work_at(10));

        // Dynamic refresh MUST pick up the latest preference ("direct"), NEVER stale "mixed".
        let work = session
            .take_due_join_token_refresh()
            .expect("refresh due within lead window");
        assert_eq!(
            work.request.preferred_audio_mix_mode,
            DownlinkAudioMode::Direct
        );
        let work_dbg = format!("{work:?}");
        assert!(!work_dbg.contains("jwt-root-secret"));

        let (refreshed, _, _) = work
            .client
            .refresh_join_token(&work.channel_id, &work.request, work.auth_bearer.as_deref())
            .unwrap();
        assert!(session.apply_refreshed_join_token(
            work.epoch,
            work.scope_gen,
            &work.channel_id,
            &refreshed
        ));
        assert_eq!(session.active_join_token(), Some("jwt-refreshed-2"));

        let reqs = http.recorded();
        let refresh_req = reqs
            .iter()
            .find(|r| r.url.ends_with("/api/v1/channels/root/token/refresh"))
            .expect("refresh POST recorded");
        let refresh_body = String::from_utf8(refresh_req.body.clone().unwrap()).unwrap();
        assert!(refresh_body.contains("\"preferred_audio_mix_mode\":\"direct\""));
        assert!(refresh_body.contains("\"identity\":\"alice\""));
        assert!(refresh_body.contains(&format!("\"previous_token\":\"{}\"", tok.token)));
        assert!(
            !refresh_req
                .headers
                .iter()
                .any(|(k, _)| k.eq_ignore_ascii_case("authorization")),
            "unauthenticated token/refresh must never place join JWT in Authorization: Bearer"
        );
    }

    #[test]
    fn audio_mix_logout_channel_delete_and_over_cap_speaker_prioritization() {
        let http = ScriptedHttp::new(vec![]);
        let mut session = connected_session_with_http(http, "http://127.0.0.1:8080", true);
        let e2ee_tok = make_mixed_token(
            "secret",
            DownlinkAudioMode::Direct,
            AudioMixReason::E2ee,
            true,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("secret", &e2ee_tok).unwrap();
        assert!(session.downlink_audio_status().is_e2ee_channel);

        // Explicit Sign Out must clear room E2EE audio-mix state & pending timers.
        let scope = session.capture_auth_scope();
        assert!(session.apply_logout(&scope).unwrap());
        assert!(!session.downlink_audio_status().is_e2ee_channel);
        assert!(session.take_due_audio_mix_network_work().is_none());

        // Rejoin E2EE room, then delete active channel via SSE -> must reset E2EE state.
        session.apply_join_token("secret", &e2ee_tok).unwrap();
        assert!(session.downlink_audio_status().is_e2ee_channel);
        assert!(session.apply_sse_event(&DecodedSseEvent::ChannelDeleted {
            channel_id: "secret".to_string(),
        }));
        assert!(!session.downlink_audio_status().is_e2ee_channel);

        // Pre-join Popover badge reflects persisted manual split when not in voice.
        session.set_user_manual_split_at("bob", true, 10);
        let prejoin_ctrl = session.per_user_audio_mix_control_state("bob");
        assert_eq!(
            prejoin_ctrl.badge_kind,
            AudioMixBadgeKind::SplitTrackLocalFx
        );

        // > 128 persisted speakers across rooms: off-room pure-volume prefs do NOT
        // occupy join-hydration slots; presence-active room members & explicit split
        // speakers are prioritized within MAX_SPEAKER_PREFERENCES.
        for i in 0..140 {
            let id = format!("aaa-{i:03}");
            session.set_user_volume_at(&id, 1.5, 20);
        }
        session.set_user_manual_split_at("zzz-split", true, 25);
        session.apply_refreshed_presence(vec![PresenceParticipant {
            identity: "aaa-007".to_string(),
            display_name: "InRoom".to_string(),
            channel_id: "root".to_string(),
            room_name: "mumbo-root".to_string(),
            is_muted: false,
            server_muted: false,
            server_deafened: false,
            joined_at: String::new(),
        }]);
        let payload = session.build_hydrated_speaker_preferences("root", "alice");
        assert_eq!(payload.len(), 3);
        assert!(payload.contains_key("bob"));
        assert!(
            payload.contains_key("zzz-split"),
            "split speaker must survive >128 cap truncation"
        );
        assert!(
            payload.contains_key("aaa-007"),
            "active-channel presence speaker with custom volume must hydrate on join"
        );
        assert!(
            !payload.contains_key("aaa-000"),
            "off-room pure-volume speaker must not consume join hydration cap"
        );
    }

    #[test]
    fn audio_mix_unexpected_disconnect_resets_healthy_non_e2ee_room_and_rejects_stale_http() {
        let http = ScriptedHttp::new(vec![
            json_resp(
                500,
                r#"{"error":{"code":"internal","message":"bob split failed"}}"#,
            ),
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":2,"applied_revision":2,"sync_state":"applied","speakers":{"carol":{"volume":1.0,"muted":false,"split":true}}}"#,
            ),
        ]);
        let mut session = connected_session_with_http(http, "http://127.0.0.1:8080", true);
        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            10,
        );
        let _ = session
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixTrackSubscribed, 12);
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            15,
        );
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "carol".to_string(),
            },
            16,
        );

        // Give bob a scoped failed_split_errors entry and leave carol's split PUT in-flight.
        session.set_user_manual_split_at("bob", true, 20);
        assert!(session.flush_due_audio_mix_network_work_at(20));
        assert!(session
            .downlink_audio_status()
            .failed_split_errors
            .contains_key("bob"));

        session.set_user_manual_split_at("carol", true, 30);
        let inflight_work = session
            .take_due_audio_mix_network_work_at(30)
            .expect("carol split PUT in flight");

        // Unexpected transport disconnect (without calling session.leave_channel).
        session.voice.disconnect().unwrap();
        session.sync_voice_state();

        let status = session.downlink_audio_status();
        assert!(
            status.failed_split_errors.is_empty(),
            "unexpected disconnect on healthy non-E2EE room must clear failed_split_errors"
        );
        assert!(status.split_identities.is_empty());
        assert_eq!(session.voice.audio_mix_status(), AudioMixStatus::default());

        // Pre-disconnect in-flight HTTP response MUST be rejected by incremented session_gen.
        let stale_outcome = inflight_work.execute();
        assert!(!session.apply_audio_mix_network_outcome_at(stale_outcome, 40));
    }

    #[test]
    fn audio_mix_direct_to_mixed_transient_put_failure_rolls_back_and_allows_immediate_retry() {
        let http = ScriptedHttp::new(vec![
            json_resp(
                500,
                r#"{"error":{"code":"internal","message":"transient mixer api error"}}"#,
            ),
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":2,"applied_revision":2,"sync_state":"applied","speakers":{}}"#,
            ),
        ]);
        let mut session = connected_session_with_http(http.clone(), "http://127.0.0.1:8080", true);
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Direct, 0);
        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Direct,
            AudioMixReason::ClientOverride,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            10,
        );

        // Attempt Direct -> Mixed hot-switch; server returns transient 500.
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Mixed, 20);
        assert!(session.flush_due_audio_mix_network_work_at(20));

        // Must cleanly roll back to Direct (ClientOverride), healthy mixer, NOT in-flight.
        assert_eq!(
            session.preferred_downlink_audio_mode(),
            DownlinkAudioMode::Direct
        );
        let st_after_fail = session.downlink_audio_status();
        assert!(!st_after_fail.is_mode_switch_in_flight);
        assert!(st_after_fail.is_mixer_healthy);
        assert_eq!(st_after_fail.effective_mode, DownlinkAudioMode::Direct);
        assert_eq!(st_after_fail.reason, AudioMixReason::ClientOverride);
        assert_eq!(session.downlink_audio_picker_state().disabled_reason, None);

        // Advancing > 3s grace MUST NOT trip MixerUnavailable.
        session.tick_audio_mix_at(4_500);
        let st_after_grace = session.downlink_audio_status();
        assert!(st_after_grace.is_mixer_healthy);
        assert_eq!(st_after_grace.reason, AudioMixReason::ClientOverride);

        // Immediate retry succeeds and transitions live to Mixed without reconnecting.
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Mixed, 4_510);
        assert!(session.flush_due_audio_mix_network_work_at(4_510));
        let _ = session
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixTrackSubscribed, 4_520);
        session.tick_audio_mix_at(4_525);

        let st_ok = session.downlink_audio_status();
        assert_eq!(st_ok.effective_mode, DownlinkAudioMode::Mixed);
        assert!(!st_ok.is_mode_switch_in_flight);
        assert_eq!(http.recorded().len(), 2);
    }

    #[test]
    fn audio_mix_direct_to_mixed_slow_timeout_and_inflight_split_rollback_safely() {
        let http = ScriptedHttp::new(vec![
            json_resp(
                504,
                r#"{"error":{"code":"gateway_timeout","message":"slow mixer put timeout"}}"#,
            ),
            json_resp(
                200,
                r#"{"mode":"direct","reason":"client_override","revision":2,"applied_revision":2,"sync_state":"applied","speakers":{"bob":{"volume":1.0,"muted":false,"split":true}}}"#,
            ),
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":3,"applied_revision":3,"sync_state":"applied","speakers":{"bob":{"volume":1.0,"muted":false,"split":true}}}"#,
            ),
        ]);
        let mut session = connected_session_with_http(http.clone(), "http://127.0.0.1:8080", true);
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Direct, 0);
        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Direct,
            AudioMixReason::ClientOverride,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            10,
        );
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            12,
        );

        // Start Direct -> Mixed PUT and keep it in-flight past the 3s grace deadline.
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Mixed, 20);
        let slow_work = session
            .take_due_audio_mix_network_work_at(20)
            .expect("mode switch PUT in flight");

        // While PUT is in-flight, user edits bob's split preference (queuing a pending push
        // while coordinator requested_mode is temporarily Mixed).
        session.set_user_manual_split_at("bob", true, 50);

        // Grace timer expires at > 3s while PUT is still in flight -> sets mixer_healthy = false.
        session.tick_audio_mix_at(3_500);
        assert!(!session.downlink_audio_status().is_mixer_healthy);

        // Slow PUT finally fails with 504 -> rollback MUST restore mixer_healthy = true,
        // ClientOverride reason, Direct preferred mode, AND rewrite pending push to mode: Direct!
        let outcome = slow_work.execute();
        assert!(session.apply_audio_mix_network_outcome_at(outcome, 3_510));
        assert_eq!(
            session.preferred_downlink_audio_mode(),
            DownlinkAudioMode::Direct
        );
        let st = session.downlink_audio_status();
        assert!(
            st.is_mixer_healthy,
            "slow >3s Direct->Mixed failure rollback must restore is_mixer_healthy=true"
        );
        assert_eq!(st.reason, AudioMixReason::ClientOverride);
        assert_eq!(session.downlink_audio_picker_state().disabled_reason, None);

        // Flush the queued split edit -> MUST send mode:"direct" (never stale mode:"mixed").
        assert!(session.flush_due_audio_mix_network_work_at(3_520));
        let reqs = http.recorded();
        assert_eq!(reqs.len(), 2);
        let split_body = String::from_utf8(reqs[1].body.clone().unwrap()).unwrap();
        assert!(
            split_body.contains("\"mode\":\"direct\""),
            "pending split push after mode-switch rollback must send mode:direct, got {split_body}"
        );
        assert!(split_body.contains("\"split\":true"));

        // Retry Direct -> Mixed immediately after rollback succeeds cleanly.
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Mixed, 3_600);
        assert!(session.flush_due_audio_mix_network_work_at(3_600));
        let _ = session
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixTrackSubscribed, 3_610);
        session.tick_audio_mix_at(3_615);
        assert_eq!(
            session.downlink_audio_status().effective_mode,
            DownlinkAudioMode::Mixed
        );
    }

    #[test]
    fn audio_mix_direct_late_join_persisted_mute_and_volume_preserved_on_switch_to_mixed() {
        let http = ScriptedHttp::new(vec![json_resp(
            200,
            r#"{"mode":"mixed","reason":"default","revision":1,"applied_revision":1,"sync_state":"applied","speakers":{"late-muted":{"volume":0.6,"muted":true,"split":false}}}"#,
        )]);
        let mut session = connected_session_with_http(http.clone(), "http://127.0.0.1:8080", true);
        // Persist mute + custom volume for an off-room non-split speaker before joining in Direct mode.
        session.set_user_volume_at("late-muted", 0.6, 1);
        session.set_user_muted_at("late-muted", true, 2);
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Direct, 3);

        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Direct,
            AudioMixReason::ClientOverride,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            10,
        );

        // Speaker late-joins while in Direct mode -> local gain muted (0.0), NO PUT sent yet,
        // and coordinator speaker_prefs is hydrated silently.
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "late-muted".to_string(),
            },
            20,
        );
        session.tick_audio_mix_at(25);
        assert_eq!(
            session.voice.remote_speaker_local_gain("late-muted"),
            Some(0.0)
        );
        assert!(
            !session.flush_due_audio_mix_network_work_at(30),
            "Direct late-join hydration must not trigger a server PUT"
        );

        // User hot-switches Direct -> Mixed -> SetMode(Mixed) PUT MUST include `late-muted`
        // with `muted: true` and `volume: 0.6` so the mixer keeps them muted!
        session.set_preferred_downlink_audio_mode_at(DownlinkAudioMode::Mixed, 40);
        assert!(session.flush_due_audio_mix_network_work_at(40));
        let reqs = http.recorded();
        assert_eq!(reqs.len(), 1);
        let body = String::from_utf8(reqs[0].body.clone().unwrap()).unwrap();
        assert!(
            body.contains("\"late-muted\""),
            "Direct->Mixed PUT must include late-joined muted speaker, got {body}"
        );
        assert!(body.contains("\"muted\":true"));
        assert!(body.contains("0.6"));
    }

    #[test]
    fn audio_mix_reset_with_over_128_off_room_entries_clears_in_room_zoe_without_filling_cap() {
        let http = ScriptedHttp::new(vec![
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":1,"applied_revision":1,"sync_state":"applied","speakers":{"zoe":{"volume":1.0,"muted":true,"split":false}}}"#,
            ),
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":2,"applied_revision":2,"sync_state":"applied","speakers":{}}"#,
            ),
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":3,"applied_revision":3,"sync_state":"applied","speakers":{"sam":{"volume":1.0,"muted":false,"split":true},"zoe":{"volume":1.0,"muted":false,"split":false}}}"#,
            ),
        ]);
        let mut session = connected_session_with_http(http.clone(), "http://127.0.0.1:8080", true);

        // Pre-populate 130 off-room custom-volume entries alphabetically BEFORE "zoe".
        for i in 0..130 {
            session.set_user_volume_at(&format!("off-{i:03}"), 1.4, 1);
        }

        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            10,
        );
        let _ = session
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixTrackSubscribed, 12);
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "zoe".to_string(),
            },
            15,
        );
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "sam".to_string(),
            },
            16,
        );

        // Mute in-room speaker `zoe` and sync to server.
        session.set_user_muted_at("zoe", true, 20);
        assert!(session.flush_due_audio_mix_network_work_at(80));

        // Reset channel audio-mix preferences: MUST emit DELETE only (no extra PUT before DELETE),
        // MUST clear `zoe` in coordinator, and MUST NOT inject any of the 130 off-room entries!
        session.reset_channel_audio_mix_preferences_at(100);
        assert!(session.flush_due_audio_mix_network_work_at(100));
        let reqs_after_reset = http.recorded();
        assert_eq!(reqs_after_reset.len(), 2);
        assert_eq!(reqs_after_reset[1].method, "DELETE");

        // Immediately splitting `sam` in the same room MUST succeed (proving 128 cap was NOT
        // filled by off-room entries) AND the resulting PUT must show `zoe` unmuted + zero `off-*` keys!
        session.set_user_manual_split_at("sam", true, 120);
        assert!(
            !session
                .downlink_audio_status()
                .failed_split_errors
                .contains_key("sam"),
            "Reset must never fill the 128-speaker coordinator cap with off-room entries"
        );
        assert!(session.flush_due_audio_mix_network_work_at(120));
        let reqs = http.recorded();
        assert_eq!(reqs.len(), 3);
        assert_eq!(reqs[2].method, "PUT");
        let body = String::from_utf8(reqs[2].body.clone().unwrap()).unwrap();
        assert!(body.contains("\"sam\""));
        assert!(body.contains("\"zoe\":{\"volume\":1.0,\"muted\":false,\"split\":false}"));
        assert!(
            !body.contains("\"off-000\""),
            "Reset must never inject off-room shell entries into coordinator, got {body}"
        );
    }

    #[test]
    fn audio_mix_cap_128_late_join_and_new_split_never_wedge_pending_spinner() {
        let http = ScriptedHttp::new(vec![
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":1,"applied_revision":1,"sync_state":"applied","speakers":{}}"#,
            ),
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":2,"applied_revision":2,"sync_state":"applied","speakers":{}}"#,
            ),
        ]);
        let mut session = connected_session_with_http(http, "http://127.0.0.1:8080", true);
        // Fill all 128 split speaker slots before joining.
        for i in 0..MAX_SPEAKER_PREFERENCES {
            session.set_user_manual_split_at(&format!("sp-{i:03}"), true, 1);
        }
        // Persist a 129th split speaker ("late-129") and a non-split custom-volume speaker.
        session.set_user_manual_split_at("zzz-late-129", true, 2);

        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            10,
        );
        let _ = session
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixTrackSubscribed, 12);
        let _ = session.flush_due_audio_mix_network_work_at(15);

        // Late-join 129th persisted split speaker when coordinator is already at 128 cap.
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "zzz-late-129".to_string(),
            },
            20,
        );
        session.tick_audio_mix_at(22);
        let st_late = session.downlink_audio_status();
        assert!(
            !st_late.pending_split_identities.contains("zzz-late-129"),
            "129th late-join split rejected by 128 cap must never wedge in pending_split_identities"
        );
        assert!(
            st_late.failed_split_errors.contains_key("zzz-late-129"),
            "129th late-join split rejected by 128 cap must surface scoped single-speaker error"
        );

        // New manual split on 130th speaker when coordinator is at 128 cap must also never wedge.
        session.set_user_manual_split_at("zzz-manual-130", true, 25);
        let st = session.downlink_audio_status();
        assert!(
            !st.pending_split_identities.contains("zzz-manual-130"),
            "130th split rejected by 128 cap must never wedge in pending_split_identities"
        );
        assert!(
            st.failed_split_errors.contains_key("zzz-manual-130"),
            "130th split rejected by 128 cap must surface scoped single-speaker error"
        );
        // Whole room remains cleanly in Mixed mode.
        assert_eq!(st.effective_mode, DownlinkAudioMode::Mixed);

        // Verify late-joining non-split speaker with persisted custom volume hydrates in Mixed mode
        // when room has capacity (not consumed by off-room pure-volume entries).
        let http_vol = ScriptedHttp::new(vec![json_resp(
            200,
            r#"{"mode":"mixed","reason":"default","revision":1,"applied_revision":1,"sync_state":"applied","speakers":{"late-vol":{"volume":1.8,"muted":false,"split":false}}}"#,
        )]);
        let mut session_vol =
            connected_session_with_http(http_vol.clone(), "http://127.0.0.1:8080", true);
        session_vol.set_user_volume_at("late-vol", 1.8, 1);
        session_vol.apply_join_token("root", &tok).unwrap();
        let _ = session_vol.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            5,
        );
        let _ = session_vol
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixTrackSubscribed, 6);
        assert!(
            !session_vol.flush_due_audio_mix_network_work_at(10),
            "off-room pure-volume speaker should not be pushed before joining room"
        );
        let _ = session_vol.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "late-vol".to_string(),
            },
            15,
        );
        session_vol.tick_audio_mix_at(16);
        assert!(
            session_vol.flush_due_audio_mix_network_work_at(16),
            "late-joining speaker with persisted custom volume must hydrate via PUT in Mixed mode"
        );
        let reqs = http_vol.recorded();
        assert_eq!(reqs.len(), 1);
        let body = String::from_utf8(reqs[0].body.clone().unwrap()).unwrap();
        assert!(body.contains("\"late-vol\""));
        assert!(body.contains("1.8"));
    }

    #[test]
    fn audio_mix_join_token_refresh_applies_backoff_on_failure_and_resets_on_success() {
        let http = ScriptedHttp::new(vec![]);
        let mut session = connected_session_with_http(http, "http://127.0.0.1:8080", true);
        let base_ms = parse_rfc3339_millis("2027-01-02T04:59:30Z").unwrap();
        let clock = Arc::new(std::sync::atomic::AtomicI64::new(base_ms));
        let clock_ref = Arc::clone(&clock);
        session.set_now_provider(Arc::new(move || {
            clock_ref.load(std::sync::atomic::Ordering::Relaxed)
        }));

        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2027-01-02T05:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();

        // 1st attempt fails -> 5s cooldown.
        let w1 = session.take_due_join_token_refresh().expect("1st refresh");
        session.fail_join_token_refresh(w1.epoch, w1.scope_gen);
        assert!(
            !session.should_refresh_join_token(),
            "must cool down immediately after failure"
        );
        clock.store(base_ms + 4_999, std::sync::atomic::Ordering::Relaxed);
        assert!(!session.should_refresh_join_token());

        // After 5s: 2nd attempt allowed -> fails -> 10s cooldown.
        clock.store(base_ms + 5_000, std::sync::atomic::Ordering::Relaxed);
        let w2 = session.take_due_join_token_refresh().expect("2nd refresh");
        session.fail_join_token_refresh(w2.epoch, w2.scope_gen);
        clock.store(base_ms + 14_999, std::sync::atomic::Ordering::Relaxed);
        assert!(!session.should_refresh_join_token());

        // After 10s: 3rd attempt allowed -> fails -> 30s cooldown.
        clock.store(base_ms + 15_000, std::sync::atomic::Ordering::Relaxed);
        let w3 = session.take_due_join_token_refresh().expect("3rd refresh");
        session.fail_join_token_refresh(w3.epoch, w3.scope_gen);
        clock.store(base_ms + 44_999, std::sync::atomic::Ordering::Relaxed);
        assert!(!session.should_refresh_join_token());

        // After 30s: 4th attempt succeeds -> resets failure counter & cooldown.
        clock.store(base_ms + 45_000, std::sync::atomic::Ordering::Relaxed);
        let w4 = session.take_due_join_token_refresh().expect("4th refresh");
        let refreshed_tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2027-01-02T05:00:50Z",
        );
        assert!(session.apply_refreshed_join_token(
            w4.epoch,
            w4.scope_gen,
            &w4.channel_id,
            &refreshed_tok
        ));
        // Next expiry window triggers immediately without stale 30s backoff.
        assert!(session.should_refresh_join_token());
    }

    #[test]
    fn audio_mix_delete_reset_refolds_fx_split_speakers_and_clears_fx_on_server_switch() {
        let http = ScriptedHttp::new(vec![
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":1,"applied_revision":1,"sync_state":"applied","speakers":{"bob":{"volume":1.0,"muted":false,"split":true}}}"#,
            ),
            json_resp(
                200,
                r#"{"mode":"mixed","reason":"default","revision":2,"applied_revision":2,"sync_state":"applied","speakers":{}}"#,
            ),
        ]);
        let mut session = connected_session_with_http(http.clone(), "http://127.0.0.1:8080", true);
        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            10,
        );
        let _ = session
            .voice
            .push_audio_mix_event_at(AudioMixEvent::MixTrackSubscribed, 12);
        let _ = session.voice.push_audio_mix_event_at(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            15,
        );

        // Attach an enabled local FX on `remoteUser:bob` -> auto-splits bob.
        let fx_id = session.add_remote_user_effect_at("bob", "Voice EQ", true, 20);
        assert!(session.flush_due_audio_mix_network_work_at(20));
        assert!(session
            .downlink_audio_status()
            .split_identities
            .contains("bob"));

        // DELETE reset MUST refold bob AND bypass bob's local FX BEFORE sending DELETE (zero double audio).
        session.reset_channel_audio_mix_preferences_at(30);
        assert!(
            !session
                .downlink_audio_status()
                .split_identities
                .contains("bob"),
            "DELETE must refold FX-split speakers before server re-adds them to mix"
        );
        assert!(
            !session.has_enabled_remote_user_effects("bob"),
            "DELETE must bypass enabled local FX to stay consistent with server reset"
        );
        assert!(session.flush_due_audio_mix_network_work_at(30));
        let reqs = http.recorded();
        assert_eq!(reqs.last().unwrap().method, "DELETE");

        // Re-enable FX on Server A, then switch directly to Server B -> FX must not leak!
        assert!(session.set_remote_user_effect_enabled_at("bob", &fx_id, true, 40));
        assert!(session.has_enabled_remote_user_effects("bob"));

        let server_b = ServerBookmark {
            id: "srv-b".to_string(),
            name: "Server B".to_string(),
            base_url: "http://127.0.0.1:9090".to_string(),
            identity: "alice".to_string(),
            display_name: "Alice".to_string(),
            auth_mode: BookmarkAuthMode::Guest,
            saved_username: None,
            remember_password: false,
        };
        let client_b =
            MumboApiClient::with_transport("http://127.0.0.1:9090", ScriptedHttp::new(vec![]))
                .unwrap();
        let info_b = ServerInfo {
            name: "Server B".to_string(),
            version: "1.0.0".to_string(),
            protocol_version: "1".to_string(),
            livekit_url: "ws://127.0.0.1:7880".to_string(),
            root_channel_id: "root".to_string(),
            channel_count: 1,
            mcp_endpoint: None,
            capabilities: None,
        };
        let gen = session.begin_connect_attempt();
        assert!(session
            .apply_connected_with_pre_auth(gen, client_b, server_b, info_b, vec![], vec![], 5, None)
            .unwrap());
        assert!(
            session.remote_user_effects("bob").is_empty(),
            "switching servers must clear remote_user_effects so Server A FX never leak onto Server B"
        );

        // Also verify disconnect() and apply_logout() clear remote_user_effects.
        let _ = session.add_remote_user_effect_at("bob", "De-Esser", true, 50);
        assert!(!session.remote_user_effects("bob").is_empty());
        let scope = session.capture_auth_scope();
        assert!(session.apply_logout(&scope).unwrap());
        assert!(session.remote_user_effects("bob").is_empty());

        let _ = session.add_remote_user_effect_at("bob", "De-Esser", true, 60);
        session.disconnect().unwrap();
        assert!(session.remote_user_effects("bob").is_empty());
    }

    #[test]
    fn audio_mix_stats_formatting_and_delete_preferences_reset() {
        let mut st = DownlinkAudioStatusSnapshot {
            effective_mode: DownlinkAudioMode::Mixed,
            mixed_track_count: 1,
            split_track_count: 0,
            ..Default::default()
        };
        assert_eq!(
            format_downlink_audio_stats_primary(&st),
            "Mixed: 1 track (+0 split)"
        );
        assert_eq!(format_downlink_audio_fallback_reason(&st), None);

        st.split_track_count = 2;
        assert_eq!(
            format_downlink_audio_stats_primary(&st),
            "Mixed: 1 track (+2 split)"
        );

        st.effective_mode = DownlinkAudioMode::Direct;
        st.direct_track_count = 1;
        st.reason = AudioMixReason::E2ee;
        assert_eq!(format_downlink_audio_stats_primary(&st), "Direct: 1 track");
        assert_eq!(format_downlink_audio_fallback_reason(&st), Some("E2EE"));

        st.direct_track_count = 4;
        st.reason = AudioMixReason::MixerUnavailable;
        assert_eq!(format_downlink_audio_stats_primary(&st), "Direct: 4 tracks");
        assert_eq!(
            format_downlink_audio_fallback_reason(&st),
            Some("Mixer Unavailable")
        );

        // DELETE /audio-mix/preferences resets server state cleanly after unsubscribing splits.
        let http = ScriptedHttp::new(vec![json_resp(
            200,
            r#"{"mode":"mixed","reason":"default","revision":3,"applied_revision":3,"sync_state":"applied","speakers":{}}"#,
        )]);
        let mut session = connected_session_with_http(http.clone(), "http://127.0.0.1:8080", true);
        let tok = make_mixed_token(
            "root",
            DownlinkAudioMode::Mixed,
            AudioMixReason::Default,
            false,
            "2099-01-01T00:00:00Z",
        );
        session.apply_join_token("root", &tok).unwrap();
        session.reset_channel_audio_mix_preferences_at(50);
        assert!(session.flush_due_audio_mix_network_work_at(50));
        let reqs = http.recorded();
        assert_eq!(reqs.len(), 1);
        assert_eq!(reqs[0].method, "DELETE");
        assert!(reqs[0]
            .url
            .ends_with("/api/v1/channels/root/audio-mix/preferences"));

        // Verify MixerTrackState and SessionSnapshot expose downlink audio metrics cleanly.
        let snap = session.snapshot();
        assert_eq!(snap.mixer_tracks[0].downlink_mode, DownlinkAudioMode::Mixed);
        assert_eq!(snap.mixer_tracks[0].total_active_audio_tracks, 1);

        // Verify remote_user_track_key & hidden mixer filtering in presence.
        assert_eq!(remote_user_track_key("bob"), "remoteUser:bob");
        assert_eq!(parse_remote_user_track_key("remoteUser:bob"), Some("bob"));
        session.apply_refreshed_presence(vec![
            PresenceParticipant {
                identity: "mumbo-mixer".to_string(),
                display_name: "Mixer".to_string(),
                channel_id: "root".to_string(),
                room_name: "mumbo-root".to_string(),
                is_muted: false,
                server_muted: false,
                server_deafened: false,
                joined_at: String::new(),
            },
            PresenceParticipant {
                identity: "bob".to_string(),
                display_name: "Bob".to_string(),
                channel_id: "root".to_string(),
                room_name: "mumbo-root".to_string(),
                is_muted: false,
                server_muted: false,
                server_deafened: false,
                joined_at: String::new(),
            },
        ]);
        let snap2 = session.snapshot();
        assert_eq!(snap2.presence.len(), 1);
        assert_eq!(snap2.presence[0].identity, "bob");
    }
}
