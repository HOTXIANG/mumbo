//! Per-room LiveKit participant session running [`RoomSessionState`] and
//! [`crate::MixerRoom`] on a 20 ms stereo 48 kHz tick loop.
//!
//! Security & privacy invariants enforced here:
//! - Never joins an E2EE room (rejects `assignment.is_e2ee()`, `409
//!   e2ee_room_forbidden`, and disconnects fail-closed if any remote participant
//!   or track publication reports encryption).
//! - Connects with `RoomOptions::auto_subscribe = false`.
//! - Calls `set_track_subscription_permissions(false, vec![])` (deny-all)
//!   immediately after connecting and **before** publishing any track.
//! - Subscribes **only** to visible human `TrackSource::Microphone` audio
//!   publications (excluding `mumbo-mixer` and hidden/service participants
//!   before matching `TrackSource::Microphone`), including `direct`-mode human
//!   listeners so `mixed` listeners continue hearing them speak.
//! - Publishes each `mumbo-mix:<listener_identity>` track with
//!   `TrackSource::Microphone` (aligned with ADR-0009 / `openapi.yaml`
//!   `canPublishSources: ["microphone"]`), `dtx: true`, `red: false`, and
//!   bitrate bounded by `assignment.audio_profile`.
//! - Recomputes and applies full per-listener track subscription permissions
//!   after every publish, unpublish, and reconnect republish.

use std::borrow::Cow;
use std::collections::BTreeMap;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use livekit::e2ee::EncryptionType;
use livekit::options::AudioEncoding;
use livekit::participant::{ParticipantKind, ParticipantTrackPermission};
use livekit::prelude::*;
use livekit::webrtc::audio_source::native::NativeAudioSource;
use livekit::webrtc::audio_stream::native::{NativeAudioStream, NativeAudioStreamOptions};
use livekit::webrtc::prelude::{AudioFrame, AudioSourceOptions, RtcAudioSource};
use tokio::sync::{mpsc, Notify};
use tokio::task::JoinHandle;
use tokio::time::MissedTickBehavior;
use tokio_stream::StreamExt;

use crate::control::{MixerAckRequest, MixerRoomAssignment, MixerRoomTokenRequest};
use crate::dsp::{f32_to_i16_stereo, sanitize_sample};
use crate::graph::MixOutput;
use crate::permissions::TrackSubscriptionPermissionSet;
use crate::room_state::{
    should_subscribe_remote_track, ParticipantVisibility, RemoteTrackKind, RemoteTrackSource,
    RoomAction, RoomLeaveReason, RoomSessionState, SpeakerJitterQueue,
};
use crate::worker::client::ControlClient;
use crate::{
    is_mixer_identity, CHANNELS, FRAMES_PER_CHANNEL, FRAME_MS, INTERLEAVED_SAMPLES, SAMPLE_RATE_HZ,
};

/// Reused digital-silence stereo 20 ms `i16` frame fed to `NativeAudioSource`
/// on the silence fast path so Opus DTX can engage without per-tick allocation.
static ZERO_I16_FRAME: [i16; INTERLEAVED_SAMPLES] = [0; INTERLEAVED_SAMPLES];

/// Commands sent from the worker coordinator to a running room task.
#[derive(Debug)]
pub enum RoomCommand {
    Assignment(u64, MixerRoomAssignment),
    Unassign,
    Shutdown,
}

/// Terminal outcome reported when a room session exits.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum RoomExitReason {
    Clean(RoomLeaveReason),
    PermanentRejection { e2ee: bool },
    TransientError,
    Shutdown,
}

struct PublishedMixOutput {
    sid: TrackSid,
    source: NativeAudioSource,
    /// Preallocated stereo 20 ms `i16` output buffer (zero per-tick heap allocation).
    pcm_buf: Box<[i16; INTERLEAVED_SAMPLES]>,
    last_tick_has_output: bool,
    last_tick_silence: bool,
}

struct SubscribedSpeakerStream {
    speaker_identity: String,
    task: JoinHandle<()>,
}

/// Runs one independent LiveKit room connection for an assigned voice channel.
///
/// Returns `(applied_generation, exit_reason)` where `applied_generation` is
/// the highest assignment generation actually consumed by this room task
/// (`initial_generation`, updated only when `RoomCommand::Assignment(gen, ..)`
/// is received inside the active event loop).
pub async fn run_room_session(
    worker_id: String,
    initial_generation: u64,
    initial_assignment: MixerRoomAssignment,
    client: ControlClient,
    heartbeat_now: Arc<Notify>,
    mut cmd_rx: mpsc::Receiver<RoomCommand>,
) -> (u64, RoomExitReason) {
    let mut current_generation = initial_generation;
    let room_name = initial_assignment.room_name.clone();
    let channel_id = initial_assignment.channel_id.clone();

    if initial_assignment.is_e2ee() {
        eprintln!("mumbo-mixer: refusing to join E2EE room={room_name}");
        return (
            current_generation,
            RoomExitReason::PermanentRejection { e2ee: true },
        );
    }
    if !initial_assignment.has_mixed_listener() {
        return (
            current_generation,
            RoomExitReason::Clean(RoomLeaveReason::NoMixedListeners),
        );
    }

    // 1. Obtain a short-lived hidden `mumbo-mixer` join JWT from mumbo-server.
    let token_resp = match client
        .room_token(&MixerRoomTokenRequest {
            worker_id: worker_id.clone(),
            channel_id: channel_id.clone(),
            room_name: Some(room_name.clone()),
        })
        .await
    {
        Ok(resp) => resp,
        Err(err) => {
            if err.is_e2ee_forbidden() {
                eprintln!("mumbo-mixer: server rejected E2EE room={room_name}; will not retry");
                return (
                    current_generation,
                    RoomExitReason::PermanentRejection { e2ee: true },
                );
            }
            if err.is_worker_not_registered() {
                heartbeat_now.notify_one();
                eprintln!(
                    "mumbo-mixer: room-token rejected (worker_not_registered) room={room_name}"
                );
                return (current_generation, RoomExitReason::TransientError);
            }
            if err.is_non_retryable_room_error() {
                eprintln!("mumbo-mixer: room-token rejected room={room_name}: {err}");
                return (
                    current_generation,
                    RoomExitReason::PermanentRejection { e2ee: false },
                );
            }
            eprintln!("mumbo-mixer: room-token transient error room={room_name}: {err}");
            return (current_generation, RoomExitReason::TransientError);
        }
    };

    // 2. Connect with auto_subscribe = false.
    let connect_url = if token_resp.url.trim().is_empty() {
        initial_assignment.ws_url.as_str()
    } else {
        token_resp.url.as_str()
    };
    let mut room_options = RoomOptions::default();
    room_options.auto_subscribe = false;
    let (room, mut room_events) =
        match Room::connect(connect_url, token_resp.token.expose(), room_options).await {
            Ok(pair) => pair,
            Err(err) => {
                eprintln!("mumbo-mixer: LiveKit connect failed room={room_name}: {err}");
                return (current_generation, RoomExitReason::TransientError);
            }
        };

    // 3. Deny-all subscription permissions BEFORE publishing any track (no leak window).
    if let Err(err) = room
        .local_participant()
        .set_track_subscription_permissions(false, Vec::new())
        .await
    {
        eprintln!(
            "mumbo-mixer: failed to set initial deny-all permissions room={room_name}: {err}"
        );
        let _ = room.close().await;
        return (current_generation, RoomExitReason::TransientError);
    }

    let mut state = RoomSessionState::new();
    let mut published_outputs: BTreeMap<String, PublishedMixOutput> = BTreeMap::new();
    let mut speaker_queues: BTreeMap<String, Arc<Mutex<SpeakerJitterQueue>>> = BTreeMap::new();
    let mut active_streams: BTreeMap<String, SubscribedSpeakerStream> = BTreeMap::new();
    let (ack_fail_tx, mut ack_fail_rx) = mpsc::channel::<(String, u64)>(64);

    // 4. Inspect existing remote participants: fail closed on E2EE and
    //    subscribe to all eligible human microphone tracks (including direct listeners).
    for participant in room.remote_participants().values() {
        if participant.is_encrypted() {
            eprintln!("mumbo-mixer: detected encrypted participant in room={room_name}; leaving fail-closed");
            let _ = room.close().await;
            return (
                current_generation,
                RoomExitReason::PermanentRejection { e2ee: true },
            );
        }
        for pub_entry in participant.track_publications().values() {
            if pub_entry.encryption_type() != EncryptionType::None {
                eprintln!("mumbo-mixer: detected encrypted track in room={room_name}; leaving fail-closed");
                let _ = room.close().await;
                return (
                    current_generation,
                    RoomExitReason::PermanentRejection { e2ee: true },
                );
            }
            if is_eligible_remote_mic(participant, pub_entry) {
                pub_entry.set_subscribed(true);
            }
        }
    }

    // 5. Reconcile the initial assignment.
    let initial_actions = state.apply_assignment(&initial_assignment);
    if let Some(leave_reason) = execute_actions(
        &room,
        &worker_id,
        &room_name,
        &client,
        &heartbeat_now,
        &ack_fail_tx,
        &mut state,
        &mut published_outputs,
        initial_actions,
    )
    .await
    {
        cleanup_room(&room, &mut active_streams, &mut published_outputs).await;
        return (current_generation, RoomExitReason::Clean(leave_reason));
    }

    // 6. Drive audio mixing on a 20 ms interval (skip missed ticks to prevent burst buildup).
    let mut tick_interval = tokio::time::interval(Duration::from_millis(u64::from(FRAME_MS)));
    tick_interval.set_missed_tick_behavior(MissedTickBehavior::Skip);

    let mut speaker_scratch = Box::new([0.0_f32; INTERLEAVED_SAMPLES]);

    let exit_reason = loop {
        tokio::select! {
            _ = tick_interval.tick() => {
                // Pop at most one 20 ms frame per subscribed speaker.
                for (speaker_id, queue) in &speaker_queues {
                    let popped = match queue.lock() {
                        Ok(mut q) => q.pop_into(&mut speaker_scratch),
                        Err(poisoned) => poisoned.into_inner().pop_into(&mut speaker_scratch),
                    };
                    if popped {
                        let _ = state.engine_mut().push_speaker_frame(speaker_id, &speaker_scratch[..]);
                    }
                }

                // Produce per-listener 20 ms stereo frames into preallocated buffers
                // (zero per-tick heap allocation in steady state).
                {
                    let tick_out = state.tick();
                    for (listener_id, output_entry) in &mut published_outputs {
                        match tick_out.get(listener_id) {
                            Some(MixOutput::Silence(_)) => {
                                output_entry.last_tick_has_output = true;
                                output_entry.last_tick_silence = true;
                            }
                            Some(MixOutput::Audio(f32_buf)) => {
                                f32_to_i16_stereo(f32_buf, &mut output_entry.pcm_buf);
                                output_entry.last_tick_has_output = true;
                                output_entry.last_tick_silence = false;
                            }
                            None => {
                                output_entry.last_tick_has_output = false;
                            }
                        }
                    }
                }

                for output_entry in published_outputs.values() {
                    if !output_entry.last_tick_has_output {
                        continue;
                    }
                    let frame = if output_entry.last_tick_silence {
                        AudioFrame {
                            data: Cow::Borrowed(&ZERO_I16_FRAME[..]),
                            sample_rate: SAMPLE_RATE_HZ,
                            num_channels: CHANNELS as u32,
                            samples_per_channel: FRAMES_PER_CHANNEL as u32,
                        }
                    } else {
                        AudioFrame {
                            data: Cow::Borrowed(&output_entry.pcm_buf[..]),
                            sample_rate: SAMPLE_RATE_HZ,
                            num_channels: CHANNELS as u32,
                            samples_per_channel: FRAMES_PER_CHANNEL as u32,
                        }
                    };
                    match tokio::time::timeout(
                        Duration::from_millis(15),
                        output_entry.source.capture_frame(&frame),
                    )
                    .await
                    {
                        Ok(Ok(())) => {}
                        Ok(Err(err)) => {
                            eprintln!("mumbo-mixer: capture_frame failed room={room_name}: {err}");
                        }
                        Err(_) => {
                            eprintln!("mumbo-mixer: capture_frame timed out room={room_name}");
                        }
                    }
                }

                // Dispatch any newly advanced applied_revisions asynchronously.
                let ack_actions = state.collect_pending_acks();
                for action in ack_actions {
                    if let RoomAction::SendAck {
                        listener_identity,
                        applied_revision,
                    } = action
                    {
                        spawn_ack(
                            client.clone(),
                            heartbeat_now.clone(),
                            ack_fail_tx.clone(),
                            worker_id.clone(),
                            room_name.clone(),
                            listener_identity,
                            applied_revision,
                        );
                    }
                }
            }

            Some((listener_identity, failed_revision)) = ack_fail_rx.recv() => {
                state.on_ack_transient_failure(&listener_identity, failed_revision);
            }

            maybe_event = room_events.recv() => {
                let Some(event) = maybe_event else {
                    break RoomExitReason::TransientError;
                };
                match event {
                    RoomEvent::ParticipantConnected(participant) => {
                        if participant.is_encrypted() {
                            eprintln!("mumbo-mixer: encrypted participant joined room={room_name}; leaving fail-closed");
                            let actions = state.teardown(RoomLeaveReason::E2eeForbidden);
                            let _ = execute_actions(
                                &room,
                                &worker_id,
                                &room_name,
                                &client,
                                &heartbeat_now,
                                &ack_fail_tx,
                                &mut state,
                                &mut published_outputs,
                                actions,
                            )
                            .await;
                            break RoomExitReason::PermanentRejection { e2ee: true };
                        }
                    }
                    RoomEvent::TrackPublished {
                        publication,
                        participant,
                    } => {
                        if participant.is_encrypted()
                            || publication.encryption_type() != EncryptionType::None
                        {
                            eprintln!("mumbo-mixer: encrypted track published in room={room_name}; leaving fail-closed");
                            let actions = state.teardown(RoomLeaveReason::E2eeForbidden);
                            let _ = execute_actions(
                                &room,
                                &worker_id,
                                &room_name,
                                &client,
                                &heartbeat_now,
                                &ack_fail_tx,
                                &mut state,
                                &mut published_outputs,
                                actions,
                            )
                            .await;
                            break RoomExitReason::PermanentRejection { e2ee: true };
                        }
                        if is_eligible_remote_mic(&participant, &publication) {
                            publication.set_subscribed(true);
                        }
                    }
                    RoomEvent::TrackSubscribed {
                        track,
                        publication,
                        participant,
                    } => {
                        if participant.is_encrypted()
                            || publication.encryption_type() != EncryptionType::None
                        {
                            eprintln!("mumbo-mixer: encrypted track subscribed in room={room_name}; leaving fail-closed");
                            let actions = state.teardown(RoomLeaveReason::E2eeForbidden);
                            let _ = execute_actions(
                                &room,
                                &worker_id,
                                &room_name,
                                &client,
                                &heartbeat_now,
                                &ack_fail_tx,
                                &mut state,
                                &mut published_outputs,
                                actions,
                            )
                            .await;
                            break RoomExitReason::PermanentRejection { e2ee: true };
                        }
                        if !is_eligible_remote_mic(&participant, &publication) {
                            publication.set_subscribed(false);
                            continue;
                        }
                        if let RemoteTrack::Audio(audio_track) = track {
                            let speaker_id = participant.identity().to_string();
                            let track_sid = publication.sid().to_string();
                            if let Some(prev) = active_streams.remove(&track_sid) {
                                prev.task.abort();
                            }
                            state.on_speaker_subscribed(speaker_id.clone());
                            let queue = speaker_queues
                                .entry(speaker_id.clone())
                                .or_insert_with(|| Arc::new(Mutex::new(SpeakerJitterQueue::new())))
                                .clone();
                            let task = spawn_speaker_reader(audio_track, queue);
                            active_streams.insert(
                                track_sid,
                                SubscribedSpeakerStream {
                                    speaker_identity: speaker_id,
                                    task,
                                },
                            );
                        }
                    }
                    RoomEvent::TrackUnsubscribed {
                        publication,
                        participant,
                        ..
                    }
                    | RoomEvent::TrackUnpublished {
                        publication,
                        participant,
                    } => {
                        let track_sid = publication.sid().to_string();
                        if let Some(stream) = active_streams.remove(&track_sid) {
                            stream.task.abort();
                            let speaker_id = participant.identity().to_string();
                            let still_has_track = active_streams
                                .values()
                                .any(|s| s.speaker_identity == speaker_id);
                            if !still_has_track {
                                speaker_queues.remove(&speaker_id);
                                state.on_speaker_unsubscribed(&speaker_id);
                            }
                        }
                    }
                    RoomEvent::ParticipantDisconnected(participant) => {
                        let id = participant.identity().to_string();
                        let sids_to_drop: Vec<String> = active_streams
                            .iter()
                            .filter(|(_, s)| s.speaker_identity == id)
                            .map(|(sid, _)| sid.clone())
                            .collect();
                        for sid in sids_to_drop {
                            if let Some(stream) = active_streams.remove(&sid) {
                                stream.task.abort();
                            }
                        }
                        speaker_queues.remove(&id);
                        let actions = state.on_participant_disconnected(&id);
                        if let Some(reason) = execute_actions(
                            &room,
                            &worker_id,
                            &room_name,
                            &client,
                            &heartbeat_now,
                            &ack_fail_tx,
                            &mut state,
                            &mut published_outputs,
                            actions,
                        )
                        .await
                        {
                            break RoomExitReason::Clean(reason);
                        }

                        // Leave cleanly if no human participants remain connected.
                        let has_human = room.remote_participants().values().any(|p| {
                            !is_mixer_identity(p.identity().as_str())
                                && classify_participant_visibility(p) == ParticipantVisibility::Human
                        });
                        if !has_human {
                            let teardown = state.teardown(RoomLeaveReason::NoHumanParticipants);
                            let _ = execute_actions(
                                &room,
                                &worker_id,
                                &room_name,
                                &client,
                                &heartbeat_now,
                                &ack_fail_tx,
                                &mut state,
                                &mut published_outputs,
                                teardown,
                            )
                            .await;
                            break RoomExitReason::Clean(RoomLeaveReason::NoHumanParticipants);
                        }
                    }
                    RoomEvent::LocalTrackRepublished {
                        previous_sid,
                        publication,
                        ..
                    } => {
                        let prev = previous_sid.to_string();
                        let new_sid = publication.sid();
                        for out in published_outputs.values_mut() {
                            if out.sid.as_str() == prev {
                                out.sid = new_sid.clone();
                            }
                        }
                        let actions = state.on_mix_track_republished(&prev, new_sid.to_string());
                        let _ = execute_actions(
                            &room,
                            &worker_id,
                            &room_name,
                            &client,
                            &heartbeat_now,
                            &ack_fail_tx,
                            &mut state,
                            &mut published_outputs,
                            actions,
                        )
                        .await;
                    }
                    RoomEvent::Disconnected { .. } => {
                        break RoomExitReason::TransientError;
                    }
                    _ => {}
                }
            }

            maybe_cmd = cmd_rx.recv() => {
                match maybe_cmd {
                    Some(RoomCommand::Assignment(gen_num, next_assignment)) => {
                        current_generation = gen_num;
                        if next_assignment.is_e2ee() {
                            let teardown = state.teardown(RoomLeaveReason::E2eeForbidden);
                            let _ = execute_actions(
                                &room,
                                &worker_id,
                                &room_name,
                                &client,
                                &heartbeat_now,
                                &ack_fail_tx,
                                &mut state,
                                &mut published_outputs,
                                teardown,
                            )
                            .await;
                            break RoomExitReason::PermanentRejection { e2ee: true };
                        }
                        let actions = state.apply_assignment(&next_assignment);
                        if let Some(reason) = execute_actions(
                            &room,
                            &worker_id,
                            &room_name,
                            &client,
                            &heartbeat_now,
                            &ack_fail_tx,
                            &mut state,
                            &mut published_outputs,
                            actions,
                        )
                        .await
                        {
                            break RoomExitReason::Clean(reason);
                        }
                    }
                    Some(RoomCommand::Unassign) | None => {
                        let teardown = state.teardown(RoomLeaveReason::Unassigned);
                        let _ = execute_actions(
                            &room,
                            &worker_id,
                            &room_name,
                            &client,
                            &heartbeat_now,
                            &ack_fail_tx,
                            &mut state,
                            &mut published_outputs,
                            teardown,
                        )
                        .await;
                        break RoomExitReason::Clean(RoomLeaveReason::Unassigned);
                    }
                    Some(RoomCommand::Shutdown) => {
                        let teardown = state.teardown(RoomLeaveReason::Unassigned);
                        let _ = execute_actions(
                            &room,
                            &worker_id,
                            &room_name,
                            &client,
                            &heartbeat_now,
                            &ack_fail_tx,
                            &mut state,
                            &mut published_outputs,
                            teardown,
                        )
                        .await;
                        break RoomExitReason::Shutdown;
                    }
                }
            }
        }
    };

    cleanup_room(&room, &mut active_streams, &mut published_outputs).await;
    (current_generation, exit_reason)
}

#[allow(clippy::too_many_arguments)]
async fn execute_actions(
    room: &Room,
    worker_id: &str,
    room_name: &str,
    client: &ControlClient,
    heartbeat_now: &Arc<Notify>,
    ack_fail_tx: &mpsc::Sender<(String, u64)>,
    state: &mut RoomSessionState,
    published_outputs: &mut BTreeMap<String, PublishedMixOutput>,
    actions: Vec<RoomAction>,
) -> Option<RoomLeaveReason> {
    let mut queue = std::collections::VecDeque::from(actions);
    while let Some(action) = queue.pop_front() {
        match action {
            RoomAction::PublishMixTrack {
                listener_identity,
                track_name,
                max_bitrate_bps,
            } => {
                let source = NativeAudioSource::new(
                    AudioSourceOptions::default(),
                    SAMPLE_RATE_HZ,
                    CHANNELS as u32,
                    100,
                );
                let track = LocalAudioTrack::create_audio_track(
                    &track_name,
                    RtcAudioSource::Native(source.clone()),
                );
                // Publish with TrackSource::Microphone to align with ADR-0009 /
                // protocol/openapi.yaml `canPublishSources: ["microphone"]`.
                let options = TrackPublishOptions {
                    source: TrackSource::Microphone,
                    dtx: true,
                    red: false,
                    audio_encoding: Some(AudioEncoding {
                        max_bitrate: max_bitrate_bps,
                    }),
                    ..Default::default()
                };
                match room
                    .local_participant()
                    .publish_track(LocalTrack::Audio(track), options)
                    .await
                {
                    Ok(publication) => {
                        let sid = publication.sid();
                        published_outputs.insert(
                            listener_identity.clone(),
                            PublishedMixOutput {
                                sid: sid.clone(),
                                source,
                                pcm_buf: Box::new([0; INTERLEAVED_SAMPLES]),
                                last_tick_has_output: false,
                                last_tick_silence: true,
                            },
                        );
                        let follow_up =
                            state.on_mix_track_published(&listener_identity, sid.to_string());
                        for next in follow_up {
                            queue.push_back(next);
                        }
                    }
                    Err(err) => {
                        state.on_mix_track_publish_failed(&listener_identity);
                        eprintln!(
                            "mumbo-mixer: failed to publish {track_name} in room={room_name}: {err}"
                        );
                    }
                }
            }
            RoomAction::UnpublishMixTrack {
                listener_identity,
                track_sid,
            } => {
                let sid_handle = published_outputs
                    .remove(&listener_identity)
                    .map(|entry| entry.sid)
                    .or_else(|| TrackSid::try_from(track_sid).ok());
                if let Some(sid) = sid_handle {
                    if let Err(err) = room.local_participant().unpublish_track(&sid).await {
                        eprintln!(
                            "mumbo-mixer: unpublish failed for listener={listener_identity} room={room_name}: {err}"
                        );
                    }
                }
            }
            RoomAction::UpdatePermissions(spec) => {
                if let Err(err) = apply_permissions(room, &spec, published_outputs).await {
                    eprintln!(
                        "mumbo-mixer: set_track_subscription_permissions failed room={room_name}: {err}"
                    );
                }
            }
            RoomAction::SendAck {
                listener_identity,
                applied_revision,
            } => {
                spawn_ack(
                    client.clone(),
                    heartbeat_now.clone(),
                    ack_fail_tx.clone(),
                    worker_id.to_string(),
                    room_name.to_string(),
                    listener_identity,
                    applied_revision,
                );
            }
            RoomAction::LeaveRoom(reason) => {
                return Some(reason);
            }
        }
    }
    None
}

async fn apply_permissions(
    room: &Room,
    spec: &TrackSubscriptionPermissionSet,
    published_outputs: &BTreeMap<String, PublishedMixOutput>,
) -> RoomResult<()> {
    let mut lk_perms = Vec::with_capacity(spec.permissions.len());
    for entry in &spec.permissions {
        let mut sids = Vec::with_capacity(entry.allowed_track_sids.len());
        for raw_sid in &entry.allowed_track_sids {
            if let Some(existing) = published_outputs.get(&entry.participant_identity) {
                if existing.sid.as_str() == raw_sid {
                    sids.push(existing.sid.clone());
                    continue;
                }
            }
            if let Ok(parsed) = TrackSid::try_from(raw_sid.clone()) {
                sids.push(parsed);
            }
        }
        lk_perms.push(ParticipantTrackPermission {
            participant_identity: ParticipantIdentity(entry.participant_identity.clone()),
            allow_all: entry.allow_all,
            allowed_track_sids: sids,
        });
    }
    room.local_participant()
        .set_track_subscription_permissions(spec.all_participants_allowed, lk_perms)
        .await
}

async fn cleanup_room(
    room: &Room,
    active_streams: &mut BTreeMap<String, SubscribedSpeakerStream>,
    published_outputs: &mut BTreeMap<String, PublishedMixOutput>,
) {
    for (_, stream) in std::mem::take(active_streams) {
        stream.task.abort();
    }
    let _ = room
        .local_participant()
        .set_track_subscription_permissions(false, Vec::new())
        .await;
    for (_, entry) in std::mem::take(published_outputs) {
        let _ = room.local_participant().unpublish_track(&entry.sid).await;
    }
    let _ = room.close().await;
}

fn spawn_ack(
    client: ControlClient,
    heartbeat_now: Arc<Notify>,
    ack_fail_tx: mpsc::Sender<(String, u64)>,
    worker_id: String,
    room_name: String,
    listener_identity: String,
    applied_revision: u64,
) {
    tokio::spawn(async move {
        let req = MixerAckRequest {
            worker_id,
            room_name: room_name.clone(),
            listener_identity: listener_identity.clone(),
            applied_revision,
        };
        for attempt in 0..3_u32 {
            match client.ack(&req).await {
                Ok(_) => return,
                Err(err) => {
                    if err.is_worker_not_registered() {
                        heartbeat_now.notify_one();
                    }
                    if err.is_non_retryable_ack_error() {
                        eprintln!(
                            "mumbo-mixer: ack rejected room={room_name} listener={listener_identity} rev={applied_revision}: {err}"
                        );
                        return;
                    }
                    if attempt == 2 {
                        eprintln!(
                            "mumbo-mixer: ack transiently failed room={room_name} listener={listener_identity} rev={applied_revision}: {err}"
                        );
                        // Re-arm revision ack so subsequent ticks retry after transient outages.
                        let _ = ack_fail_tx.try_send((listener_identity, applied_revision));
                        return;
                    }
                    tokio::time::sleep(Duration::from_millis(200 * u64::from(attempt + 1))).await;
                }
            }
        }
    });
}

/// Reads decoded 48 kHz stereo PCM frames from a subscribed `RemoteAudioTrack`
/// via `NativeAudioStream` and repacks them into 20 ms (`1_920`-sample) frames
/// pushed into the speaker's bounded 3-frame (`60 ms`) jitter queue.
fn spawn_speaker_reader(
    audio_track: RemoteAudioTrack,
    queue: Arc<Mutex<SpeakerJitterQueue>>,
) -> JoinHandle<()> {
    tokio::spawn(async move {
        let mut stream = NativeAudioStream::with_options(
            audio_track.rtc_track(),
            SAMPLE_RATE_HZ as i32,
            CHANNELS as i32,
            NativeAudioStreamOptions {
                queue_size_frames: Some(6),
            },
        );
        let mut staging = Box::new([0.0_f32; INTERLEAVED_SAMPLES]);
        let mut filled = 0_usize;
        const SCALE: f32 = 1.0 / 32_768.0;

        while let Some(frame) = stream.next().await {
            let channels = frame.num_channels as usize;
            if channels == 0 || frame.data.is_empty() {
                continue;
            }
            let nb_frames = frame.data.len() / channels;
            for i in 0..nb_frames {
                let (l, r) = if channels == 1 {
                    let v = sanitize_sample(f32::from(frame.data[i]) * SCALE);
                    (v, v)
                } else {
                    let base = i * channels;
                    let l = sanitize_sample(f32::from(frame.data[base]) * SCALE);
                    let r = sanitize_sample(f32::from(frame.data[base + 1]) * SCALE);
                    (l, r)
                };
                staging[filled] = l;
                staging[filled + 1] = r;
                filled += 2;
                if filled == INTERLEAVED_SAMPLES {
                    match queue.lock() {
                        Ok(mut q) => {
                            q.push(&staging);
                        }
                        Err(poisoned) => {
                            poisoned.into_inner().push(&staging);
                        }
                    }
                    filled = 0;
                }
            }
        }
    })
}

fn classify_participant_visibility(participant: &RemoteParticipant) -> ParticipantVisibility {
    let hidden = participant.permission().is_some_and(|perm| perm.hidden);
    if hidden || participant.kind() != ParticipantKind::Standard {
        ParticipantVisibility::HiddenOrService
    } else {
        ParticipantVisibility::Human
    }
}

fn is_eligible_remote_mic(
    participant: &RemoteParticipant,
    publication: &RemoteTrackPublication,
) -> bool {
    let identity = participant.identity();
    let visibility = classify_participant_visibility(participant);
    let kind = match publication.kind() {
        TrackKind::Audio => RemoteTrackKind::Audio,
        TrackKind::Video => RemoteTrackKind::Video,
    };
    let source = match publication.source() {
        TrackSource::Microphone => RemoteTrackSource::Microphone,
        TrackSource::Camera => RemoteTrackSource::Camera,
        TrackSource::Screenshare => RemoteTrackSource::Screenshare,
        TrackSource::ScreenshareAudio => RemoteTrackSource::ScreenshareAudio,
        TrackSource::Unknown => RemoteTrackSource::Unknown,
    };
    should_subscribe_remote_track(
        identity.as_str(),
        visibility,
        &publication.name(),
        kind,
        source,
    )
}
