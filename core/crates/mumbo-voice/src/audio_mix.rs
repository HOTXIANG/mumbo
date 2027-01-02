//! Pure, deterministic, sans-IO subscription router and split-out coordinator
//! for server-side mixed downlink audio (ADR-0009, Issue #1037).
//!
//! Default features keep this module 100% free of WebRTC, Tokio, and HTTP
//! dependencies so desktop unit tests run offline and instantaneously with an
//! injected monotonic clock (`now_ms: u64`).

use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};

pub use mumbo_core::audio_mix::{
    clamp_speaker_volume, is_mixer_identity, mix_track_name_for, validate_speaker_identity,
    validate_speaker_preferences, AudioMixPreferences, AudioMixPreferencesUpdate, AudioMixReason,
    AudioMixSyncState, AudioMixValidationError, DownlinkAudioMode, ServerCapabilities,
    SpeakerMixPreference, TokenAudioMixConfig, DEFAULT_AUDIO_MIX_CHANNELS,
    DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ, DEFAULT_MIXER_IDENTITY, DEFAULT_SPEAKER_VOLUME,
    MAX_SPEAKER_IDENTITY_BYTES, MAX_SPEAKER_PREFERENCES, MAX_SPEAKER_VOLUME, MIN_SPEAKER_VOLUME,
    MIX_TRACK_NAME_PREFIX,
};

/// Maximum time to wait for the server/mixer to acknowledge a per-speaker split
/// preference before subscribing to the speaker's direct track so split-out
/// never wedges. Timed-out splits are strictly isolated to that speaker and
/// never trigger room-wide fallback to `Direct`.
pub const AUDIO_MIX_ACK_TIMEOUT_MS: u64 = 1_500;

/// Maximum time to wait after configuring `Mixed` mode (or hot-switching
/// `Direct -> Mixed`) for the mix track to become subscribed before falling
/// back to (or remaining cleanly in) `Direct` mode.
pub const AUDIO_MIX_GRACE_MS: u64 = 3_000;

/// Minimum continuous duration the mixer and its mix track must remain present
/// after a fallback to `Direct` before returning to `Mixed` mode, preventing
/// repeated switches when a mixer flaps.
pub const AUDIO_MIX_RETURN_STABLE_MS: u64 = 10_000;

/// SDK-independent classification of a remote audio track's LiveKit source.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RemoteAudioTrackSource {
    Microphone,
    ScreenShareAudio,
    UnknownWhip,
    Other,
}

/// SDK-independent description of a remote audio publication evaluated by
/// [`AudioMixSubscriptionRouter`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RemoteAudioPublication {
    pub participant_identity: String,
    pub track_name: String,
    pub source: RemoteAudioTrackSource,
    #[serde(default)]
    pub is_muted: bool,
}

/// Whether the voice transport should subscribe to a remote audio publication.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SubscriptionDecision {
    Subscribe,
    Unsubscribe,
}

/// Deterministic machine-readable reason explaining a [`SubscriptionDecision`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SubscriptionReason {
    DirectHumanMicrophone,
    DirectRejectMixer,
    MixedOwnMixTrack,
    MixedRejectOtherMixTrack,
    MixedSplitSpeaker,
    MixedUnsubscribeUnsplitSpeaker,
    AlwaysSubscribeScreenShareAudio,
    AlwaysSubscribeWhipOrUnknownAudio,
    AlwaysSubscribeOtherAudio,
}

/// Result of routing a single [`RemoteAudioPublication`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct RouteDecision {
    pub decision: SubscriptionDecision,
    pub reason: SubscriptionReason,
}

/// Pure function of session state that decides whether each remote audio track
/// publication should be subscribed or unsubscribed.
///
/// Effective `Mixed` mode is only active when `effective_mode == Mixed`,
/// `!e2ee_active`, `!has_e2ee_key`, and `mixer_present`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AudioMixSubscriptionRouter {
    pub effective_mode: DownlinkAudioMode,
    pub own_identity: String,
    pub mixer_identity: String,
    pub mix_track_name: String,
    pub split_identities: BTreeSet<String>,
    pub e2ee_active: bool,
    pub has_e2ee_key: bool,
    pub mixer_present: bool,
}

impl Default for AudioMixSubscriptionRouter {
    fn default() -> Self {
        Self {
            effective_mode: DownlinkAudioMode::Direct,
            own_identity: String::new(),
            mixer_identity: DEFAULT_MIXER_IDENTITY.to_string(),
            mix_track_name: String::new(),
            split_identities: BTreeSet::new(),
            e2ee_active: false,
            has_e2ee_key: false,
            mixer_present: false,
        }
    }
}

impl AudioMixSubscriptionRouter {
    /// Creates a router from explicit state.
    ///
    /// For [`DownlinkAudioMode::Mixed`], assumes `e2ee_active = false`,
    /// `has_e2ee_key = false`, and `mixer_present = true` until overridden.
    pub fn new(
        effective_mode: DownlinkAudioMode,
        own_identity: impl Into<String>,
        mixer_identity: impl Into<String>,
        mix_track_name: impl Into<String>,
        split_identities: BTreeSet<String>,
    ) -> Self {
        let own_identity = own_identity.into();
        let mixer_identity_raw = mixer_identity.into();
        let mixer_identity = if mixer_identity_raw.trim().is_empty() {
            DEFAULT_MIXER_IDENTITY.to_string()
        } else {
            mixer_identity_raw
        };
        let mix_track_name_raw = mix_track_name.into();
        let mix_track_name = if mix_track_name_raw.is_empty() && !own_identity.is_empty() {
            mix_track_name_for(&own_identity)
        } else {
            mix_track_name_raw
        };
        Self {
            effective_mode,
            own_identity,
            mixer_identity,
            mix_track_name,
            split_identities,
            e2ee_active: false,
            has_e2ee_key: false,
            mixer_present: effective_mode == DownlinkAudioMode::Mixed,
        }
    }

    /// Returns the resolved effective downlink mode, failing closed to
    /// [`DownlinkAudioMode::Direct`] whenever E2EE is active, join parameters
    /// carry an E2EE key, or the mixer is absent.
    pub fn resolved_effective_mode(&self) -> DownlinkAudioMode {
        if self.effective_mode == DownlinkAudioMode::Mixed
            && !self.e2ee_active
            && !self.has_e2ee_key
            && self.mixer_present
        {
            DownlinkAudioMode::Mixed
        } else {
            DownlinkAudioMode::Direct
        }
    }

    /// Returns the expected mix track name for the local listener.
    pub fn expected_mix_track_name(&self) -> String {
        if !self.mix_track_name.is_empty() {
            self.mix_track_name.clone()
        } else if !self.own_identity.is_empty() {
            mix_track_name_for(&self.own_identity)
        } else {
            String::new()
        }
    }

    /// Evaluates the ADR-0009 / Issue #1037 subscription decision table.
    ///
    /// Mixer identity is always checked **before** `TrackSource` because
    /// `mumbo-mixer` publishes `mumbo-mix:<listener>` with
    /// `TrackSource::Microphone` to match `canPublishSources: ["microphone"]`.
    pub fn decide(&self, publication: &RemoteAudioPublication) -> RouteDecision {
        let mode = self.resolved_effective_mode();
        let from_mixer = is_mixer_identity(&publication.participant_identity, &self.mixer_identity)
            || is_mixer_identity(&publication.participant_identity, DEFAULT_MIXER_IDENTITY);

        if from_mixer {
            return match mode {
                DownlinkAudioMode::Direct => RouteDecision {
                    decision: SubscriptionDecision::Unsubscribe,
                    reason: SubscriptionReason::DirectRejectMixer,
                },
                DownlinkAudioMode::Mixed => {
                    let expected = self.expected_mix_track_name();
                    if !expected.is_empty() && publication.track_name == expected {
                        RouteDecision {
                            decision: SubscriptionDecision::Subscribe,
                            reason: SubscriptionReason::MixedOwnMixTrack,
                        }
                    } else {
                        RouteDecision {
                            decision: SubscriptionDecision::Unsubscribe,
                            reason: SubscriptionReason::MixedRejectOtherMixTrack,
                        }
                    }
                }
            };
        }

        // Screen-share audio and unknown-source (WHIP/ingress) audio are never
        // mixed and stay subscribed in both Mixed and Direct modes.
        match publication.source {
            RemoteAudioTrackSource::ScreenShareAudio => RouteDecision {
                decision: SubscriptionDecision::Subscribe,
                reason: SubscriptionReason::AlwaysSubscribeScreenShareAudio,
            },
            RemoteAudioTrackSource::UnknownWhip => RouteDecision {
                decision: SubscriptionDecision::Subscribe,
                reason: SubscriptionReason::AlwaysSubscribeWhipOrUnknownAudio,
            },
            RemoteAudioTrackSource::Other => RouteDecision {
                decision: SubscriptionDecision::Subscribe,
                reason: SubscriptionReason::AlwaysSubscribeOtherAudio,
            },
            RemoteAudioTrackSource::Microphone => match mode {
                DownlinkAudioMode::Direct => RouteDecision {
                    decision: SubscriptionDecision::Subscribe,
                    reason: SubscriptionReason::DirectHumanMicrophone,
                },
                DownlinkAudioMode::Mixed => {
                    if self
                        .split_identities
                        .contains(&publication.participant_identity)
                    {
                        RouteDecision {
                            decision: SubscriptionDecision::Subscribe,
                            reason: SubscriptionReason::MixedSplitSpeaker,
                        }
                    } else {
                        RouteDecision {
                            decision: SubscriptionDecision::Unsubscribe,
                            reason: SubscriptionReason::MixedUnsubscribeUnsplitSpeaker,
                        }
                    }
                }
            },
        }
    }
}

/// Session-level audio mix configuration supplied to
/// [`AudioMixCoordinator`] / `VoiceTransport::configure_audio_mix` /
/// `mumbo_voice_audio_mix_configure_json`.
///
/// Contains no tokens or join secrets.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
pub struct AudioMixSessionConfig {
    #[serde(flatten)]
    pub token_config: TokenAudioMixConfig,
    #[serde(default)]
    pub e2ee_active: bool,
    #[serde(default)]
    pub has_e2ee_key: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub own_identity: Option<String>,
    /// Optional explicit override for whether the server supports mixing on
    /// this channel. When omitted, inferred from `token_config` and E2EE state.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub server_audio_mix_supported: Option<bool>,
    /// Optional persisted per-speaker preferences (`volume`, `muted`, `split`)
    /// hydrated immediately upon joining the channel.
    #[serde(
        default,
        alias = "initial_speakers",
        skip_serializing_if = "BTreeMap::is_empty"
    )]
    pub speakers: BTreeMap<String, SpeakerMixPreference>,
}

impl AudioMixSessionConfig {
    /// Returns `true` if E2EE is active via any signal (explicit flag,
    /// installed/provided key, or server `reason == "e2ee"`).
    pub fn is_e2ee_locked(&self) -> bool {
        self.e2ee_active || self.has_e2ee_key || self.token_config.reason == AudioMixReason::E2ee
    }

    /// Returns whether the server supports server-side mixing for this session.
    pub fn server_supports_mixing(&self) -> bool {
        if self.is_e2ee_locked() {
            return false;
        }
        match self.server_audio_mix_supported {
            Some(supported) => supported,
            None => self.token_config.reason != AudioMixReason::MixerUnavailable,
        }
    }

    /// Validates any initial `speakers` entries against ADR-0009 §5 bounds.
    pub fn validate(&self) -> Result<(), AudioMixValidationError> {
        validate_speaker_preferences(&self.speakers)
    }
}

/// Input events accepted by [`AudioMixCoordinator::handle_event`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AudioMixEvent {
    Configure {
        #[serde(flatten)]
        config: AudioMixSessionConfig,
    },
    HydrateSpeakerPreferences {
        #[serde(default)]
        speakers: BTreeMap<String, SpeakerMixPreference>,
    },
    SetMode {
        mode: DownlinkAudioMode,
    },
    MixerPresence {
        present: bool,
    },
    MixTrackPublished {
        #[serde(default)]
        sid: String,
    },
    MixTrackSubscribed,
    MixTrackUnsubscribed {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        sid: Option<String>,
    },
    MixTrackUnpublished {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        sid: Option<String>,
    },
    RequestSplit {
        identity: String,
    },
    RequestRefold {
        identity: String,
    },
    SetSpeakerVolume {
        identity: String,
        volume: f32,
    },
    SetSpeakerMuted {
        identity: String,
        muted: bool,
    },
    PreferencesAcked {
        applied_revision: u64,
    },
    DirectTrackSubscribed {
        identity: String,
    },
    DirectTrackUnsubscribed {
        identity: String,
    },
    RemoteParticipantJoined {
        identity: String,
    },
    RemoteParticipantLeft {
        identity: String,
    },
    Tick,
}

/// Ordered side-effect actions emitted by [`AudioMixCoordinator::handle_event`].
///
/// Hosts execute HTTP preference updates (`PushPreferences`) and local
/// per-speaker gain/DSP updates (`ApplyLocalGain`); the LiveKit adapter also
/// applies subscription actions (`Subscribe*` / `Unsubscribe*`) onto the room.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum AudioMixAction {
    PushPreferences {
        revision: u64,
        mode: DownlinkAudioMode,
        speakers: BTreeMap<String, SpeakerMixPreference>,
    },
    SubscribeDirect {
        identity: String,
    },
    UnsubscribeDirect {
        identity: String,
    },
    SubscribeMix,
    UnsubscribeMix,
    ApplyLocalGain {
        identity: String,
        gain: f32,
    },
    FallbackToDirect {
        reason: AudioMixReason,
    },
    ReturnToMixed,
}

/// Strictly redacted diagnostic snapshot for audio-mix state.
///
/// Never contains tokens, join secrets, or URLs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AudioMixStatus {
    pub requested_mode: DownlinkAudioMode,
    pub effective_mode: DownlinkAudioMode,
    pub reason: AudioMixReason,
    #[serde(default)]
    pub split_identities: Vec<String>,
    #[serde(default)]
    pub pending_revision: Option<u64>,
    #[serde(default)]
    pub applied_revision: u64,
}

impl Default for AudioMixStatus {
    fn default() -> Self {
        Self {
            requested_mode: DownlinkAudioMode::Direct,
            effective_mode: DownlinkAudioMode::Direct,
            reason: AudioMixReason::Default,
            split_identities: Vec::new(),
            pending_revision: None,
            applied_revision: 0,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SpeakerSplitState {
    SplitPending { revision: u64, deadline_ms: u64 },
    Split { subscribed: bool, gain_seeded: bool },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct PendingModeSwitchToMixed {
    revision: u64,
    deadline_ms: u64,
    acked: bool,
    mix_subscribed: bool,
}

/// Pure, single-threaded, sans-IO state machine coordinating downlink audio
/// mode, fallback/recovery, live hot-switching, persisted preference hydration,
/// and anti-double-audio split-out/re-fold handshakes.
#[derive(Debug, Clone)]
pub struct AudioMixCoordinator {
    configured: bool,
    own_identity: String,
    mixer_identity: String,
    mix_track_name: String,
    e2ee_locked: bool,
    server_supports_mixing: bool,
    requested_mode: DownlinkAudioMode,
    effective_mode: DownlinkAudioMode,
    reason: AudioMixReason,
    current_revision: u64,
    applied_revision: u64,
    mixer_present: bool,
    mix_track_sid: Option<String>,
    mix_track_subscribed: bool,
    mix_grace_deadline_ms: Option<u64>,
    fell_back_from_mixed: bool,
    return_stable_since_ms: Option<u64>,
    return_to_mixed_subscribing: bool,
    pending_mode_switch_to_mixed: Option<PendingModeSwitchToMixed>,
    remote_participants: BTreeSet<String>,
    subscribed_direct_identities: BTreeSet<String>,
    speaker_prefs: BTreeMap<String, SpeakerMixPreference>,
    split_states: BTreeMap<String, SpeakerSplitState>,
    ack_timeout_count: u64,
}

impl Default for AudioMixCoordinator {
    fn default() -> Self {
        Self::new("")
    }
}

impl AudioMixCoordinator {
    /// Creates a new unconfigured coordinator defaulting safely to `Direct`
    /// mode until [`AudioMixEvent::Configure`] is processed.
    pub fn new(own_identity: impl Into<String>) -> Self {
        let own_identity = own_identity.into();
        let mix_track_name = if own_identity.is_empty() {
            String::new()
        } else {
            mix_track_name_for(&own_identity)
        };
        Self {
            configured: false,
            own_identity,
            mixer_identity: DEFAULT_MIXER_IDENTITY.to_string(),
            mix_track_name,
            e2ee_locked: false,
            server_supports_mixing: false,
            requested_mode: DownlinkAudioMode::Direct,
            effective_mode: DownlinkAudioMode::Direct,
            reason: AudioMixReason::Default,
            current_revision: 0,
            applied_revision: 0,
            mixer_present: false,
            mix_track_sid: None,
            mix_track_subscribed: false,
            mix_grace_deadline_ms: None,
            fell_back_from_mixed: false,
            return_stable_since_ms: None,
            return_to_mixed_subscribing: false,
            pending_mode_switch_to_mixed: None,
            remote_participants: BTreeSet::new(),
            subscribed_direct_identities: BTreeSet::new(),
            speaker_prefs: BTreeMap::new(),
            split_states: BTreeMap::new(),
            ack_timeout_count: 0,
        }
    }

    /// Returns whether [`AudioMixEvent::Configure`] has been called for this session.
    pub fn is_configured(&self) -> bool {
        self.configured
    }

    /// Updates the local participant identity if not already populated.
    pub fn set_own_identity(&mut self, identity: impl Into<String>) {
        let identity = identity.into();
        if !identity.is_empty() {
            self.own_identity = identity;
            if self.mix_track_name.is_empty() {
                self.mix_track_name = mix_track_name_for(&self.own_identity);
            }
        }
    }

    /// Enforces fail-closed E2EE lock for the rest of the session.
    pub fn enforce_e2ee_lock(&mut self, now_ms: u64) -> Vec<AudioMixAction> {
        if self.e2ee_locked {
            return Vec::new();
        }
        self.e2ee_locked = true;
        self.server_supports_mixing = false;
        self.requested_mode = DownlinkAudioMode::Direct;
        self.fell_back_from_mixed = false;
        self.return_stable_since_ms = None;
        self.return_to_mixed_subscribing = false;
        self.pending_mode_switch_to_mixed = None;
        self.mix_grace_deadline_ms = None;
        let _ = now_ms;
        if self.effective_mode == DownlinkAudioMode::Mixed || self.mix_track_subscribed {
            self.trigger_fallback_to_direct(AudioMixReason::E2ee, false)
        } else {
            self.reason = AudioMixReason::E2ee;
            Vec::new()
        }
    }

    /// Returns the configured mixer service identity (defaults to `"mumbo-mixer"`).
    pub fn mixer_identity(&self) -> &str {
        &self.mixer_identity
    }

    /// Returns the expected mix track name for the local listener.
    pub fn mix_track_name(&self) -> String {
        if !self.mix_track_name.is_empty() {
            self.mix_track_name.clone()
        } else if !self.own_identity.is_empty() {
            mix_track_name_for(&self.own_identity)
        } else {
            String::new()
        }
    }

    /// Returns the current effective downlink mode.
    pub fn effective_mode(&self) -> DownlinkAudioMode {
        self.effective_mode
    }

    /// Returns the number of per-speaker split ACK timeouts observed in this session.
    pub fn ack_timeout_count(&self) -> u64 {
        self.ack_timeout_count
    }

    /// Builds a point-in-time [`AudioMixSubscriptionRouter`] reflecting the
    /// coordinator's current effective mode and confirmed split identities.
    ///
    /// Identities in `SplitPending` are intentionally excluded so raw tracks
    /// are never subscribed before the mixer acknowledges excluding them.
    pub fn router(&self) -> AudioMixSubscriptionRouter {
        let split_identities: BTreeSet<String> = self
            .split_states
            .iter()
            .filter_map(|(id, state)| match state {
                SpeakerSplitState::Split { .. } => Some(id.clone()),
                SpeakerSplitState::SplitPending { .. } => None,
            })
            .collect();
        let router_mixer_present = match self.effective_mode {
            // While Mixed is active (including initial grace window before
            // MixerPresence arrives), router stays in Mixed so unsliced raw
            // tracks are not eagerly subscribed during startup.
            DownlinkAudioMode::Mixed => true,
            DownlinkAudioMode::Direct => self.mixer_present,
        };
        AudioMixSubscriptionRouter {
            effective_mode: self.effective_mode,
            own_identity: self.own_identity.clone(),
            mixer_identity: self.mixer_identity.clone(),
            mix_track_name: self.mix_track_name(),
            split_identities,
            e2ee_active: self.e2ee_locked,
            has_e2ee_key: self.e2ee_locked,
            mixer_present: router_mixer_present,
        }
    }

    /// Returns a strictly redacted [`AudioMixStatus`] diagnostic snapshot.
    pub fn status(&self) -> AudioMixStatus {
        let split_identities: Vec<String> = if self.effective_mode == DownlinkAudioMode::Mixed {
            self.split_states
                .iter()
                .filter_map(|(id, state)| match state {
                    SpeakerSplitState::Split { .. } => Some(id.clone()),
                    SpeakerSplitState::SplitPending { .. } => None,
                })
                .collect()
        } else {
            self.speaker_prefs
                .iter()
                .filter(|&(_, pref)| pref.split)
                .map(|(id, _)| id.clone())
                .collect()
        };

        let pending_revision = if self.current_revision > self.applied_revision {
            Some(self.current_revision)
        } else {
            None
        };

        AudioMixStatus {
            requested_mode: self.requested_mode,
            effective_mode: self.effective_mode,
            reason: self.reason,
            split_identities,
            pending_revision,
            applied_revision: self.applied_revision,
        }
    }

    /// Processes a single event at monotonic timestamp `now_ms` and returns the
    /// ordered batch of actions to execute.
    pub fn handle_event(&mut self, event: AudioMixEvent, now_ms: u64) -> Vec<AudioMixAction> {
        match event {
            AudioMixEvent::Configure { config } => self.handle_configure(config, now_ms),
            AudioMixEvent::HydrateSpeakerPreferences { speakers } => {
                self.handle_hydrate_speaker_preferences(speakers, now_ms)
            }
            AudioMixEvent::SetMode { mode } => self.handle_set_mode(mode, now_ms),
            AudioMixEvent::MixerPresence { present } => self.handle_mixer_presence(present, now_ms),
            AudioMixEvent::MixTrackPublished { sid } => {
                self.handle_mix_track_published(sid, now_ms)
            }
            AudioMixEvent::MixTrackSubscribed => self.handle_mix_track_subscribed(),
            AudioMixEvent::MixTrackUnsubscribed { sid } => {
                self.handle_mix_track_unsubscribed(sid, now_ms)
            }
            AudioMixEvent::MixTrackUnpublished { sid } => {
                self.handle_mix_track_unpublished(sid, now_ms)
            }
            AudioMixEvent::RequestSplit { identity } => self.handle_request_split(identity, now_ms),
            AudioMixEvent::RequestRefold { identity } => self.handle_request_refold(identity),
            AudioMixEvent::SetSpeakerVolume { identity, volume } => {
                self.handle_set_speaker_volume(identity, volume)
            }
            AudioMixEvent::SetSpeakerMuted { identity, muted } => {
                self.handle_set_speaker_muted(identity, muted)
            }
            AudioMixEvent::PreferencesAcked { applied_revision } => {
                self.handle_preferences_acked(applied_revision)
            }
            AudioMixEvent::DirectTrackSubscribed { identity } => {
                self.handle_direct_track_subscribed(identity)
            }
            AudioMixEvent::DirectTrackUnsubscribed { identity } => {
                self.handle_direct_track_unsubscribed(identity)
            }
            AudioMixEvent::RemoteParticipantJoined { identity } => {
                self.handle_remote_participant_joined(identity, now_ms)
            }
            AudioMixEvent::RemoteParticipantLeft { identity } => {
                self.handle_remote_participant_left(identity)
            }
            AudioMixEvent::Tick => self.handle_tick(now_ms),
        }
    }

    fn alloc_revision(&mut self) -> u64 {
        self.current_revision = self
            .current_revision
            .max(self.applied_revision)
            .saturating_add(1);
        self.current_revision
    }

    fn is_valid_remote_human(&self, identity: &str) -> bool {
        if validate_speaker_identity(identity).is_err() {
            return false;
        }
        if is_mixer_identity(identity, &self.mixer_identity)
            || is_mixer_identity(identity, DEFAULT_MIXER_IDENTITY)
        {
            return false;
        }
        if !self.own_identity.is_empty() && identity == self.own_identity {
            return false;
        }
        true
    }

    fn effective_gain_for(&self, identity: &str) -> f32 {
        self.speaker_prefs
            .get(identity)
            .copied()
            .unwrap_or_default()
            .effective_gain()
    }

    fn sanitize_and_merge_speakers(&mut self, speakers: BTreeMap<String, SpeakerMixPreference>) {
        for (id, pref) in speakers {
            if !self.is_valid_remote_human(&id) {
                continue;
            }
            if !self.speaker_prefs.contains_key(&id)
                && self.speaker_prefs.len() >= MAX_SPEAKER_PREFERENCES
            {
                break;
            }
            self.speaker_prefs.insert(id, pref.clamped());
        }
    }

    fn is_currently_direct_or_split(&self, identity: &str) -> bool {
        self.subscribed_direct_identities.contains(identity)
            || matches!(
                self.split_states.get(identity),
                Some(SpeakerSplitState::Split { .. })
            )
    }

    fn handle_configure(
        &mut self,
        config: AudioMixSessionConfig,
        now_ms: u64,
    ) -> Vec<AudioMixAction> {
        self.configured = true;
        if let Some(own) = config.own_identity.as_ref().filter(|s| !s.is_empty()) {
            self.own_identity = own.clone();
        }
        if !config.token_config.mixer_identity.trim().is_empty() {
            self.mixer_identity = config.token_config.mixer_identity.clone();
        } else {
            self.mixer_identity = DEFAULT_MIXER_IDENTITY.to_string();
        }
        if !config.token_config.mix_track_name.is_empty() {
            self.mix_track_name = config.token_config.mix_track_name.clone();
        } else if !self.own_identity.is_empty() {
            self.mix_track_name = mix_track_name_for(&self.own_identity);
        }

        // Preserve any session-level E2EE lock once triggered.
        let e2ee_now = self.e2ee_locked || config.is_e2ee_locked();
        self.e2ee_locked = e2ee_now;
        self.server_supports_mixing = !e2ee_now && config.server_supports_mixing();
        self.pending_mode_switch_to_mixed = None;
        self.return_stable_since_ms = None;
        self.return_to_mixed_subscribing = false;
        self.fell_back_from_mixed = false;
        self.mix_grace_deadline_ms = None;
        self.split_states.clear();

        self.sanitize_and_merge_speakers(config.speakers);

        if self.e2ee_locked || config.token_config.mode == DownlinkAudioMode::Direct {
            let reason = if self.e2ee_locked {
                AudioMixReason::E2ee
            } else {
                config.token_config.reason
            };
            self.requested_mode = DownlinkAudioMode::Direct;
            return self.trigger_fallback_to_direct(reason, false);
        }

        // Mixed mode requested and allowed.
        self.requested_mode = DownlinkAudioMode::Mixed;
        self.effective_mode = DownlinkAudioMode::Mixed;
        self.reason = AudioMixReason::Default;
        if !self.mix_track_subscribed {
            self.mix_grace_deadline_ms = Some(now_ms.saturating_add(AUDIO_MIX_GRACE_MS));
        }

        let mut actions = Vec::new();
        if self.mixer_present && self.mix_track_sid.is_some() && !self.mix_track_subscribed {
            actions.push(AudioMixAction::SubscribeMix);
        }

        if !self.speaker_prefs.is_empty() {
            let revision = self.alloc_revision();
            let deadline_ms = now_ms.saturating_add(AUDIO_MIX_ACK_TIMEOUT_MS);
            for (id, pref) in &self.speaker_prefs {
                if pref.split && self.remote_participants.contains(id) {
                    self.split_states.insert(
                        id.clone(),
                        SpeakerSplitState::SplitPending {
                            revision,
                            deadline_ms,
                        },
                    );
                }
            }
            actions.push(AudioMixAction::PushPreferences {
                revision,
                mode: DownlinkAudioMode::Mixed,
                speakers: self.speaker_prefs.clone(),
            });
        }

        actions
    }

    fn handle_hydrate_speaker_preferences(
        &mut self,
        speakers: BTreeMap<String, SpeakerMixPreference>,
        now_ms: u64,
    ) -> Vec<AudioMixAction> {
        let prev_prefs = self.speaker_prefs.clone();
        self.sanitize_and_merge_speakers(speakers);

        let mut actions = Vec::new();
        let mut refolded = Vec::new();
        let mut newly_pending_splits = Vec::new();

        for (id, pref) in &self.speaker_prefs {
            let was_split = prev_prefs.get(id).is_some_and(|p| p.split);
            if pref.split && !was_split {
                if self.effective_mode == DownlinkAudioMode::Mixed
                    && self.remote_participants.contains(id)
                    && !self.split_states.contains_key(id)
                {
                    newly_pending_splits.push(id.clone());
                }
            } else if !pref.split && was_split && self.split_states.remove(id).is_some() {
                self.subscribed_direct_identities.remove(id);
                if self.effective_mode == DownlinkAudioMode::Mixed {
                    refolded.push(id.clone());
                }
            } else if pref.split
                && self.effective_mode == DownlinkAudioMode::Mixed
                && self.remote_participants.contains(id)
                && !self.split_states.contains_key(id)
            {
                newly_pending_splits.push(id.clone());
            }
        }

        // Anti-double-audio: drop any refolded raw tracks strictly before pushing.
        for id in refolded {
            actions.push(AudioMixAction::UnsubscribeDirect { identity: id });
        }

        if self.effective_mode == DownlinkAudioMode::Mixed && !self.speaker_prefs.is_empty() {
            let revision = self.alloc_revision();
            let deadline_ms = now_ms.saturating_add(AUDIO_MIX_ACK_TIMEOUT_MS);
            for id in newly_pending_splits {
                self.split_states.insert(
                    id,
                    SpeakerSplitState::SplitPending {
                        revision,
                        deadline_ms,
                    },
                );
            }
            actions.push(AudioMixAction::PushPreferences {
                revision,
                mode: self.requested_mode,
                speakers: self.speaker_prefs.clone(),
            });
        } else if self.effective_mode == DownlinkAudioMode::Direct {
            // Apply local gains for already-subscribed remote speakers whose
            // volume/mute changed via hydration.
            for (id, pref) in &self.speaker_prefs {
                let prev_gain = prev_prefs
                    .get(id)
                    .copied()
                    .unwrap_or_default()
                    .effective_gain();
                let new_gain = pref.effective_gain();
                if self.subscribed_direct_identities.contains(id)
                    && (prev_gain - new_gain).abs() > f32::EPSILON
                {
                    actions.push(AudioMixAction::ApplyLocalGain {
                        identity: id.clone(),
                        gain: new_gain,
                    });
                }
            }
        }

        actions
    }

    fn handle_set_mode(&mut self, mode: DownlinkAudioMode, now_ms: u64) -> Vec<AudioMixAction> {
        match mode {
            DownlinkAudioMode::Direct => {
                if self.effective_mode == DownlinkAudioMode::Direct
                    && self.requested_mode == DownlinkAudioMode::Direct
                    && self.pending_mode_switch_to_mixed.is_none()
                    && !self.mix_track_subscribed
                {
                    return Vec::new();
                }

                let was_mixed_or_subscribed = self.effective_mode == DownlinkAudioMode::Mixed
                    || self.mix_track_subscribed
                    || self.return_to_mixed_subscribing
                    || self.pending_mode_switch_to_mixed.is_some();

                self.requested_mode = DownlinkAudioMode::Direct;
                self.effective_mode = DownlinkAudioMode::Direct;
                self.reason = if self.e2ee_locked {
                    AudioMixReason::E2ee
                } else {
                    AudioMixReason::ClientOverride
                };
                self.mix_grace_deadline_ms = None;
                self.fell_back_from_mixed = false;
                self.return_stable_since_ms = None;
                self.return_to_mixed_subscribing = false;
                self.pending_mode_switch_to_mixed = None;
                // Clear pending split timers while preserving `speaker_prefs[*].split`.
                self.split_states
                    .retain(|_, st| matches!(st, SpeakerSplitState::Split { .. }));

                let mut actions = Vec::new();
                if was_mixed_or_subscribed {
                    self.mix_track_subscribed = false;
                    actions.push(AudioMixAction::UnsubscribeMix);
                }

                let to_subscribe: Vec<String> = self
                    .remote_participants
                    .iter()
                    .filter(|id| !self.is_currently_direct_or_split(id))
                    .cloned()
                    .collect();
                for id in to_subscribe {
                    let gain = self.effective_gain_for(&id);
                    actions.push(AudioMixAction::SubscribeDirect {
                        identity: id.clone(),
                    });
                    actions.push(AudioMixAction::ApplyLocalGain {
                        identity: id.clone(),
                        gain,
                    });
                    self.subscribed_direct_identities.insert(id);
                }

                let revision = self.alloc_revision();
                actions.push(AudioMixAction::PushPreferences {
                    revision,
                    mode: DownlinkAudioMode::Direct,
                    speakers: self.speaker_prefs.clone(),
                });
                actions
            }
            DownlinkAudioMode::Mixed => {
                // E2EE fail-closed or server does not support mixing.
                if self.e2ee_locked || !self.server_supports_mixing {
                    return Vec::new();
                }
                if self.effective_mode == DownlinkAudioMode::Mixed
                    || self.pending_mode_switch_to_mixed.is_some()
                {
                    return Vec::new();
                }

                self.requested_mode = DownlinkAudioMode::Mixed;
                self.fell_back_from_mixed = false;
                self.return_stable_since_ms = None;
                self.return_to_mixed_subscribing = false;

                let revision = self.alloc_revision();
                let deadline_ms = now_ms.saturating_add(AUDIO_MIX_GRACE_MS);
                self.pending_mode_switch_to_mixed = Some(PendingModeSwitchToMixed {
                    revision,
                    deadline_ms,
                    acked: false,
                    mix_subscribed: self.mix_track_subscribed,
                });

                let mut actions = vec![AudioMixAction::PushPreferences {
                    revision,
                    mode: DownlinkAudioMode::Mixed,
                    speakers: self.speaker_prefs.clone(),
                }];

                if self.mix_track_sid.is_some() && !self.mix_track_subscribed {
                    actions.push(AudioMixAction::SubscribeMix);
                }
                actions
            }
        }
    }

    fn handle_mixer_presence(&mut self, present: bool, now_ms: u64) -> Vec<AudioMixAction> {
        self.mixer_present = present;
        if present {
            let mut actions = Vec::new();
            if self.effective_mode == DownlinkAudioMode::Mixed
                || self.pending_mode_switch_to_mixed.is_some()
            {
                if self.mix_track_sid.is_some() && !self.mix_track_subscribed {
                    actions.push(AudioMixAction::SubscribeMix);
                }
            } else if self.can_arm_return_to_mixed()
                && self.mix_track_sid.is_some()
                && self.return_stable_since_ms.is_none()
            {
                self.return_stable_since_ms = Some(now_ms);
            }
            return actions;
        }

        // Mixer lost.
        self.mix_track_sid = None;
        self.return_stable_since_ms = None;

        if self.return_to_mixed_subscribing {
            self.return_to_mixed_subscribing = false;
            self.mix_track_subscribed = false;
            return vec![AudioMixAction::UnsubscribeMix];
        }

        if self.effective_mode == DownlinkAudioMode::Mixed {
            return self.trigger_fallback_to_direct(AudioMixReason::MixerUnavailable, true);
        }

        if self.mix_track_subscribed {
            self.mix_track_subscribed = false;
            return vec![AudioMixAction::UnsubscribeMix];
        }

        Vec::new()
    }

    fn is_stale_mix_sid(&self, sid: Option<&str>) -> bool {
        let Some(incoming) = sid.filter(|s| !s.is_empty()) else {
            return false;
        };
        let Some(current) = self.mix_track_sid.as_deref().filter(|s| !s.is_empty()) else {
            return false;
        };
        incoming != current
    }

    fn handle_mix_track_published(&mut self, sid: String, now_ms: u64) -> Vec<AudioMixAction> {
        self.mixer_present = true;
        let replaced_sid = self
            .mix_track_sid
            .as_deref()
            .is_some_and(|prev| !prev.is_empty() && !sid.is_empty() && prev != sid);
        if replaced_sid {
            self.mix_track_subscribed = false;
            if let Some(pending) = &mut self.pending_mode_switch_to_mixed {
                pending.mix_subscribed = false;
            }
        }
        self.mix_track_sid = Some(sid);

        if self.effective_mode == DownlinkAudioMode::Mixed {
            if !self.mix_track_subscribed {
                return vec![AudioMixAction::SubscribeMix];
            }
            return Vec::new();
        }

        if self.pending_mode_switch_to_mixed.is_some() && !self.mix_track_subscribed {
            return vec![AudioMixAction::SubscribeMix];
        }

        if self.can_arm_return_to_mixed() && self.return_stable_since_ms.is_none() {
            self.return_stable_since_ms = Some(now_ms);
        }

        Vec::new()
    }

    fn handle_mix_track_subscribed(&mut self) -> Vec<AudioMixAction> {
        self.mixer_present = true;
        self.mix_track_subscribed = true;
        self.mix_grace_deadline_ms = None;

        if let Some(mut pending) = self.pending_mode_switch_to_mixed {
            pending.mix_subscribed = true;
            if pending.acked {
                self.pending_mode_switch_to_mixed = None;
                return self.complete_transition_to_mixed();
            }
            self.pending_mode_switch_to_mixed = Some(pending);
            return Vec::new();
        }

        if self.return_to_mixed_subscribing {
            self.return_to_mixed_subscribing = false;
            self.return_stable_since_ms = None;
            return self.complete_transition_to_mixed();
        }

        if self.effective_mode == DownlinkAudioMode::Direct {
            // Never play the mix track while in Direct mode.
            self.mix_track_subscribed = false;
            return vec![AudioMixAction::UnsubscribeMix];
        }

        Vec::new()
    }

    fn handle_mix_track_unsubscribed(
        &mut self,
        sid: Option<String>,
        now_ms: u64,
    ) -> Vec<AudioMixAction> {
        if self.is_stale_mix_sid(sid.as_deref()) {
            return Vec::new();
        }
        // Local unsubscribe (e.g., Mixed -> Direct or transient drop) leaves
        // `mix_track_sid` intact while the remote track remains published so a
        // prompt `SetMode(Mixed)` or return-to-mixed can re-subscribe without
        // waiting for a new `TrackPublished` event.
        self.mix_track_subscribed = false;
        self.return_to_mixed_subscribing = false;
        if let Some(pending) = &mut self.pending_mode_switch_to_mixed {
            pending.mix_subscribed = false;
        }
        if self.effective_mode == DownlinkAudioMode::Mixed && self.mix_grace_deadline_ms.is_none() {
            self.mix_grace_deadline_ms = Some(now_ms.saturating_add(AUDIO_MIX_GRACE_MS));
        }
        Vec::new()
    }

    fn handle_mix_track_unpublished(
        &mut self,
        sid: Option<String>,
        now_ms: u64,
    ) -> Vec<AudioMixAction> {
        if self.is_stale_mix_sid(sid.as_deref()) {
            return Vec::new();
        }
        self.mix_track_subscribed = false;
        self.mix_track_sid = None;
        self.return_stable_since_ms = None;
        self.return_to_mixed_subscribing = false;
        if let Some(pending) = &mut self.pending_mode_switch_to_mixed {
            pending.mix_subscribed = false;
        }
        if self.effective_mode == DownlinkAudioMode::Mixed && self.mix_grace_deadline_ms.is_none() {
            self.mix_grace_deadline_ms = Some(now_ms.saturating_add(AUDIO_MIX_GRACE_MS));
        }
        Vec::new()
    }

    fn handle_request_split(&mut self, identity: String, now_ms: u64) -> Vec<AudioMixAction> {
        if !self.is_valid_remote_human(&identity) {
            return Vec::new();
        }

        if self.effective_mode == DownlinkAudioMode::Mixed {
            if self.split_states.contains_key(&identity) {
                return Vec::new();
            }
            if !self.speaker_prefs.contains_key(&identity)
                && self.speaker_prefs.len() >= MAX_SPEAKER_PREFERENCES
            {
                return Vec::new();
            }
            let pref = self.speaker_prefs.entry(identity.clone()).or_default();
            pref.split = true;

            let revision = self.alloc_revision();
            let deadline_ms = now_ms.saturating_add(AUDIO_MIX_ACK_TIMEOUT_MS);
            self.split_states.insert(
                identity,
                SpeakerSplitState::SplitPending {
                    revision,
                    deadline_ms,
                },
            );
            return vec![AudioMixAction::PushPreferences {
                revision,
                mode: self.requested_mode,
                speakers: self.speaker_prefs.clone(),
            }];
        }

        // Direct mode: allow editing persisted split preference without
        // dropping or re-subscribing the active direct track.
        if self
            .speaker_prefs
            .get(&identity)
            .is_some_and(|pref| pref.split)
        {
            return Vec::new();
        }
        if !self.speaker_prefs.contains_key(&identity)
            && self.speaker_prefs.len() >= MAX_SPEAKER_PREFERENCES
        {
            return Vec::new();
        }
        let pref = self.speaker_prefs.entry(identity).or_default();
        pref.split = true;

        if self.configured && !self.e2ee_locked && self.server_supports_mixing {
            let revision = self.alloc_revision();
            return vec![AudioMixAction::PushPreferences {
                revision,
                mode: self.requested_mode,
                speakers: self.speaker_prefs.clone(),
            }];
        }
        Vec::new()
    }

    fn handle_request_refold(&mut self, identity: String) -> Vec<AudioMixAction> {
        if !self.is_valid_remote_human(&identity) {
            return Vec::new();
        }

        let in_split_states = self.split_states.contains_key(&identity);
        let pref_split = self
            .speaker_prefs
            .get(&identity)
            .is_some_and(|pref| pref.split);
        if !in_split_states && !pref_split {
            return Vec::new();
        }

        if let Some(pref) = self.speaker_prefs.get_mut(&identity) {
            pref.split = false;
        }
        self.split_states.remove(&identity);

        if self.effective_mode == DownlinkAudioMode::Mixed {
            self.subscribed_direct_identities.remove(&identity);
            let revision = self.alloc_revision();
            // Anti-double-audio: strictly drop raw track BEFORE pushing
            // `split: false` to the server.
            return vec![
                AudioMixAction::UnsubscribeDirect { identity },
                AudioMixAction::PushPreferences {
                    revision,
                    mode: self.requested_mode,
                    speakers: self.speaker_prefs.clone(),
                },
            ];
        }

        // Direct mode: keep direct subscription intact, just sync preference.
        if self.configured && !self.e2ee_locked && self.server_supports_mixing {
            let revision = self.alloc_revision();
            return vec![AudioMixAction::PushPreferences {
                revision,
                mode: self.requested_mode,
                speakers: self.speaker_prefs.clone(),
            }];
        }
        Vec::new()
    }

    fn handle_set_speaker_volume(&mut self, identity: String, volume: f32) -> Vec<AudioMixAction> {
        if !self.is_valid_remote_human(&identity) {
            return Vec::new();
        }
        if !self.speaker_prefs.contains_key(&identity)
            && self.speaker_prefs.len() >= MAX_SPEAKER_PREFERENCES
        {
            return Vec::new();
        }
        let clamped = clamp_speaker_volume(volume);
        let pref = self.speaker_prefs.entry(identity.clone()).or_default();
        pref.volume = clamped;
        let gain = pref.effective_gain();
        self.emit_speaker_gain_or_pref_actions(identity, gain)
    }

    fn handle_set_speaker_muted(&mut self, identity: String, muted: bool) -> Vec<AudioMixAction> {
        if !self.is_valid_remote_human(&identity) {
            return Vec::new();
        }
        if !self.speaker_prefs.contains_key(&identity)
            && self.speaker_prefs.len() >= MAX_SPEAKER_PREFERENCES
        {
            return Vec::new();
        }
        let pref = self.speaker_prefs.entry(identity.clone()).or_default();
        pref.muted = muted;
        let gain = pref.effective_gain();
        self.emit_speaker_gain_or_pref_actions(identity, gain)
    }

    fn emit_speaker_gain_or_pref_actions(
        &mut self,
        identity: String,
        gain: f32,
    ) -> Vec<AudioMixAction> {
        if self.effective_mode == DownlinkAudioMode::Mixed {
            let is_split_subscribed = matches!(
                self.split_states.get(&identity),
                Some(SpeakerSplitState::Split {
                    subscribed: true,
                    ..
                })
            );
            let mut actions = Vec::new();
            if is_split_subscribed {
                actions.push(AudioMixAction::ApplyLocalGain { identity, gain });
            }
            let revision = self.alloc_revision();
            actions.push(AudioMixAction::PushPreferences {
                revision,
                mode: self.requested_mode,
                speakers: self.speaker_prefs.clone(),
            });
            return actions;
        }

        // Direct mode: apply locally immediately.
        vec![AudioMixAction::ApplyLocalGain { identity, gain }]
    }

    fn handle_preferences_acked(&mut self, applied_revision: u64) -> Vec<AudioMixAction> {
        if applied_revision <= self.applied_revision {
            return Vec::new();
        }
        self.applied_revision = applied_revision;

        let mut actions = Vec::new();

        // Satisfy all pending splits whose revision <= applied_revision (cumulative).
        let ready_splits: Vec<String> = self
            .split_states
            .iter()
            .filter_map(|(id, state)| match state {
                SpeakerSplitState::SplitPending { revision, .. }
                    if applied_revision >= *revision =>
                {
                    Some(id.clone())
                }
                _ => None,
            })
            .collect();

        for id in ready_splits {
            let already_sub = self.subscribed_direct_identities.contains(&id);
            self.split_states.insert(
                id.clone(),
                SpeakerSplitState::Split {
                    subscribed: already_sub,
                    gain_seeded: already_sub,
                },
            );
            if !already_sub {
                actions.push(AudioMixAction::SubscribeDirect { identity: id });
            }
        }

        // Check pending live Direct -> Mixed transition.
        if let Some(mut pending) = self.pending_mode_switch_to_mixed {
            if applied_revision >= pending.revision {
                pending.acked = true;
                if pending.mix_subscribed {
                    self.pending_mode_switch_to_mixed = None;
                    actions.extend(self.complete_transition_to_mixed());
                } else {
                    self.pending_mode_switch_to_mixed = Some(pending);
                }
            }
        }

        actions
    }

    fn handle_direct_track_subscribed(&mut self, identity: String) -> Vec<AudioMixAction> {
        if !self.is_valid_remote_human(&identity) {
            return Vec::new();
        }
        self.remote_participants.insert(identity.clone());
        self.subscribed_direct_identities.insert(identity.clone());

        if let Some(SpeakerSplitState::Split {
            subscribed,
            gain_seeded,
        }) = self.split_states.get_mut(&identity)
        {
            *subscribed = true;
            if !*gain_seeded {
                *gain_seeded = true;
                let gain = self.effective_gain_for(&identity);
                return vec![AudioMixAction::ApplyLocalGain { identity, gain }];
            }
        }

        Vec::new()
    }

    fn handle_direct_track_unsubscribed(&mut self, identity: String) -> Vec<AudioMixAction> {
        self.subscribed_direct_identities.remove(&identity);
        if let Some(SpeakerSplitState::Split {
            subscribed,
            gain_seeded,
        }) = self.split_states.get_mut(&identity)
        {
            *subscribed = false;
            *gain_seeded = false;
        }
        Vec::new()
    }

    fn handle_remote_participant_joined(
        &mut self,
        identity: String,
        now_ms: u64,
    ) -> Vec<AudioMixAction> {
        if !self.is_valid_remote_human(&identity) {
            return Vec::new();
        }
        self.remote_participants.insert(identity.clone());

        // Persisted split-speaker auto-split via anti-double-audio handshake.
        if self.effective_mode == DownlinkAudioMode::Mixed
            && self.speaker_prefs.get(&identity).is_some_and(|p| p.split)
            && !self.split_states.contains_key(&identity)
        {
            let revision = self.alloc_revision();
            let deadline_ms = now_ms.saturating_add(AUDIO_MIX_ACK_TIMEOUT_MS);
            self.split_states.insert(
                identity,
                SpeakerSplitState::SplitPending {
                    revision,
                    deadline_ms,
                },
            );
            return vec![AudioMixAction::PushPreferences {
                revision,
                mode: self.requested_mode,
                speakers: self.speaker_prefs.clone(),
            }];
        }

        Vec::new()
    }

    fn handle_remote_participant_left(&mut self, identity: String) -> Vec<AudioMixAction> {
        self.remote_participants.remove(&identity);
        self.subscribed_direct_identities.remove(&identity);
        self.split_states.remove(&identity);
        Vec::new()
    }

    fn handle_tick(&mut self, now_ms: u64) -> Vec<AudioMixAction> {
        let mut actions = Vec::new();

        // 1. Single-speaker split ACK timeouts — strictly isolated to the timed-out
        // speaker; NEVER triggers room-wide FallbackToDirect.
        let timed_out_splits: Vec<String> = self
            .split_states
            .iter()
            .filter_map(|(id, state)| match state {
                SpeakerSplitState::SplitPending { deadline_ms, .. } if now_ms >= *deadline_ms => {
                    Some(id.clone())
                }
                _ => None,
            })
            .collect();

        for id in timed_out_splits {
            self.ack_timeout_count = self.ack_timeout_count.saturating_add(1);
            let already_sub = self.subscribed_direct_identities.contains(&id);
            self.split_states.insert(
                id.clone(),
                SpeakerSplitState::Split {
                    subscribed: already_sub,
                    gain_seeded: already_sub,
                },
            );
            if !already_sub {
                actions.push(AudioMixAction::SubscribeDirect { identity: id });
            }
        }

        // 2. Mixed startup grace timeout -> room-wide fallback to Direct.
        if self.effective_mode == DownlinkAudioMode::Mixed
            && !self.mix_track_subscribed
            && self
                .mix_grace_deadline_ms
                .is_some_and(|deadline| now_ms >= deadline)
        {
            actions.extend(self.trigger_fallback_to_direct(AudioMixReason::MixerUnavailable, true));
            return actions;
        }

        // 3. Pending live Direct -> Mixed timeout -> stay cleanly in Direct.
        if let Some(pending) = self.pending_mode_switch_to_mixed {
            if now_ms >= pending.deadline_ms {
                self.pending_mode_switch_to_mixed = None;
                self.reason = AudioMixReason::MixerUnavailable;
                if self.mix_track_subscribed {
                    self.mix_track_subscribed = false;
                    actions.push(AudioMixAction::UnsubscribeMix);
                }
            }
        }

        // 4. Automatic return-to-mixed after AUDIO_MIX_RETURN_STABLE_MS of
        // continuous mixer + mix-track presence following a fallback.
        if self.can_arm_return_to_mixed() && self.mixer_present && self.mix_track_sid.is_some() {
            match self.return_stable_since_ms {
                None => {
                    self.return_stable_since_ms = Some(now_ms);
                }
                Some(since)
                    if !self.return_to_mixed_subscribing
                        && now_ms.saturating_sub(since) >= AUDIO_MIX_RETURN_STABLE_MS =>
                {
                    self.return_to_mixed_subscribing = true;
                    actions.push(AudioMixAction::SubscribeMix);
                }
                _ => {}
            }
        }

        actions
    }

    fn can_arm_return_to_mixed(&self) -> bool {
        self.fell_back_from_mixed
            && !self.e2ee_locked
            && self.server_supports_mixing
            && self.requested_mode == DownlinkAudioMode::Mixed
            && self.effective_mode == DownlinkAudioMode::Direct
            && self.pending_mode_switch_to_mixed.is_none()
    }

    fn trigger_fallback_to_direct(
        &mut self,
        reason: AudioMixReason,
        allow_auto_return: bool,
    ) -> Vec<AudioMixAction> {
        self.effective_mode = DownlinkAudioMode::Direct;
        self.reason = reason;
        self.mix_grace_deadline_ms = None;
        self.mix_track_subscribed = false;
        self.return_stable_since_ms = None;
        self.return_to_mixed_subscribing = false;
        self.pending_mode_switch_to_mixed = None;
        self.fell_back_from_mixed = allow_auto_return && !self.e2ee_locked;

        // Drop pending split timers while retaining already-split speakers and
        // persisted `speaker_prefs`.
        self.split_states
            .retain(|_, st| matches!(st, SpeakerSplitState::Split { .. }));

        let mut actions = vec![AudioMixAction::FallbackToDirect { reason }];

        // Subscribe every remote human microphone speaker not already direct/split.
        let to_subscribe: Vec<String> = self
            .remote_participants
            .iter()
            .filter(|id| !self.is_currently_direct_or_split(id))
            .cloned()
            .collect();
        for id in to_subscribe {
            self.subscribed_direct_identities.insert(id.clone());
            actions.push(AudioMixAction::SubscribeDirect { identity: id });
        }

        actions.push(AudioMixAction::UnsubscribeMix);
        actions
    }

    fn complete_transition_to_mixed(&mut self) -> Vec<AudioMixAction> {
        self.effective_mode = DownlinkAudioMode::Mixed;
        self.reason = AudioMixReason::Default;
        self.fell_back_from_mixed = false;
        self.return_stable_since_ms = None;
        self.return_to_mixed_subscribing = false;
        self.mix_grace_deadline_ms = None;

        // Preserve any remote speakers marked `split: true` as active Split
        // (they are already subscribed direct and were included in the acked
        // preferences).
        for (id, pref) in &self.speaker_prefs {
            if pref.split && self.remote_participants.contains(id) {
                let is_sub = self.subscribed_direct_identities.contains(id);
                self.split_states
                    .entry(id.clone())
                    .or_insert(SpeakerSplitState::Split {
                        subscribed: is_sub,
                        gain_seeded: true,
                    });
            }
        }

        let mut actions = vec![AudioMixAction::ReturnToMixed];
        let to_unsubscribe: Vec<String> = self
            .remote_participants
            .iter()
            .filter(|id| {
                !self.speaker_prefs.get(*id).is_some_and(|p| p.split)
                    && !matches!(
                        self.split_states.get(*id),
                        Some(SpeakerSplitState::Split { .. })
                    )
            })
            .cloned()
            .collect();

        for id in to_unsubscribe {
            self.subscribed_direct_identities.remove(&id);
            actions.push(AudioMixAction::UnsubscribeDirect { identity: id });
        }

        actions
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn mixed_token_config(identity: &str) -> TokenAudioMixConfig {
        TokenAudioMixConfig {
            mode: DownlinkAudioMode::Mixed,
            reason: AudioMixReason::Default,
            mixer_identity: DEFAULT_MIXER_IDENTITY.to_string(),
            mix_track_name: mix_track_name_for(identity),
            sample_rate_hz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
            channels: DEFAULT_AUDIO_MIX_CHANNELS,
        }
    }

    fn direct_token_config(identity: &str, reason: AudioMixReason) -> TokenAudioMixConfig {
        TokenAudioMixConfig {
            mode: DownlinkAudioMode::Direct,
            reason,
            mixer_identity: DEFAULT_MIXER_IDENTITY.to_string(),
            mix_track_name: mix_track_name_for(identity),
            sample_rate_hz: DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
            channels: DEFAULT_AUDIO_MIX_CHANNELS,
        }
    }

    fn session_cfg(token_config: TokenAudioMixConfig, e2ee_active: bool) -> AudioMixSessionConfig {
        AudioMixSessionConfig {
            token_config,
            e2ee_active,
            has_e2ee_key: false,
            own_identity: Some("alice".to_string()),
            server_audio_mix_supported: None,
            speakers: BTreeMap::new(),
        }
    }

    #[test]
    fn router_decision_table_covers_every_row_and_edge_cases() {
        let mut splits = BTreeSet::new();
        splits.insert("bob".to_string());

        let direct_router = AudioMixSubscriptionRouter::new(
            DownlinkAudioMode::Direct,
            "alice",
            DEFAULT_MIXER_IDENTITY,
            "mumbo-mix:alice",
            splits.clone(),
        );
        let mixed_router = AudioMixSubscriptionRouter::new(
            DownlinkAudioMode::Mixed,
            "alice",
            DEFAULT_MIXER_IDENTITY,
            "mumbo-mix:alice",
            splits,
        );

        let human_bob = RemoteAudioPublication {
            participant_identity: "bob".to_string(),
            track_name: "microphone".to_string(),
            source: RemoteAudioTrackSource::Microphone,
            is_muted: false,
        };
        let human_carol = RemoteAudioPublication {
            participant_identity: "carol".to_string(),
            track_name: "microphone".to_string(),
            source: RemoteAudioTrackSource::Microphone,
            is_muted: false,
        };
        let own_mix = RemoteAudioPublication {
            participant_identity: DEFAULT_MIXER_IDENTITY.to_string(),
            track_name: "mumbo-mix:alice".to_string(),
            source: RemoteAudioTrackSource::Microphone,
            is_muted: false,
        };
        let other_mix = RemoteAudioPublication {
            participant_identity: DEFAULT_MIXER_IDENTITY.to_string(),
            track_name: "mumbo-mix:bob".to_string(),
            source: RemoteAudioTrackSource::Microphone,
            is_muted: false,
        };
        let mixer_whip_like = RemoteAudioPublication {
            participant_identity: "MUMBO-MIXER".to_string(),
            track_name: "mumbo-mix:carol".to_string(),
            source: RemoteAudioTrackSource::UnknownWhip,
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
            track_name: "ingress-audio".to_string(),
            source: RemoteAudioTrackSource::UnknownWhip,
            is_muted: false,
        };

        // Row 1: Direct + any human microphone -> Subscribe
        assert_eq!(
            direct_router.decide(&human_bob),
            RouteDecision {
                decision: SubscriptionDecision::Subscribe,
                reason: SubscriptionReason::DirectHumanMicrophone,
            }
        );
        assert_eq!(
            direct_router.decide(&human_carol).decision,
            SubscriptionDecision::Subscribe
        );

        // Row 2: Direct + any track from mumbo-mixer -> Unsubscribe (never play mix in direct)
        assert_eq!(
            direct_router.decide(&own_mix),
            RouteDecision {
                decision: SubscriptionDecision::Unsubscribe,
                reason: SubscriptionReason::DirectRejectMixer,
            }
        );
        assert_eq!(
            direct_router.decide(&other_mix),
            RouteDecision {
                decision: SubscriptionDecision::Unsubscribe,
                reason: SubscriptionReason::DirectRejectMixer,
            }
        );
        assert_eq!(
            direct_router.decide(&mixer_whip_like),
            RouteDecision {
                decision: SubscriptionDecision::Unsubscribe,
                reason: SubscriptionReason::DirectRejectMixer,
            }
        );

        // Row 3: Mixed + own mix track from mumbo-mixer -> Subscribe
        assert_eq!(
            mixed_router.decide(&own_mix),
            RouteDecision {
                decision: SubscriptionDecision::Subscribe,
                reason: SubscriptionReason::MixedOwnMixTrack,
            }
        );

        // Row 4: Mixed + another listener's mix track -> Unsubscribe
        assert_eq!(
            mixed_router.decide(&other_mix),
            RouteDecision {
                decision: SubscriptionDecision::Unsubscribe,
                reason: SubscriptionReason::MixedRejectOtherMixTrack,
            }
        );
        assert_eq!(
            mixed_router.decide(&mixer_whip_like),
            RouteDecision {
                decision: SubscriptionDecision::Unsubscribe,
                reason: SubscriptionReason::MixedRejectOtherMixTrack,
            }
        );

        // Row 5: Mixed + split human microphone -> Subscribe
        assert_eq!(
            mixed_router.decide(&human_bob),
            RouteDecision {
                decision: SubscriptionDecision::Subscribe,
                reason: SubscriptionReason::MixedSplitSpeaker,
            }
        );

        // Row 6: Mixed + non-split human microphone -> Unsubscribe
        assert_eq!(
            mixed_router.decide(&human_carol),
            RouteDecision {
                decision: SubscriptionDecision::Unsubscribe,
                reason: SubscriptionReason::MixedUnsubscribeUnsplitSpeaker,
            }
        );

        // Row 7: Mixed or Direct + screen-share audio or WHIP audio -> Subscribe
        for router in [&direct_router, &mixed_router] {
            assert_eq!(
                router.decide(&screen_audio),
                RouteDecision {
                    decision: SubscriptionDecision::Subscribe,
                    reason: SubscriptionReason::AlwaysSubscribeScreenShareAudio,
                }
            );
            assert_eq!(
                router.decide(&whip_audio),
                RouteDecision {
                    decision: SubscriptionDecision::Subscribe,
                    reason: SubscriptionReason::AlwaysSubscribeWhipOrUnknownAudio,
                }
            );
        }

        // E2EE / key / absent mixer force effective mode to Direct even if Mixed requested.
        let mut e2ee_router = mixed_router.clone();
        e2ee_router.e2ee_active = true;
        assert_eq!(
            e2ee_router.resolved_effective_mode(),
            DownlinkAudioMode::Direct
        );
        assert_eq!(
            e2ee_router.decide(&own_mix).decision,
            SubscriptionDecision::Unsubscribe
        );
        assert_eq!(
            e2ee_router.decide(&human_carol).decision,
            SubscriptionDecision::Subscribe
        );

        let mut key_router = mixed_router.clone();
        key_router.has_e2ee_key = true;
        assert_eq!(
            key_router.resolved_effective_mode(),
            DownlinkAudioMode::Direct
        );

        let mut absent_mixer_router = mixed_router;
        absent_mixer_router.mixer_present = false;
        assert_eq!(
            absent_mixer_router.resolved_effective_mode(),
            DownlinkAudioMode::Direct
        );
    }

    #[test]
    fn split_out_ordering_ack_and_local_gain_seeding() {
        let mut coord = AudioMixCoordinator::new("alice");
        coord.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(mixed_token_config("alice"), false),
            },
            0,
        );
        coord.handle_event(AudioMixEvent::MixerPresence { present: true }, 10);
        coord.handle_event(AudioMixEvent::MixTrackSubscribed, 20);
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            30,
        );

        // Prior server-side volume in Mixed mode emits ONLY PushPreferences (no local gain).
        let vol_actions = coord.handle_event(
            AudioMixEvent::SetSpeakerVolume {
                identity: "bob".to_string(),
                volume: 1.75,
            },
            100,
        );
        assert_eq!(vol_actions.len(), 1);
        assert!(matches!(
            &vol_actions[0],
            AudioMixAction::PushPreferences { revision: 1, mode: DownlinkAudioMode::Mixed, speakers }
                if (speakers["bob"].volume - 1.75).abs() < 1e-6 && !speakers["bob"].split
        ));

        // RequestSplit emits ONLY one PushPreferences { split: true } and NO SubscribeDirect.
        let split_actions = coord.handle_event(
            AudioMixEvent::RequestSplit {
                identity: "bob".to_string(),
            },
            200,
        );
        assert_eq!(split_actions.len(), 1);
        assert!(matches!(
            &split_actions[0],
            AudioMixAction::PushPreferences { revision: 2, mode: DownlinkAudioMode::Mixed, speakers }
                if speakers["bob"].split && (speakers["bob"].volume - 1.75).abs() < 1e-6
        ));
        // Router must not subscribe to bob before ack.
        assert!(!coord.router().split_identities.contains("bob"));

        // Lower ack (1 < 2) must not trigger SubscribeDirect.
        let partial_ack = coord.handle_event(
            AudioMixEvent::PreferencesAcked {
                applied_revision: 1,
            },
            250,
        );
        assert!(partial_ack.is_empty());

        // Matching ack (2) emits exactly one SubscribeDirect and NO ApplyLocalGain yet.
        let ack_actions = coord.handle_event(
            AudioMixEvent::PreferencesAcked {
                applied_revision: 2,
            },
            300,
        );
        assert_eq!(
            ack_actions,
            vec![AudioMixAction::SubscribeDirect {
                identity: "bob".to_string()
            }]
        );
        assert!(coord.router().split_identities.contains("bob"));

        // ApplyLocalGain is emitted ONLY after DirectTrackSubscribed, seeded from prior volume.
        let sub_actions = coord.handle_event(
            AudioMixEvent::DirectTrackSubscribed {
                identity: "bob".to_string(),
            },
            350,
        );
        assert_eq!(
            sub_actions,
            vec![AudioMixAction::ApplyLocalGain {
                identity: "bob".to_string(),
                gain: 1.75
            }]
        );
    }

    #[test]
    fn split_out_muted_speaker_seeds_zero_gain_and_timeout_is_isolated() {
        let mut coord = AudioMixCoordinator::new("alice");
        coord.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(mixed_token_config("alice"), false),
            },
            0,
        );
        coord.handle_event(AudioMixEvent::MixerPresence { present: true }, 10);
        coord.handle_event(AudioMixEvent::MixTrackSubscribed, 20);
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            30,
        );
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "carol".to_string(),
            },
            35,
        );

        coord.handle_event(
            AudioMixEvent::SetSpeakerVolume {
                identity: "bob".to_string(),
                volume: 2.0,
            },
            50,
        );
        coord.handle_event(
            AudioMixEvent::SetSpeakerMuted {
                identity: "bob".to_string(),
                muted: true,
            },
            60,
        );
        let req = coord.handle_event(
            AudioMixEvent::RequestSplit {
                identity: "bob".to_string(),
            },
            1_000,
        );
        assert_eq!(req.len(), 1);
        assert!(matches!(req[0], AudioMixAction::PushPreferences { .. }));

        // Before deadline: no action.
        assert!(coord
            .handle_event(AudioMixEvent::Tick, 1_000 + AUDIO_MIX_ACK_TIMEOUT_MS - 1)
            .is_empty());

        // At deadline: ONLY bob subscribes direct; NO room-wide FallbackToDirect!
        let timeout_actions =
            coord.handle_event(AudioMixEvent::Tick, 1_000 + AUDIO_MIX_ACK_TIMEOUT_MS);
        assert_eq!(
            timeout_actions,
            vec![AudioMixAction::SubscribeDirect {
                identity: "bob".to_string()
            }]
        );
        assert_eq!(coord.effective_mode(), DownlinkAudioMode::Mixed);
        assert_eq!(coord.ack_timeout_count(), 1);
        assert!(!coord.router().split_identities.contains("carol"));

        // Muted speaker receives gain == 0.0 once DirectTrackSubscribed arrives.
        let sub_actions = coord.handle_event(
            AudioMixEvent::DirectTrackSubscribed {
                identity: "bob".to_string(),
            },
            2_600,
        );
        assert_eq!(
            sub_actions,
            vec![AudioMixAction::ApplyLocalGain {
                identity: "bob".to_string(),
                gain: 0.0
            }]
        );
    }

    #[test]
    fn refold_emits_unsubscribe_direct_strictly_before_push_preferences() {
        let mut coord = AudioMixCoordinator::new("alice");
        coord.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(mixed_token_config("alice"), false),
            },
            0,
        );
        coord.handle_event(AudioMixEvent::MixTrackSubscribed, 10);
        coord.handle_event(
            AudioMixEvent::RequestSplit {
                identity: "bob".to_string(),
            },
            20,
        );
        coord.handle_event(
            AudioMixEvent::PreferencesAcked {
                applied_revision: 1,
            },
            30,
        );
        coord.handle_event(
            AudioMixEvent::DirectTrackSubscribed {
                identity: "bob".to_string(),
            },
            40,
        );

        let refold = coord.handle_event(
            AudioMixEvent::RequestRefold {
                identity: "bob".to_string(),
            },
            50,
        );
        assert_eq!(refold.len(), 2);
        assert_eq!(
            refold[0],
            AudioMixAction::UnsubscribeDirect {
                identity: "bob".to_string()
            }
        );
        assert!(matches!(
            &refold[1],
            AudioMixAction::PushPreferences { revision: 2, mode: DownlinkAudioMode::Mixed, speakers }
                if !speakers["bob"].split
        ));
    }

    #[test]
    fn revision_monotonicity_cumulative_acks_stale_acks_and_duplicate_noops() {
        let mut coord = AudioMixCoordinator::new("alice");
        coord.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(mixed_token_config("alice"), false),
            },
            0,
        );
        coord.handle_event(AudioMixEvent::MixTrackSubscribed, 10);

        // RequestRefold on non-split speaker is a no-op.
        assert!(coord
            .handle_event(
                AudioMixEvent::RequestRefold {
                    identity: "bob".to_string()
                },
                20
            )
            .is_empty());

        // Split bob (rev 1) and carol (rev 2) concurrently.
        let a1 = coord.handle_event(
            AudioMixEvent::RequestSplit {
                identity: "bob".to_string(),
            },
            30,
        );
        let r1 = match &a1[0] {
            AudioMixAction::PushPreferences { revision, .. } => *revision,
            other => panic!("expected PushPreferences, got {other:?}"),
        };
        // Duplicate RequestSplit while SplitPending is a no-op.
        assert!(coord
            .handle_event(
                AudioMixEvent::RequestSplit {
                    identity: "bob".to_string()
                },
                35
            )
            .is_empty());

        let a2 = coord.handle_event(
            AudioMixEvent::RequestSplit {
                identity: "carol".to_string(),
            },
            40,
        );
        let r2 = match &a2[0] {
            AudioMixAction::PushPreferences { revision, .. } => *revision,
            other => panic!("expected PushPreferences, got {other:?}"),
        };
        assert!(r2 > r1);

        // Cumulative ack r2 satisfies both bob and carol.
        let ack = coord.handle_event(
            AudioMixEvent::PreferencesAcked {
                applied_revision: r2,
            },
            50,
        );
        assert_eq!(
            ack,
            vec![
                AudioMixAction::SubscribeDirect {
                    identity: "bob".to_string()
                },
                AudioMixAction::SubscribeDirect {
                    identity: "carol".to_string()
                },
            ]
        );
        assert_eq!(coord.status().pending_revision, None);
        assert_eq!(coord.status().applied_revision, r2);

        // Duplicate RequestSplit on already-Split speaker is a no-op.
        assert!(coord
            .handle_event(
                AudioMixEvent::RequestSplit {
                    identity: "bob".to_string()
                },
                60
            )
            .is_empty());

        // Stale/lower ack is ignored.
        assert!(coord
            .handle_event(
                AudioMixEvent::PreferencesAcked {
                    applied_revision: r1
                },
                70
            )
            .is_empty());
        assert_eq!(coord.status().applied_revision, r2);

        // Refold bob allocates revision > r2; duplicate refold is a no-op.
        let refold = coord.handle_event(
            AudioMixEvent::RequestRefold {
                identity: "bob".to_string(),
            },
            80,
        );
        let r3 = match &refold[1] {
            AudioMixAction::PushPreferences { revision, .. } => *revision,
            other => panic!("expected PushPreferences, got {other:?}"),
        };
        assert!(r3 > r2);
        assert!(coord
            .handle_event(
                AudioMixEvent::RequestRefold {
                    identity: "bob".to_string()
                },
                90
            )
            .is_empty());
    }

    #[test]
    fn fallback_direct_e2ee_mixer_lost_grace_timeout_and_stable_return() {
        // 1. Configure with mode == Direct emits fallback batch.
        let mut c_direct = AudioMixCoordinator::new("alice");
        c_direct.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            0,
        );
        let actions = c_direct.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(
                    direct_token_config("alice", AudioMixReason::ClientOverride),
                    false,
                ),
            },
            10,
        );
        assert_eq!(
            actions,
            vec![
                AudioMixAction::FallbackToDirect {
                    reason: AudioMixReason::ClientOverride
                },
                AudioMixAction::SubscribeDirect {
                    identity: "bob".to_string()
                },
                AudioMixAction::UnsubscribeMix,
            ]
        );

        // 2. E2EE active always locks Direct for the entire session.
        let mut c_e2ee = AudioMixCoordinator::new("alice");
        c_e2ee.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            0,
        );
        let e2ee_actions = c_e2ee.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(mixed_token_config("alice"), true),
            },
            10,
        );
        assert_eq!(
            e2ee_actions,
            vec![
                AudioMixAction::FallbackToDirect {
                    reason: AudioMixReason::E2ee
                },
                AudioMixAction::SubscribeDirect {
                    identity: "bob".to_string()
                },
                AudioMixAction::UnsubscribeMix,
            ]
        );
        c_e2ee.handle_event(AudioMixEvent::MixerPresence { present: true }, 20);
        c_e2ee.handle_event(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            20,
        );
        assert!(c_e2ee
            .handle_event(AudioMixEvent::Tick, 20 + AUDIO_MIX_RETURN_STABLE_MS + 5_000)
            .is_empty());
        assert!(c_e2ee
            .handle_event(
                AudioMixEvent::SetMode {
                    mode: DownlinkAudioMode::Mixed
                },
                30_000
            )
            .is_empty());
        assert_eq!(c_e2ee.effective_mode(), DownlinkAudioMode::Direct);
        assert_eq!(c_e2ee.status().reason, AudioMixReason::E2ee);

        // 3. Missing mix track after AUDIO_MIX_GRACE_MS falls back to Direct.
        let mut c_grace = AudioMixCoordinator::new("alice");
        c_grace.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            0,
        );
        c_grace.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(mixed_token_config("alice"), false),
            },
            100,
        );
        assert!(c_grace
            .handle_event(AudioMixEvent::Tick, 100 + AUDIO_MIX_GRACE_MS - 1)
            .is_empty());
        let grace_actions = c_grace.handle_event(AudioMixEvent::Tick, 100 + AUDIO_MIX_GRACE_MS);
        assert_eq!(
            grace_actions,
            vec![
                AudioMixAction::FallbackToDirect {
                    reason: AudioMixReason::MixerUnavailable
                },
                AudioMixAction::SubscribeDirect {
                    identity: "bob".to_string()
                },
                AudioMixAction::UnsubscribeMix,
            ]
        );

        // 4. Mixer lost falls back (without re-subscribing already-split speaker),
        // flapping resets return timer, and stable presence >= AUDIO_MIX_RETURN_STABLE_MS
        // subscribes mix BEFORE dropping non-split raw tracks.
        let mut coord = AudioMixCoordinator::new("alice");
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            0,
        );
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "carol".to_string(),
            },
            0,
        );
        coord.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(mixed_token_config("alice"), false),
            },
            10,
        );
        coord.handle_event(AudioMixEvent::MixerPresence { present: true }, 20);
        coord.handle_event(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            25,
        );
        coord.handle_event(AudioMixEvent::MixTrackSubscribed, 30);

        // Split bob before mixer drops.
        coord.handle_event(
            AudioMixEvent::RequestSplit {
                identity: "bob".to_string(),
            },
            40,
        );
        coord.handle_event(
            AudioMixEvent::PreferencesAcked {
                applied_revision: 1,
            },
            50,
        );
        coord.handle_event(
            AudioMixEvent::DirectTrackSubscribed {
                identity: "bob".to_string(),
            },
            60,
        );

        // Mixer drops -> bob stays direct (no duplicate SubscribeDirect), carol subscribes direct.
        let lost = coord.handle_event(AudioMixEvent::MixerPresence { present: false }, 1_000);
        assert_eq!(
            lost,
            vec![
                AudioMixAction::FallbackToDirect {
                    reason: AudioMixReason::MixerUnavailable
                },
                AudioMixAction::SubscribeDirect {
                    identity: "carol".to_string()
                },
                AudioMixAction::UnsubscribeMix,
            ]
        );
        assert_eq!(coord.effective_mode(), DownlinkAudioMode::Direct);

        // Flapping mixer does not return early.
        coord.handle_event(AudioMixEvent::MixerPresence { present: true }, 2_000);
        coord.handle_event(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix_2".to_string(),
            },
            2_000,
        );
        assert!(coord.handle_event(AudioMixEvent::Tick, 11_000).is_empty());
        // Flap down at 11_500 resets the timer.
        coord.handle_event(AudioMixEvent::MixerPresence { present: false }, 11_500);
        coord.handle_event(AudioMixEvent::MixerPresence { present: true }, 12_000);
        coord.handle_event(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix_3".to_string(),
            },
            12_000,
        );
        assert!(coord
            .handle_event(AudioMixEvent::Tick, 12_000 + AUDIO_MIX_RETURN_STABLE_MS - 1)
            .is_empty());

        // Stable at 12_000 + 10_000 -> SubscribeMix first, NO UnsubscribeDirect yet.
        let sub_mix = coord.handle_event(AudioMixEvent::Tick, 12_000 + AUDIO_MIX_RETURN_STABLE_MS);
        assert_eq!(sub_mix, vec![AudioMixAction::SubscribeMix]);
        assert_eq!(coord.effective_mode(), DownlinkAudioMode::Direct);

        // Once MixTrackSubscribed arrives -> ReturnToMixed + UnsubscribeDirect for carol only (bob stays split).
        let returned = coord.handle_event(AudioMixEvent::MixTrackSubscribed, 22_100);
        assert_eq!(
            returned,
            vec![
                AudioMixAction::ReturnToMixed,
                AudioMixAction::UnsubscribeDirect {
                    identity: "carol".to_string()
                },
            ]
        );
        assert_eq!(coord.effective_mode(), DownlinkAudioMode::Mixed);
        assert!(coord.router().split_identities.contains("bob"));
    }

    #[test]
    fn live_hot_switch_mixed_to_direct_and_direct_to_mixed_preserving_splits() {
        let mut coord = AudioMixCoordinator::new("alice");
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            0,
        );
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "carol".to_string(),
            },
            0,
        );
        coord.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(mixed_token_config("alice"), false),
            },
            10,
        );
        coord.handle_event(AudioMixEvent::MixerPresence { present: true }, 20);
        coord.handle_event(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix".to_string(),
            },
            20,
        );
        coord.handle_event(AudioMixEvent::MixTrackSubscribed, 25);

        // Set volume for carol (unsplit) and split bob.
        coord.handle_event(
            AudioMixEvent::SetSpeakerVolume {
                identity: "carol".to_string(),
                volume: 0.6,
            },
            30,
        );
        coord.handle_event(
            AudioMixEvent::RequestSplit {
                identity: "bob".to_string(),
            },
            40,
        );
        coord.handle_event(
            AudioMixEvent::PreferencesAcked {
                applied_revision: 2,
            },
            50,
        );
        coord.handle_event(
            AudioMixEvent::DirectTrackSubscribed {
                identity: "bob".to_string(),
            },
            60,
        );

        // Live Mixed -> Direct: one batch with UnsubscribeMix, SubscribeDirect + ApplyLocalGain
        // for carol only (bob already direct), and PushPreferences { mode: Direct }.
        let to_direct = coord.handle_event(
            AudioMixEvent::SetMode {
                mode: DownlinkAudioMode::Direct,
            },
            100,
        );
        assert_eq!(to_direct.len(), 4);
        assert_eq!(to_direct[0], AudioMixAction::UnsubscribeMix);
        assert_eq!(
            to_direct[1],
            AudioMixAction::SubscribeDirect {
                identity: "carol".to_string()
            }
        );
        assert_eq!(
            to_direct[2],
            AudioMixAction::ApplyLocalGain {
                identity: "carol".to_string(),
                gain: 0.6
            }
        );
        assert!(matches!(
            &to_direct[3],
            AudioMixAction::PushPreferences { revision: 3, mode: DownlinkAudioMode::Direct, speakers }
                if speakers["bob"].split && (speakers["carol"].volume - 0.6).abs() < 1e-6
        ));
        assert_eq!(coord.effective_mode(), DownlinkAudioMode::Direct);
        assert_eq!(coord.status().reason, AudioMixReason::ClientOverride);

        // Live Direct -> Mixed: pushes mode: Mixed preserving bob split; waits for BOTH
        // PreferencesAcked AND MixTrackSubscribed before unsubscribing carol.
        let to_mixed = coord.handle_event(
            AudioMixEvent::SetMode {
                mode: DownlinkAudioMode::Mixed,
            },
            200,
        );
        assert!(matches!(
            &to_mixed[0],
            AudioMixAction::PushPreferences { revision: 4, mode: DownlinkAudioMode::Mixed, speakers }
                if speakers["bob"].split
        ));
        assert!(to_mixed
            .iter()
            .all(|a| !matches!(a, AudioMixAction::UnsubscribeDirect { .. })));
        assert_eq!(coord.effective_mode(), DownlinkAudioMode::Direct);

        // Ack alone does NOT unsubscribe direct tracks yet.
        assert!(coord
            .handle_event(
                AudioMixEvent::PreferencesAcked {
                    applied_revision: 4
                },
                250
            )
            .is_empty());
        assert_eq!(coord.effective_mode(), DownlinkAudioMode::Direct);

        // MixTrackSubscribed completes transition: unsubscribes carol only; bob stays split.
        let complete = coord.handle_event(AudioMixEvent::MixTrackSubscribed, 300);
        assert_eq!(
            complete,
            vec![
                AudioMixAction::ReturnToMixed,
                AudioMixAction::UnsubscribeDirect {
                    identity: "carol".to_string()
                },
            ]
        );
        assert_eq!(coord.effective_mode(), DownlinkAudioMode::Mixed);
        assert!(coord.router().split_identities.contains("bob"));
        assert!(!coord.router().split_identities.contains("carol"));
    }

    #[test]
    fn live_direct_to_mixed_grace_timeout_stays_cleanly_in_direct() {
        let mut coord = AudioMixCoordinator::new("alice");
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            0,
        );
        coord.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(
                    direct_token_config("alice", AudioMixReason::ClientOverride),
                    false,
                ),
            },
            10,
        );

        let start = coord.handle_event(
            AudioMixEvent::SetMode {
                mode: DownlinkAudioMode::Mixed,
            },
            1_000,
        );
        assert_eq!(start.len(), 1);
        assert!(matches!(
            &start[0],
            AudioMixAction::PushPreferences {
                revision: 1,
                mode: DownlinkAudioMode::Mixed,
                ..
            }
        ));

        // Ack arrives, but MixTrackSubscribed never does within AUDIO_MIX_GRACE_MS.
        assert!(coord
            .handle_event(
                AudioMixEvent::PreferencesAcked {
                    applied_revision: 1
                },
                1_200
            )
            .is_empty());

        let timeout = coord.handle_event(AudioMixEvent::Tick, 1_000 + AUDIO_MIX_GRACE_MS);
        assert!(
            timeout
                .iter()
                .all(|a| !matches!(a, AudioMixAction::UnsubscribeDirect { .. })),
            "timeout must never drop direct audio"
        );
        assert_eq!(coord.effective_mode(), DownlinkAudioMode::Direct);
        assert_eq!(coord.status().reason, AudioMixReason::MixerUnavailable);
    }

    #[test]
    fn persisted_split_hydration_at_configure_and_on_late_remote_participant_join() {
        let mut initial = BTreeMap::new();
        initial.insert(
            "bob".to_string(),
            SpeakerMixPreference {
                volume: 1.4,
                muted: false,
                split: true,
            },
        );
        initial.insert(
            "dave".to_string(),
            SpeakerMixPreference {
                volume: 0.8,
                muted: false,
                split: true,
            },
        );

        let mut coord = AudioMixCoordinator::new("alice");
        // bob is already in the room before Configure; dave will join later.
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            0,
        );
        let cfg_actions = coord.handle_event(
            AudioMixEvent::Configure {
                config: AudioMixSessionConfig {
                    token_config: mixed_token_config("alice"),
                    e2ee_active: false,
                    has_e2ee_key: false,
                    own_identity: Some("alice".to_string()),
                    server_audio_mix_supported: Some(true),
                    speakers: initial,
                },
            },
            100,
        );
        // Syncs persisted speakers immediately on join without premature SubscribeDirect.
        assert_eq!(cfg_actions.len(), 1);
        assert!(matches!(
            &cfg_actions[0],
            AudioMixAction::PushPreferences { revision: 1, mode: DownlinkAudioMode::Mixed, speakers }
                if speakers["bob"].split && speakers["dave"].split
        ));
        assert!(!coord.router().split_identities.contains("bob"));
        assert!(!coord.router().split_identities.contains("dave"));

        // Ack 1 subscribes bob (present in room), NOT absent dave.
        let ack1 = coord.handle_event(
            AudioMixEvent::PreferencesAcked {
                applied_revision: 1,
            },
            200,
        );
        assert_eq!(
            ack1,
            vec![AudioMixAction::SubscribeDirect {
                identity: "bob".to_string()
            }]
        );
        let bob_gain = coord.handle_event(
            AudioMixEvent::DirectTrackSubscribed {
                identity: "bob".to_string(),
            },
            250,
        );
        assert_eq!(
            bob_gain,
            vec![AudioMixAction::ApplyLocalGain {
                identity: "bob".to_string(),
                gain: 1.4
            }]
        );

        // Late join by persisted-split speaker dave runs anti-double-audio handshake.
        let dave_join = coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "dave".to_string(),
            },
            500,
        );
        assert_eq!(dave_join.len(), 1);
        assert!(matches!(
            &dave_join[0],
            AudioMixAction::PushPreferences { revision: 2, mode: DownlinkAudioMode::Mixed, speakers }
                if speakers["dave"].split
        ));
        assert!(!coord.router().split_identities.contains("dave"));

        let ack2 = coord.handle_event(
            AudioMixEvent::PreferencesAcked {
                applied_revision: 2,
            },
            600,
        );
        assert_eq!(
            ack2,
            vec![AudioMixAction::SubscribeDirect {
                identity: "dave".to_string()
            }]
        );
        let dave_gain = coord.handle_event(
            AudioMixEvent::DirectTrackSubscribed {
                identity: "dave".to_string(),
            },
            650,
        );
        assert_eq!(
            dave_gain,
            vec![AudioMixAction::ApplyLocalGain {
                identity: "dave".to_string(),
                gain: 0.8
            }]
        );
    }

    #[test]
    fn hydrate_speaker_preferences_event_after_configure_splits_present_speaker() {
        let mut coord = AudioMixCoordinator::new("alice");
        coord.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(mixed_token_config("alice"), false),
            },
            0,
        );
        coord.handle_event(AudioMixEvent::MixTrackSubscribed, 10);
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            20,
        );

        let mut hydrated = BTreeMap::new();
        hydrated.insert(
            "bob".to_string(),
            SpeakerMixPreference {
                volume: 1.25,
                muted: false,
                split: true,
            },
        );
        let actions = coord.handle_event(
            AudioMixEvent::HydrateSpeakerPreferences { speakers: hydrated },
            30,
        );
        assert_eq!(actions.len(), 1);
        assert!(matches!(
            &actions[0],
            AudioMixAction::PushPreferences { revision: 1, .. }
        ));
        let ack = coord.handle_event(
            AudioMixEvent::PreferencesAcked {
                applied_revision: 1,
            },
            40,
        );
        assert_eq!(
            ack,
            vec![AudioMixAction::SubscribeDirect {
                identity: "bob".to_string()
            }]
        );
    }

    #[test]
    fn live_hot_switch_mixed_to_direct_track_unsubscribed_then_back_to_mixed_resubscribes_mix() {
        let mut coord = AudioMixCoordinator::new("alice");
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            0,
        );
        coord.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(mixed_token_config("alice"), false),
            },
            10,
        );
        coord.handle_event(AudioMixEvent::MixerPresence { present: true }, 20);
        coord.handle_event(
            AudioMixEvent::MixTrackPublished {
                sid: "TR_mix_1".to_string(),
            },
            25,
        );
        coord.handle_event(AudioMixEvent::MixTrackSubscribed, 30);

        // Switch Mixed -> Direct emits UnsubscribeMix + SubscribeDirect + ApplyLocalGain + PushPreferences.
        let to_direct = coord.handle_event(
            AudioMixEvent::SetMode {
                mode: DownlinkAudioMode::Direct,
            },
            100,
        );
        assert_eq!(to_direct[0], AudioMixAction::UnsubscribeMix);

        // SFU emits TrackUnsubscribed (local unsubscribe), while mixer has NOT unpublished the track.
        assert!(coord
            .handle_event(
                AudioMixEvent::MixTrackUnsubscribed {
                    sid: Some("TR_mix_1".to_string())
                },
                110
            )
            .is_empty());

        // Switching promptly back to Mixed (with no new TrackPublished) MUST emit both
        // PushPreferences { mode: Mixed } AND SubscribeMix because `mix_track_sid` was preserved.
        let back_to_mixed = coord.handle_event(
            AudioMixEvent::SetMode {
                mode: DownlinkAudioMode::Mixed,
            },
            150,
        );
        assert_eq!(back_to_mixed.len(), 2);
        let rev = match &back_to_mixed[0] {
            AudioMixAction::PushPreferences {
                revision,
                mode: DownlinkAudioMode::Mixed,
                ..
            } => *revision,
            other => panic!("expected PushPreferences(Mixed), got {other:?}"),
        };
        assert_eq!(back_to_mixed[1], AudioMixAction::SubscribeMix);

        // Once both ack and MixTrackSubscribed arrive, bob is unsubscribed cleanly.
        assert!(coord
            .handle_event(
                AudioMixEvent::PreferencesAcked {
                    applied_revision: rev
                },
                200
            )
            .is_empty());
        let done = coord.handle_event(AudioMixEvent::MixTrackSubscribed, 220);
        assert_eq!(
            done,
            vec![
                AudioMixAction::ReturnToMixed,
                AudioMixAction::UnsubscribeDirect {
                    identity: "bob".to_string()
                },
            ]
        );
        assert_eq!(coord.effective_mode(), DownlinkAudioMode::Mixed);

        // By contrast, remote TrackUnpublished DOES clear `mix_track_sid`, so switching to Direct
        // after unpublish and back to Mixed waits for a new MixTrackPublished before SubscribeMix.
        coord.handle_event(
            AudioMixEvent::SetMode {
                mode: DownlinkAudioMode::Direct,
            },
            300,
        );
        coord.handle_event(
            AudioMixEvent::MixTrackUnpublished {
                sid: Some("TR_mix_1".to_string()),
            },
            310,
        );
        let without_pub = coord.handle_event(
            AudioMixEvent::SetMode {
                mode: DownlinkAudioMode::Mixed,
            },
            350,
        );
        assert_eq!(without_pub.len(), 1);
        assert!(matches!(
            without_pub[0],
            AudioMixAction::PushPreferences {
                mode: DownlinkAudioMode::Mixed,
                ..
            }
        ));
    }

    #[test]
    fn stale_mix_track_sid_unsubscribe_and_unpublish_ignored_after_replacement() {
        // Verify JSON backward compatibility when `sid` is omitted or present.
        let legacy_unsub: AudioMixEvent =
            serde_json::from_str(r#"{"type":"mix_track_unsubscribed"}"#).expect("legacy unsub");
        assert_eq!(
            legacy_unsub,
            AudioMixEvent::MixTrackUnsubscribed { sid: None }
        );
        let legacy_unpub: AudioMixEvent =
            serde_json::from_str(r#"{"type":"mix_track_unpublished"}"#).expect("legacy unpub");
        assert_eq!(
            legacy_unpub,
            AudioMixEvent::MixTrackUnpublished { sid: None }
        );

        let mut coord = AudioMixCoordinator::new("alice");
        coord.handle_event(
            AudioMixEvent::RemoteParticipantJoined {
                identity: "bob".to_string(),
            },
            0,
        );
        coord.handle_event(
            AudioMixEvent::Configure {
                config: session_cfg(mixed_token_config("alice"), false),
            },
            10,
        );
        coord.handle_event(AudioMixEvent::MixerPresence { present: true }, 20);
        assert_eq!(
            coord.handle_event(
                AudioMixEvent::MixTrackPublished {
                    sid: "TR_mix_1".to_string(),
                },
                25,
            ),
            vec![AudioMixAction::SubscribeMix]
        );
        coord.handle_event(AudioMixEvent::MixTrackSubscribed, 30);

        // Mixer replaces track with TR_mix_2 -> resets mix_track_subscribed and re-subscribes.
        assert_eq!(
            coord.handle_event(
                AudioMixEvent::MixTrackPublished {
                    sid: "TR_mix_2".to_string(),
                },
                100,
            ),
            vec![AudioMixAction::SubscribeMix]
        );
        coord.handle_event(AudioMixEvent::MixTrackSubscribed, 110);

        // Delayed unsubscribe/unpublish for stale TR_mix_1 must be ignored completely.
        assert!(coord
            .handle_event(
                AudioMixEvent::MixTrackUnsubscribed {
                    sid: Some("TR_mix_1".to_string()),
                },
                120,
            )
            .is_empty());
        assert!(coord
            .handle_event(
                AudioMixEvent::MixTrackUnpublished {
                    sid: Some("TR_mix_1".to_string()),
                },
                130,
            )
            .is_empty());

        // Advancing well past AUDIO_MIX_GRACE_MS must NOT fall back to Direct because
        // TR_mix_2 is still healthy and subscribed.
        assert!(coord
            .handle_event(AudioMixEvent::Tick, 130 + AUDIO_MIX_GRACE_MS + 1_000)
            .is_empty());
        assert_eq!(coord.effective_mode(), DownlinkAudioMode::Mixed);
    }
}
