//! Pure, offline-testable room-worker state machine for same-room
//! `mixed` + `direct` coexistence, live in-room mode transitions, remote input
//! track filtering, bounded 3-frame jitter queues, and zero-idle teardown.
//!
//! Both the `--features livekit` room worker and offline unit tests drive this
//! state machine identically, keeping all lifecycle, permission, and revision
//! ack invariants verifiable without LiveKit or network dependencies.

use std::collections::{BTreeMap, BTreeSet};

use crate::control::{AudioMixMode, AudioMixSpeakerPreference, MixerRoomAssignment};
use crate::dsp::validate_and_clamp_gain;
use crate::graph::{MixerRoom, SpeakerMixConfig, TickResult};
use crate::permissions::{
    build_listener_permissions, deny_all_permissions, TrackSubscriptionPermissionSet,
};
use crate::{is_mixer_identity, mix_track_name, INTERLEAVED_SAMPLES, MIX_TRACK_PREFIX};

/// Maximum queued 20 ms frames per speaker (`3 * 20 ms = 60 ms`). Overflow drops
/// the oldest frame so latency stays bounded.
pub const MAX_JITTER_QUEUE_FRAMES: usize = 3;

/// Media kind of a remote LiveKit track publication.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RemoteTrackKind {
    Audio,
    Video,
}

/// Source classification of a remote LiveKit track publication.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RemoteTrackSource {
    Unknown,
    Camera,
    Microphone,
    Screenshare,
    ScreenshareAudio,
}

/// Visibility / participant class for remote track filtering.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ParticipantVisibility {
    /// Standard, visible human participant.
    Human,
    /// Hidden participant or non-human service participant (Ingress/Egress/Agent/etc.).
    HiddenOrService,
}

/// Decides whether `mumbo-mixer` should subscribe to a remote track publication.
///
/// Order of checks (strictly excluding `mumbo-mixer` and hidden/service
/// participants **before** matching `TrackSource::Microphone`):
/// 1. Must not be `mumbo-mixer` (case-insensitive, trimmed).
/// 2. Must be a visible human participant (`ParticipantVisibility::Human`).
/// 3. Track name must not carry the `mumbo-mix:` prefix.
/// 4. Kind must be `RemoteTrackKind::Audio` and source must be
///    `RemoteTrackSource::Microphone`.
///
/// Intentionally subscribes to **all** human microphone tracks in an assigned
/// room, including participants whose listener mode is `"direct"`, so remaining
/// `"mixed"` listeners keep hearing `"direct"` participants speak.
pub fn should_subscribe_remote_track(
    participant_identity: &str,
    visibility: ParticipantVisibility,
    track_name: &str,
    kind: RemoteTrackKind,
    source: RemoteTrackSource,
) -> bool {
    if participant_identity.trim().is_empty() || is_mixer_identity(participant_identity) {
        return false;
    }
    if visibility != ParticipantVisibility::Human {
        return false;
    }
    if track_name.starts_with(MIX_TRACK_PREFIX) {
        return false;
    }
    kind == RemoteTrackKind::Audio && source == RemoteTrackSource::Microphone
}

/// Fixed-capacity 3-frame (`60 ms`) per-speaker jitter ring buffer.
///
/// Zero heap allocations on push/pop; drops the oldest frame on overflow.
pub struct SpeakerJitterQueue {
    frames: Box<[[f32; INTERLEAVED_SAMPLES]; MAX_JITTER_QUEUE_FRAMES]>,
    head: usize,
    len: usize,
    dropped_frames: u64,
}

impl Default for SpeakerJitterQueue {
    fn default() -> Self {
        Self::new()
    }
}

impl SpeakerJitterQueue {
    /// Creates an empty 3-frame jitter queue.
    pub fn new() -> Self {
        Self {
            frames: Box::new([[0.0; INTERLEAVED_SAMPLES]; MAX_JITTER_QUEUE_FRAMES]),
            head: 0,
            len: 0,
            dropped_frames: 0,
        }
    }

    /// Pushes one stereo 20 ms frame, dropping the oldest frame if full.
    /// Returns `true` if an older frame was dropped on overflow.
    pub fn push(&mut self, frame: &[f32; INTERLEAVED_SAMPLES]) -> bool {
        let mut dropped = false;
        if self.len == MAX_JITTER_QUEUE_FRAMES {
            self.head = (self.head + 1) % MAX_JITTER_QUEUE_FRAMES;
            self.len -= 1;
            self.dropped_frames += 1;
            dropped = true;
        }
        let tail = (self.head + self.len) % MAX_JITTER_QUEUE_FRAMES;
        self.frames[tail].copy_from_slice(frame);
        self.len += 1;
        dropped
    }

    /// Pops the oldest queued frame into `out`, returning `true` when a frame
    /// was available.
    pub fn pop_into(&mut self, out: &mut [f32; INTERLEAVED_SAMPLES]) -> bool {
        if self.len == 0 {
            return false;
        }
        out.copy_from_slice(&self.frames[self.head]);
        self.head = (self.head + 1) % MAX_JITTER_QUEUE_FRAMES;
        self.len -= 1;
        true
    }

    /// Returns the number of currently queued frames (`0..=3`).
    pub fn len(&self) -> usize {
        self.len
    }

    /// Reports whether no frames are currently queued.
    pub fn is_empty(&self) -> bool {
        self.len == 0
    }

    /// Total frames dropped due to overflow since creation.
    pub fn dropped_frames(&self) -> u64 {
        self.dropped_frames
    }
}

/// Reason a room worker should leave its LiveKit room.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RoomLeaveReason {
    /// The room is no longer assigned to this worker.
    Unassigned,
    /// The room was reported as E2EE (fail-closed, never mixed).
    E2eeForbidden,
    /// Zero listeners in `"mixed"` mode remain in the room (zero-idle teardown).
    NoMixedListeners,
    /// No human participants remain connected to the room.
    NoHumanParticipants,
}

/// Side-effect command planned by [`RoomSessionState`] for the LiveKit worker
/// runtime to execute in order.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RoomAction {
    /// Publish `mumbo-mix:<listener_identity>` with the room's encoder bitrate.
    PublishMixTrack {
        listener_identity: String,
        track_name: String,
        max_bitrate_bps: u64,
    },
    /// Unpublish an active mix track by its LiveKit track SID.
    UnpublishMixTrack {
        listener_identity: String,
        track_sid: String,
    },
    /// Apply the complete participant-wide track subscription permission set
    /// (`LocalParticipant::set_track_subscription_permissions`).
    UpdatePermissions(TrackSubscriptionPermissionSet),
    /// Acknowledge `applied_revision` to `POST /api/v1/internal/mixer/ack`.
    SendAck {
        listener_identity: String,
        applied_revision: u64,
    },
    /// Leave the room after tearing down all published mix tracks.
    LeaveRoom(RoomLeaveReason),
}

/// Pure room-session coordinator wrapping [`MixerRoom`].
pub struct RoomSessionState {
    engine: MixerRoom,
    published_tracks: BTreeMap<String, String>,
    pending_publish: BTreeSet<String>,
    acked_revisions: BTreeMap<String, u64>,
    left: bool,
}

impl Default for RoomSessionState {
    fn default() -> Self {
        Self::new()
    }
}

impl RoomSessionState {
    /// Creates a fresh room session state.
    pub fn new() -> Self {
        Self {
            engine: MixerRoom::new(),
            published_tracks: BTreeMap::new(),
            pending_publish: BTreeSet::new(),
            acked_revisions: BTreeMap::new(),
            left: false,
        }
    }

    /// Borrow the underlying pure DSP [`MixerRoom`].
    pub fn engine(&self) -> &MixerRoom {
        &self.engine
    }

    /// Mutably borrow the underlying pure DSP [`MixerRoom`].
    pub fn engine_mut(&mut self) -> &mut MixerRoom {
        &mut self.engine
    }

    /// Returns the currently published `listener_identity -> track_sid` map.
    pub fn published_tracks(&self) -> &BTreeMap<String, String> {
        &self.published_tracks
    }

    /// Returns the current permission set matching [`Self::published_tracks`].
    pub fn current_permissions(&self) -> TrackSubscriptionPermissionSet {
        build_listener_permissions(&self.published_tracks)
    }

    /// Reports whether the room has been marked to leave.
    pub fn has_left(&self) -> bool {
        self.left
    }

    /// Registers a remote human microphone speaker in the mix graph.
    /// Does not depend on whether that participant is in `mixed` or `direct` mode.
    pub fn on_speaker_subscribed(&mut self, identity: impl Into<String>) {
        let id = identity.into();
        if !id.trim().is_empty() && !is_mixer_identity(&id) {
            self.engine.add_speaker(id);
        }
    }

    /// Removes a remote speaker when their microphone track unsubscribes or
    /// the participant disconnects.
    pub fn on_speaker_unsubscribed(&mut self, identity: &str) {
        self.engine.remove_speaker(identity);
    }

    /// Handles a remote participant disconnecting from LiveKit: removes them as
    /// a speaker and, if they had a mix track published, unpublishes it and
    /// updates permissions.
    pub fn on_participant_disconnected(&mut self, identity: &str) -> Vec<RoomAction> {
        self.engine.remove_speaker(identity);
        self.engine.remove_listener(identity);
        self.pending_publish.remove(identity);
        let mut actions = Vec::new();
        if let Some(track_sid) = self.published_tracks.remove(identity) {
            actions.push(RoomAction::UnpublishMixTrack {
                listener_identity: identity.to_string(),
                track_sid,
            });
            actions.push(RoomAction::UpdatePermissions(build_listener_permissions(
                &self.published_tracks,
            )));
        }
        actions
    }

    /// Reconciles the room against a newly received [`MixerRoomAssignment`].
    ///
    /// - Fail-closed on E2EE: tears down all mix tracks and emits
    ///   [`RoomAction::LeaveRoom(RoomLeaveReason::E2eeForbidden)`].
    /// - Zero-idle teardown: when zero `mode == "mixed"` listeners remain,
    ///   unpublishes all mix tracks, emits deny-all permissions, acks any
    ///   transitioning `direct` listener revisions, and emits
    ///   [`RoomAction::LeaveRoom(RoomLeaveReason::NoMixedListeners)`].
    /// - Same-room coexistence & live transitions:
    ///   - `mixed -> direct`: removes listener output, unpublishes
    ///     `mumbo-mix:<L>`, removes `L` from permissions, **keeps `L` as a
    ///     speaker** for remaining `mixed` listeners, and acks `L`'s `revision`.
    ///   - `direct -> mixed`: adds `L` to the room graph with `L`'s full
    ///     `speakers` map, publishes `mumbo-mix:<L>`, and waits for publish +
    ///     first mix frame before acking `L`'s `revision`.
    pub fn apply_assignment(&mut self, assignment: &MixerRoomAssignment) -> Vec<RoomAction> {
        if self.left {
            return Vec::new();
        }
        if assignment.is_e2ee() {
            return self.teardown(RoomLeaveReason::E2eeForbidden);
        }

        self.engine
            .set_priority_speakers(assignment.priority_speakers.iter().cloned());

        let max_bitrate_bps = assignment.audio_profile.max_mix_bitrate_bps();

        let mut mixed_listeners = BTreeMap::new();
        let mut direct_listeners = BTreeMap::new();
        for listener in &assignment.listeners {
            if listener.identity.trim().is_empty() || is_mixer_identity(&listener.identity) {
                continue;
            }
            match listener.mode {
                AudioMixMode::Mixed => {
                    mixed_listeners.insert(listener.identity.clone(), listener);
                }
                AudioMixMode::Direct => {
                    direct_listeners.insert(listener.identity.clone(), listener);
                }
            }
        }

        // Zero-idle teardown when no mixed listeners remain.
        if mixed_listeners.is_empty() {
            let mut actions = Vec::new();
            let to_unpublish: Vec<(String, String)> = std::mem::take(&mut self.published_tracks)
                .into_iter()
                .collect();
            let had_tracks = !to_unpublish.is_empty();
            for (listener_identity, track_sid) in to_unpublish {
                actions.push(RoomAction::UnpublishMixTrack {
                    listener_identity,
                    track_sid,
                });
            }
            self.pending_publish.clear();
            let existing_listeners: Vec<String> =
                self.engine.listeners().map(ToOwned::to_owned).collect();
            for listener_id in existing_listeners {
                self.engine.remove_listener(&listener_id);
            }
            if had_tracks {
                actions.push(RoomAction::UpdatePermissions(deny_all_permissions()));
            }
            // Ack any direct listeners whose latest revision has not been acked
            // yet (e.g. the last mixed listener switching mixed -> direct).
            for (identity, listener) in &direct_listeners {
                self.maybe_emit_direct_ack(
                    identity,
                    listener.revision,
                    listener.applied_revision,
                    &mut actions,
                );
            }
            self.left = true;
            actions.push(RoomAction::LeaveRoom(RoomLeaveReason::NoMixedListeners));
            return actions;
        }

        let mut actions = Vec::new();
        let mut permissions_dirty = false;

        // 1. Remove listeners that left or transitioned `mixed -> direct`.
        //    Speakers are intentionally NOT removed here so `direct` listeners
        //    keep feeding remaining `mixed` listeners!
        let current_mixed: Vec<String> = self.engine.listeners().map(ToOwned::to_owned).collect();
        for listener_id in current_mixed {
            if !mixed_listeners.contains_key(&listener_id) {
                self.engine.remove_listener(&listener_id);
                self.pending_publish.remove(&listener_id);
                if let Some(track_sid) = self.published_tracks.remove(&listener_id) {
                    actions.push(RoomAction::UnpublishMixTrack {
                        listener_identity: listener_id.clone(),
                        track_sid,
                    });
                    permissions_dirty = true;
                }
            }
        }
        // Also clear any pending/published tracks not in `mixed_listeners`.
        let stale_published: Vec<String> = self
            .published_tracks
            .keys()
            .filter(|id| !mixed_listeners.contains_key(*id))
            .cloned()
            .collect();
        for listener_id in stale_published {
            if let Some(track_sid) = self.published_tracks.remove(&listener_id) {
                actions.push(RoomAction::UnpublishMixTrack {
                    listener_identity: listener_id,
                    track_sid,
                });
                permissions_dirty = true;
            }
        }
        self.pending_publish
            .retain(|id| mixed_listeners.contains_key(id));

        if permissions_dirty {
            actions.push(RoomAction::UpdatePermissions(build_listener_permissions(
                &self.published_tracks,
            )));
        }

        // 2. Ack revisions for direct listeners (including live `mixed -> direct`).
        for (identity, listener) in &direct_listeners {
            self.maybe_emit_direct_ack(
                identity,
                listener.revision,
                listener.applied_revision,
                &mut actions,
            );
        }

        // 3. Reconcile active `mixed` listeners (including live `direct -> mixed`).
        for (identity, listener) in &mixed_listeners {
            let sanitized_prefs = convert_wire_speakers(&listener.speakers);
            if !self.engine.has_listener(identity) {
                let _ = self.engine.add_listener_with_preferences(
                    identity.clone(),
                    listener.revision,
                    sanitized_prefs,
                );
                // Reset any prior ack tracking if the listener re-entered mixed
                // mode at a higher revision, while honoring already-acked state
                // reported by the server.
                self.acked_revisions
                    .entry(identity.clone())
                    .and_modify(|acked| {
                        if listener.applied_revision > *acked {
                            *acked = listener.applied_revision;
                        }
                    })
                    .or_insert(listener.applied_revision);
            } else {
                let _ = self
                    .engine
                    .set_preferences(identity, listener.revision, sanitized_prefs);
                self.acked_revisions
                    .entry(identity.clone())
                    .and_modify(|acked| {
                        if listener.applied_revision > *acked {
                            *acked = listener.applied_revision;
                        }
                    })
                    .or_insert(listener.applied_revision);
            }

            if !self.published_tracks.contains_key(identity)
                && !self.pending_publish.contains(identity)
            {
                self.pending_publish.insert(identity.clone());
                actions.push(RoomAction::PublishMixTrack {
                    listener_identity: identity.clone(),
                    track_name: mix_track_name(identity),
                    max_bitrate_bps,
                });
            }
        }

        actions
    }

    /// Records completion of publishing `mumbo-mix:<listener_identity>` with
    /// LiveKit track SID `track_sid` and returns the updated permission action
    /// (or an immediate unpublish if the listener left/switched to `direct`
    /// while publish was in flight).
    pub fn on_mix_track_published(
        &mut self,
        listener_identity: &str,
        track_sid: String,
    ) -> Vec<RoomAction> {
        self.pending_publish.remove(listener_identity);
        if self.left || !self.engine.has_listener(listener_identity) {
            return vec![
                RoomAction::UnpublishMixTrack {
                    listener_identity: listener_identity.to_string(),
                    track_sid,
                },
                RoomAction::UpdatePermissions(build_listener_permissions(&self.published_tracks)),
            ];
        }
        self.published_tracks
            .insert(listener_identity.to_string(), track_sid);
        vec![RoomAction::UpdatePermissions(build_listener_permissions(
            &self.published_tracks,
        ))]
    }

    /// Clears in-flight publish tracking if `publish_track` failed so a
    /// subsequent assignment reconciliation can retry cleanly.
    pub fn on_mix_track_publish_failed(&mut self, listener_identity: &str) {
        self.pending_publish.remove(listener_identity);
    }

    /// Updates the track SID map when LiveKit auto-republishes a local track
    /// across a full reconnect (`RoomEvent::LocalTrackRepublished`).
    pub fn on_mix_track_republished(
        &mut self,
        previous_sid: &str,
        new_sid: String,
    ) -> Vec<RoomAction> {
        let mut updated = false;
        for sid in self.published_tracks.values_mut() {
            if sid == previous_sid {
                *sid = new_sid.clone();
                updated = true;
            }
        }
        if updated {
            vec![RoomAction::UpdatePermissions(build_listener_permissions(
                &self.published_tracks,
            ))]
        } else {
            Vec::new()
        }
    }

    /// Runs one 20 ms mix tick on the inner [`MixerRoom`].
    pub fn tick(&mut self) -> TickResult<'_> {
        self.engine.tick()
    }

    /// Collects `SendAck` actions for every active `mixed` listener whose mix
    /// track is published and whose `applied_revision` has advanced beyond the
    /// highest revision already scheduled for acknowledgement.
    pub fn collect_pending_acks(&mut self) -> Vec<RoomAction> {
        if self.left {
            return Vec::new();
        }
        let mut actions = Vec::new();
        let published: Vec<String> = self.published_tracks.keys().cloned().collect();
        for listener_id in published {
            let Some(applied) = self.engine.applied_revision(&listener_id) else {
                continue;
            };
            if applied == 0 {
                continue;
            }
            let last_acked = self.acked_revisions.get(&listener_id).copied().unwrap_or(0);
            if applied > last_acked {
                self.acked_revisions.insert(listener_id.clone(), applied);
                actions.push(RoomAction::SendAck {
                    listener_identity: listener_id,
                    applied_revision: applied,
                });
            }
        }
        actions
    }

    /// Allows retrying an ack if the HTTP `POST /ack` request failed
    /// transiently.
    pub fn on_ack_transient_failure(&mut self, listener_identity: &str, failed_revision: u64) {
        if let Some(slot) = self.acked_revisions.get_mut(listener_identity) {
            if *slot == failed_revision {
                *slot = failed_revision.saturating_sub(1);
            }
        }
    }

    /// Tears down all published mix tracks and marks the room as left (e.g.
    /// when unassigned, E2EE detected, or all human participants left).
    pub fn teardown(&mut self, reason: RoomLeaveReason) -> Vec<RoomAction> {
        if self.left {
            return Vec::new();
        }
        self.left = true;
        let mut actions = Vec::new();
        let to_unpublish: Vec<(String, String)> = std::mem::take(&mut self.published_tracks)
            .into_iter()
            .collect();
        let had_tracks = !to_unpublish.is_empty();
        for (listener_identity, track_sid) in to_unpublish {
            actions.push(RoomAction::UnpublishMixTrack {
                listener_identity,
                track_sid,
            });
        }
        self.pending_publish.clear();
        let listeners: Vec<String> = self.engine.listeners().map(ToOwned::to_owned).collect();
        for listener_id in listeners {
            self.engine.remove_listener(&listener_id);
        }
        if had_tracks {
            actions.push(RoomAction::UpdatePermissions(deny_all_permissions()));
        }
        actions.push(RoomAction::LeaveRoom(reason));
        actions
    }

    fn maybe_emit_direct_ack(
        &mut self,
        identity: &str,
        revision: u64,
        server_applied_revision: u64,
        actions: &mut Vec<RoomAction>,
    ) {
        let last_acked = self
            .acked_revisions
            .get(identity)
            .copied()
            .unwrap_or(0)
            .max(server_applied_revision);
        if revision > last_acked {
            self.acked_revisions.insert(identity.to_string(), revision);
            actions.push(RoomAction::SendAck {
                listener_identity: identity.to_string(),
                applied_revision: revision,
            });
        }
    }
}

fn convert_wire_speakers(
    wire: &BTreeMap<String, AudioMixSpeakerPreference>,
) -> BTreeMap<String, SpeakerMixConfig> {
    let mut out = BTreeMap::new();
    for (speaker, pref) in wire {
        if speaker.trim().is_empty() || is_mixer_identity(speaker) {
            continue;
        }
        let Some(volume) = validate_and_clamp_gain(pref.volume) else {
            continue;
        };
        out.insert(
            speaker.clone(),
            SpeakerMixConfig {
                volume,
                muted: pref.muted,
                split: pref.split,
            },
        );
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::control::{ChannelAudioProfile, MixerListenerAssignment};
    use crate::permissions::ListenerTrackPermission;

    fn assignment(listeners: Vec<MixerListenerAssignment>) -> MixerRoomAssignment {
        MixerRoomAssignment {
            channel_id: "root".to_string(),
            room_name: "mumbo-root".to_string(),
            node_id: "default".to_string(),
            ws_url: "ws://127.0.0.1:7880".to_string(),
            audio_profile: ChannelAudioProfile::Voice,
            max_users: 64,
            priority_speakers: Vec::new(),
            listeners,
            e2ee_enabled: false,
            e2ee_mode: None,
        }
    }

    fn listener(
        id: &str,
        mode: AudioMixMode,
        revision: u64,
        speakers: BTreeMap<String, AudioMixSpeakerPreference>,
    ) -> MixerListenerAssignment {
        MixerListenerAssignment {
            identity: id.to_string(),
            mode,
            revision,
            applied_revision: 0,
            speakers,
        }
    }

    #[test]
    fn subscription_filter_accepts_only_human_microphones_including_direct_listeners() {
        // Human microphones (whether mixed or direct) are subscribed.
        assert!(should_subscribe_remote_track(
            "alice",
            ParticipantVisibility::Human,
            "mic",
            RemoteTrackKind::Audio,
            RemoteTrackSource::Microphone
        ));
        assert!(should_subscribe_remote_track(
            "bob-direct",
            ParticipantVisibility::Human,
            "audio",
            RemoteTrackKind::Audio,
            RemoteTrackSource::Microphone
        ));

        // Reserved mumbo-mixer (case-insensitive) is always rejected BEFORE source check.
        assert!(!should_subscribe_remote_track(
            "mumbo-mixer",
            ParticipantVisibility::Human,
            "mumbo-mix:alice",
            RemoteTrackKind::Audio,
            RemoteTrackSource::Microphone
        ));
        assert!(!should_subscribe_remote_track(
            " MUMBO-MIXER ",
            ParticipantVisibility::Human,
            "mic",
            RemoteTrackKind::Audio,
            RemoteTrackSource::Microphone
        ));

        // Hidden/service participants, mix tracks, screen-share audio, WHIP/Unknown, and video are rejected.
        assert!(!should_subscribe_remote_track(
            "ghost",
            ParticipantVisibility::HiddenOrService,
            "mic",
            RemoteTrackKind::Audio,
            RemoteTrackSource::Microphone
        ));
        assert!(!should_subscribe_remote_track(
            "alice",
            ParticipantVisibility::Human,
            "mumbo-mix:alice",
            RemoteTrackKind::Audio,
            RemoteTrackSource::Microphone
        ));
        assert!(!should_subscribe_remote_track(
            "alice",
            ParticipantVisibility::Human,
            "screen-audio",
            RemoteTrackKind::Audio,
            RemoteTrackSource::ScreenshareAudio
        ));
        assert!(!should_subscribe_remote_track(
            "whip-ingest",
            ParticipantVisibility::Human,
            "ingress",
            RemoteTrackKind::Audio,
            RemoteTrackSource::Unknown
        ));
        assert!(!should_subscribe_remote_track(
            "alice",
            ParticipantVisibility::Human,
            "camera",
            RemoteTrackKind::Video,
            RemoteTrackSource::Camera
        ));
    }

    #[test]
    fn jitter_queue_bounds_to_three_frames_and_drops_oldest() {
        let mut q = SpeakerJitterQueue::new();
        assert!(q.is_empty());
        assert!(!q.push(&[1.0; INTERLEAVED_SAMPLES]));
        assert!(!q.push(&[2.0; INTERLEAVED_SAMPLES]));
        assert!(!q.push(&[3.0; INTERLEAVED_SAMPLES]));
        assert_eq!(q.len(), 3);
        assert_eq!(q.dropped_frames(), 0);

        // Fourth frame overflows and drops frame 1 (oldest).
        assert!(q.push(&[4.0; INTERLEAVED_SAMPLES]));
        assert_eq!(q.len(), 3);
        assert_eq!(q.dropped_frames(), 1);

        let mut out = [0.0; INTERLEAVED_SAMPLES];
        assert!(q.pop_into(&mut out));
        assert_eq!(out[0], 2.0);
        assert!(q.pop_into(&mut out));
        assert_eq!(out[0], 3.0);
        assert!(q.pop_into(&mut out));
        assert_eq!(out[0], 4.0);
        assert!(!q.pop_into(&mut out));
    }

    #[test]
    fn same_room_coexistence_live_mode_switches_and_zero_idle_teardown() {
        let mut state = RoomSessionState::new();

        // All three human participants publish microphones; ALL three are
        // subscribed regardless of mixed/direct mode.
        state.on_speaker_subscribed("A");
        state.on_speaker_subscribed("B");
        state.on_speaker_subscribed("C");

        // Step 1: A=mixed, B=direct, C=mixed.
        let actions = state.apply_assignment(&assignment(vec![
            listener("A", AudioMixMode::Mixed, 1, BTreeMap::new()),
            listener("B", AudioMixMode::Direct, 1, BTreeMap::new()),
            listener("C", AudioMixMode::Mixed, 1, BTreeMap::new()),
        ]));

        // Only A and C get mix tracks; NO mumbo-mix:B track is created.
        assert!(actions.contains(&RoomAction::PublishMixTrack {
            listener_identity: "A".to_string(),
            track_name: "mumbo-mix:A".to_string(),
            max_bitrate_bps: 96_000,
        }));
        assert!(actions.contains(&RoomAction::PublishMixTrack {
            listener_identity: "C".to_string(),
            track_name: "mumbo-mix:C".to_string(),
            max_bitrate_bps: 96_000,
        }));
        assert!(!actions.iter().any(|a| matches!(
            a,
            RoomAction::PublishMixTrack { listener_identity, .. } if listener_identity == "B"
        )));
        assert!(!state.engine().has_listener("B"));

        // Publish finishes for A and C -> permissions contain only A and C.
        let _ = state.on_mix_track_published("A", "TR_A".to_string());
        let perm_actions = state.on_mix_track_published("C", "TR_C".to_string());
        assert_eq!(
            perm_actions,
            vec![RoomAction::UpdatePermissions(
                TrackSubscriptionPermissionSet {
                    all_participants_allowed: false,
                    permissions: vec![
                        ListenerTrackPermission {
                            participant_identity: "A".to_string(),
                            allow_all: false,
                            allowed_track_sids: vec!["TR_A".to_string()],
                        },
                        ListenerTrackPermission {
                            participant_identity: "C".to_string(),
                            allow_all: false,
                            allowed_track_sids: vec!["TR_C".to_string()],
                        },
                    ],
                }
            )]
        );

        // Push audio from A (0.1), B (0.2), C (0.4): B's mic IS mixed into both A and C!
        state
            .engine_mut()
            .push_speaker_frame("A", &[0.1; INTERLEAVED_SAMPLES])
            .unwrap();
        state
            .engine_mut()
            .push_speaker_frame("B", &[0.2; INTERLEAVED_SAMPLES])
            .unwrap();
        state
            .engine_mut()
            .push_speaker_frame("C", &[0.4; INTERLEAVED_SAMPLES])
            .unwrap();
        {
            let out = state.tick();
            // A hears B + C = 0.6.
            assert!((out.get("A").unwrap().samples()[0] - 0.6).abs() < 1e-6);
            // C hears A + B = 0.3.
            assert!((out.get("C").unwrap().samples()[0] - 0.3).abs() < 1e-6);
            // B has no mix output.
            assert!(out.get("B").is_none());
        }
        let acks = state.collect_pending_acks();
        assert!(acks.contains(&RoomAction::SendAck {
            listener_identity: "A".to_string(),
            applied_revision: 1,
        }));
        assert!(acks.contains(&RoomAction::SendAck {
            listener_identity: "C".to_string(),
            applied_revision: 1,
        }));

        // Step 2: Live `mixed -> direct` transition for A (revision 2).
        let to_direct = state.apply_assignment(&assignment(vec![
            listener("A", AudioMixMode::Direct, 2, BTreeMap::new()),
            listener("B", AudioMixMode::Direct, 1, BTreeMap::new()),
            listener("C", AudioMixMode::Mixed, 1, BTreeMap::new()),
        ]));

        // mumbo-mix:A is unpublished, A is removed from permissions, A's revision 2 is acked.
        assert!(to_direct.contains(&RoomAction::UnpublishMixTrack {
            listener_identity: "A".to_string(),
            track_sid: "TR_A".to_string(),
        }));
        assert!(to_direct.contains(&RoomAction::UpdatePermissions(
            TrackSubscriptionPermissionSet {
                all_participants_allowed: false,
                permissions: vec![ListenerTrackPermission {
                    participant_identity: "C".to_string(),
                    allow_all: false,
                    allowed_track_sids: vec!["TR_C".to_string()],
                }],
            }
        )));
        assert!(to_direct.contains(&RoomAction::SendAck {
            listener_identity: "A".to_string(),
            applied_revision: 2,
        }));
        assert!(!state.engine().has_listener("A"));
        // A's mic stays subscribed as a speaker and C STILL hears A!
        assert!(state.engine().has_speaker("A"));

        state
            .engine_mut()
            .push_speaker_frame("A", &[0.15; INTERLEAVED_SAMPLES])
            .unwrap();
        state
            .engine_mut()
            .push_speaker_frame("B", &[0.25; INTERLEAVED_SAMPLES])
            .unwrap();
        {
            let out = state.tick();
            assert!(out.get("A").is_none());
            // C still hears A (0.15) + B (0.25) = 0.40!
            assert!((out.get("C").unwrap().samples()[0] - 0.40).abs() < 1e-6);
        }

        // Step 3: Live `direct -> mixed` transition for A (revision 3) with B split out!
        let mut a_speakers = BTreeMap::new();
        a_speakers.insert(
            "B".to_string(),
            AudioMixSpeakerPreference {
                volume: 1.0,
                muted: false,
                split: true,
            },
        );
        let back_to_mixed = state.apply_assignment(&assignment(vec![
            listener("A", AudioMixMode::Mixed, 3, a_speakers),
            listener("B", AudioMixMode::Direct, 1, BTreeMap::new()),
            listener("C", AudioMixMode::Mixed, 1, BTreeMap::new()),
        ]));
        assert!(back_to_mixed.contains(&RoomAction::PublishMixTrack {
            listener_identity: "A".to_string(),
            track_name: "mumbo-mix:A".to_string(),
            max_bitrate_bps: 96_000,
        }));
        // A is NOT acked before mumbo-mix:A is published & first frame produced!
        assert!(!back_to_mixed.iter().any(|a| matches!(
            a,
            RoomAction::SendAck { listener_identity, .. } if listener_identity == "A"
        )));
        assert!(state.collect_pending_acks().is_empty());

        // Publish finishes for A -> permissions include A again.
        let repub_perms = state.on_mix_track_published("A", "TR_A2".to_string());
        assert_eq!(repub_perms.len(), 1);

        // First mix frame reflects A's preferences immediately (B is split -> ZERO leak of B!).
        state
            .engine_mut()
            .push_speaker_frame("B", &[0.25; INTERLEAVED_SAMPLES])
            .unwrap();
        state
            .engine_mut()
            .push_speaker_frame("C", &[0.35; INTERLEAVED_SAMPLES])
            .unwrap();
        {
            let out = state.tick();
            // A hears only C (0.35), NOT split B!
            assert!((out.get("A").unwrap().samples()[0] - 0.35).abs() < 1e-6);
            assert!((out.get("A").unwrap().samples()[INTERLEAVED_SAMPLES - 1] - 0.35).abs() < 1e-6);
        }
        // Now A's revision 3 IS acked!
        let acks_after_first_frame = state.collect_pending_acks();
        assert_eq!(
            acks_after_first_frame,
            vec![RoomAction::SendAck {
                listener_identity: "A".to_string(),
                applied_revision: 3,
            }]
        );

        // Step 4: C switches live to direct and back to mixed before final teardown.
        let c_to_direct = state.apply_assignment(&assignment(vec![
            listener("A", AudioMixMode::Mixed, 3, BTreeMap::new()),
            listener("B", AudioMixMode::Direct, 1, BTreeMap::new()),
            listener("C", AudioMixMode::Direct, 2, BTreeMap::new()),
        ]));
        assert!(c_to_direct.contains(&RoomAction::UnpublishMixTrack {
            listener_identity: "C".to_string(),
            track_sid: "TR_C".to_string(),
        }));
        assert!(c_to_direct.contains(&RoomAction::SendAck {
            listener_identity: "C".to_string(),
            applied_revision: 2,
        }));
        assert!(state.engine().has_speaker("C"));

        let c_back_to_mixed = state.apply_assignment(&assignment(vec![
            listener("A", AudioMixMode::Mixed, 3, BTreeMap::new()),
            listener("B", AudioMixMode::Direct, 1, BTreeMap::new()),
            listener("C", AudioMixMode::Mixed, 3, BTreeMap::new()),
        ]));
        assert!(c_back_to_mixed.contains(&RoomAction::PublishMixTrack {
            listener_identity: "C".to_string(),
            track_name: "mumbo-mix:C".to_string(),
            max_bitrate_bps: 96_000,
        }));
        let _ = state.on_mix_track_published("C", "TR_C2".to_string());
        let _ = state.tick();
        assert_eq!(
            state.collect_pending_acks(),
            vec![RoomAction::SendAck {
                listener_identity: "C".to_string(),
                applied_revision: 3,
            }]
        );

        // Step 5: All listeners become direct -> zero-idle teardown unpublishes
        // all mix tracks, sets deny-all permissions, acks revisions, and leaves.
        let teardown = state.apply_assignment(&assignment(vec![
            listener("A", AudioMixMode::Direct, 4, BTreeMap::new()),
            listener("B", AudioMixMode::Direct, 1, BTreeMap::new()),
            listener("C", AudioMixMode::Direct, 4, BTreeMap::new()),
        ]));
        assert!(teardown.contains(&RoomAction::UnpublishMixTrack {
            listener_identity: "A".to_string(),
            track_sid: "TR_A2".to_string(),
        }));
        assert!(teardown.contains(&RoomAction::UnpublishMixTrack {
            listener_identity: "C".to_string(),
            track_sid: "TR_C2".to_string(),
        }));
        assert!(teardown.contains(&RoomAction::UpdatePermissions(deny_all_permissions())));
        assert!(teardown.contains(&RoomAction::SendAck {
            listener_identity: "A".to_string(),
            applied_revision: 4,
        }));
        assert!(teardown.contains(&RoomAction::SendAck {
            listener_identity: "C".to_string(),
            applied_revision: 4,
        }));
        assert_eq!(
            teardown.last(),
            Some(&RoomAction::LeaveRoom(RoomLeaveReason::NoMixedListeners))
        );
        assert!(state.has_left());
        assert!(state.published_tracks().is_empty());
        assert_eq!(state.engine().listener_count(), 0);
    }

    #[test]
    fn unassigned_and_e2ee_rooms_tear_down_cleanly() {
        let mut s1 = RoomSessionState::new();
        let _ = s1.apply_assignment(&assignment(vec![listener(
            "alice",
            AudioMixMode::Mixed,
            1,
            BTreeMap::new(),
        )]));
        let _ = s1.on_mix_track_published("alice", "TR_alice".to_string());

        let unassign = s1.teardown(RoomLeaveReason::Unassigned);
        assert_eq!(
            unassign,
            vec![
                RoomAction::UnpublishMixTrack {
                    listener_identity: "alice".to_string(),
                    track_sid: "TR_alice".to_string(),
                },
                RoomAction::UpdatePermissions(deny_all_permissions()),
                RoomAction::LeaveRoom(RoomLeaveReason::Unassigned),
            ]
        );
        assert!(s1.has_left());

        let mut s2 = RoomSessionState::new();
        let mut e2ee_assign = assignment(vec![listener(
            "alice",
            AudioMixMode::Mixed,
            1,
            BTreeMap::new(),
        )]);
        e2ee_assign.e2ee_enabled = true;
        let leave = s2.apply_assignment(&e2ee_assign);
        assert_eq!(
            leave,
            vec![RoomAction::LeaveRoom(RoomLeaveReason::E2eeForbidden)]
        );
        assert!(s2.has_left());
    }
}
