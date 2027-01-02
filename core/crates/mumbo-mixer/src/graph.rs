//! 48 kHz stereo 20 ms mix-minus room graph (`MixerRoom`).
//!
//! For each listener `L`, [`MixerRoom::tick`] sums `gain(L, S) * duck(L, S) * frame(S)`
//! over all speakers `S != L` that are neither muted nor split out for `L`,
//! applies the C1-continuous [`soft_clip_limiter`], and returns either
//! [`MixOutput::Silence`] (fast path for Opus DTX when all contributing sources
//! are silent and all ramps/envelopes are settled) or [`MixOutput::Audio`].
//!
//! Steady-state ticks perform **zero heap allocations**: per-listener output
//! buffers, speaker input buffers, and ducking scratch buffers are all
//! preallocated.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt;

use crate::control::AudioMixSpeakerPreference;
use crate::dsp::{
    frame_rms_stereo, linear_ramp_gain, sanitize_sample, soft_clip_limiter,
    validate_and_clamp_gain, DuckingEnvelope, DUCKING_THRESHOLD_RMS, ZERO_FRAME,
};
use crate::{DEFAULT_SPEAKER_GAIN, FRAMES_PER_CHANNEL, INTERLEAVED_SAMPLES};

/// Per-speaker mixing configuration for one listener.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SpeakerMixConfig {
    /// Linear gain in `[0.0, 3.0]` (clamped on write; non-finite values rejected).
    pub volume: f32,
    /// When `true`, smoothly ramps the speaker's gain to `0.0` inside the mix.
    pub muted: bool,
    /// When `true`, smoothly ramps the speaker's gain to `0.0` so the client
    /// can subscribe to that speaker's raw SFU track after the revision ack.
    pub split: bool,
}

impl Default for SpeakerMixConfig {
    fn default() -> Self {
        Self {
            volume: DEFAULT_SPEAKER_GAIN,
            muted: false,
            split: false,
        }
    }
}

impl SpeakerMixConfig {
    /// Returns the effective target gain (`0.0` when muted or split, otherwise
    /// `self.volume`).
    #[inline]
    pub fn effective_target_gain(&self) -> f32 {
        if self.muted || self.split {
            0.0
        } else {
            self.volume
        }
    }

    /// Validates and normalizes `self` (rejects non-finite volume, clamps into
    /// `[0.0, 3.0]`).
    pub fn normalized(&self, speaker: &str) -> Result<Self, MixerError> {
        let volume =
            validate_and_clamp_gain(self.volume).ok_or_else(|| MixerError::NonFiniteGain {
                speaker: speaker.to_string(),
            })?;
        Ok(Self {
            volume,
            muted: self.muted,
            split: self.split,
        })
    }
}

impl From<AudioMixSpeakerPreference> for SpeakerMixConfig {
    fn from(value: AudioMixSpeakerPreference) -> Self {
        Self {
            volume: value.volume,
            muted: value.muted,
            split: value.split,
        }
    }
}

impl From<&AudioMixSpeakerPreference> for SpeakerMixConfig {
    fn from(value: &AudioMixSpeakerPreference) -> Self {
        Self {
            volume: value.volume,
            muted: value.muted,
            split: value.split,
        }
    }
}

/// Errors returned by [`MixerRoom`] operations.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MixerError {
    /// A speaker preference contained a `NaN` or infinite `volume`.
    NonFiniteGain { speaker: String },
    /// A pushed frame did not match mono (`960`) or stereo (`1_920`) sample length.
    InvalidFrameLength {
        expected_mono: usize,
        expected_stereo: usize,
        actual: usize,
    },
    /// Preferences were updated for a listener not present in the room.
    UnknownListener { listener: String },
}

impl fmt::Display for MixerError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::NonFiniteGain { speaker } => {
                write!(f, "non-finite speaker gain rejected for speaker {speaker:?}")
            }
            Self::InvalidFrameLength {
                expected_mono,
                expected_stereo,
                actual,
            } => write!(
                f,
                "invalid PCM frame length {actual} (expected mono {expected_mono} or stereo {expected_stereo})"
            ),
            Self::UnknownListener { listener } => {
                write!(f, "listener {listener:?} is not registered in the mixer room")
            }
        }
    }
}

impl std::error::Error for MixerError {}

/// Per-listener output produced by [`MixerRoom::tick`].
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum MixOutput<'a> {
    /// Silence fast path: all contributing sources were absent or digital
    /// silence and all relevant gain ramps & ducking envelopes were settled.
    /// Carries a reference to the shared zero frame for Opus DTX.
    Silence(&'a [f32; INTERLEAVED_SAMPLES]),
    /// Actively mixed stereo 48 kHz 20 ms frame bounded within `[-1.0, 1.0]`.
    Audio(&'a [f32; INTERLEAVED_SAMPLES]),
}

impl<'a> MixOutput<'a> {
    /// Reports whether this output took the silence fast path.
    #[inline]
    pub fn is_silence(&self) -> bool {
        matches!(self, Self::Silence(_))
    }

    /// Returns the interleaved stereo 48 kHz 20 ms PCM samples (`1_920` floats).
    #[inline]
    pub fn samples(&self) -> &'a [f32; INTERLEAVED_SAMPLES] {
        match self {
            Self::Silence(frame) | Self::Audio(frame) => frame,
        }
    }
}

/// Zero-allocation view of all per-listener outputs from one [`MixerRoom::tick`].
pub struct TickResult<'a> {
    room: &'a MixerRoom,
}

impl<'a> TickResult<'a> {
    /// Returns the tick output for `listener`, if registered.
    pub fn get(&self, listener: &str) -> Option<MixOutput<'a>> {
        self.room.listeners.get(listener).map(ListenerState::output)
    }

    /// Iterates over `(listener_identity, MixOutput)` in deterministic identity order.
    pub fn iter(&self) -> impl Iterator<Item = (&'a str, MixOutput<'a>)> {
        self.room
            .listeners
            .iter()
            .map(|(id, state)| (id.as_str(), state.output()))
    }

    /// Returns the number of listeners in the room.
    pub fn len(&self) -> usize {
        self.room.listeners.len()
    }

    /// Reports whether the room has no listeners.
    pub fn is_empty(&self) -> bool {
        self.room.listeners.is_empty()
    }

    /// Returns the current `applied_revision` for `listener` after this tick.
    pub fn applied_revision(&self, listener: &str) -> Option<u64> {
        self.room.applied_revision(listener)
    }
}

struct SpeakerState {
    frame: Box<[f32; INTERLEAVED_SAMPLES]>,
    has_frame: bool,
    is_silent: bool,
    rms: f32,
}

impl SpeakerState {
    fn new() -> Self {
        Self {
            frame: Box::new([0.0; INTERLEAVED_SAMPLES]),
            has_frame: false,
            is_silent: true,
            rms: 0.0,
        }
    }

    fn clear_frame(&mut self) {
        self.has_frame = false;
        self.is_silent = true;
        self.rms = 0.0;
    }
}

struct ListenerState {
    prefs: BTreeMap<String, SpeakerMixConfig>,
    /// Current per-speaker gain at the end of the previous tick (for smooth
    /// per-sample ramping without frame-boundary discontinuities).
    speaker_gains: BTreeMap<String, f32>,
    target_revision: u64,
    applied_revision: u64,
    duck_envelope: DuckingEnvelope,
    output_buf: Box<[f32; INTERLEAVED_SAMPLES]>,
    last_output_silent: bool,
}

impl ListenerState {
    fn new() -> Self {
        Self {
            prefs: BTreeMap::new(),
            speaker_gains: BTreeMap::new(),
            target_revision: 0,
            applied_revision: 0,
            duck_envelope: DuckingEnvelope::new(),
            output_buf: Box::new([0.0; INTERLEAVED_SAMPLES]),
            last_output_silent: true,
        }
    }

    fn effective_config(&self, speaker: &str) -> SpeakerMixConfig {
        self.prefs.get(speaker).copied().unwrap_or_default()
    }

    fn output(&self) -> MixOutput<'_> {
        if self.last_output_silent {
            MixOutput::Silence(&ZERO_FRAME)
        } else {
            MixOutput::Audio(&self.output_buf)
        }
    }
}

/// Pure-Rust 48 kHz stereo mix-minus room engine.
pub struct MixerRoom {
    speakers: BTreeMap<String, SpeakerState>,
    listeners: BTreeMap<String, ListenerState>,
    priority_speakers: BTreeSet<String>,
    /// Preallocated scratch buffer for per-listener ducking envelope generation.
    duck_scratch: Box<[f32; FRAMES_PER_CHANNEL]>,
}

impl Default for MixerRoom {
    fn default() -> Self {
        Self::new()
    }
}

impl MixerRoom {
    /// Creates an empty mixer room with no speakers or listeners.
    pub fn new() -> Self {
        Self {
            speakers: BTreeMap::new(),
            listeners: BTreeMap::new(),
            priority_speakers: BTreeSet::new(),
            duck_scratch: Box::new([1.0; FRAMES_PER_CHANNEL]),
        }
    }

    /// Registers a speaker in the room (idempotent).
    ///
    /// Existing listeners seed their ramp state for this speaker from their
    /// current preference for it (so a speaker who is already `muted` or
    /// `split` starts at `0.0` with no audible leak).
    pub fn add_speaker(&mut self, identity: impl Into<String>) {
        let identity = identity.into();
        if self.speakers.contains_key(&identity) {
            return;
        }
        self.speakers.insert(identity.clone(), SpeakerState::new());
        for (listener_id, listener) in &mut self.listeners {
            if listener_id == &identity {
                continue;
            }
            let initial = listener.effective_config(&identity).effective_target_gain();
            listener
                .speaker_gains
                .entry(identity.clone())
                .or_insert(initial);
        }
    }

    /// Removes a speaker and cleans up its per-listener gain ramp state.
    pub fn remove_speaker(&mut self, identity: &str) -> bool {
        let removed = self.speakers.remove(identity).is_some();
        if removed {
            for listener in self.listeners.values_mut() {
                listener.speaker_gains.remove(identity);
            }
        }
        removed
    }

    /// Reports whether `identity` is registered as a speaker.
    pub fn has_speaker(&self, identity: &str) -> bool {
        self.speakers.contains_key(identity)
    }

    /// Returns the number of registered speakers.
    pub fn speaker_count(&self) -> usize {
        self.speakers.len()
    }

    /// Registers a listener with default preferences (`revision = 0`,
    /// idempotent).
    pub fn add_listener(&mut self, identity: impl Into<String>) {
        let identity = identity.into();
        if self.listeners.contains_key(&identity) {
            return;
        }
        let mut state = ListenerState::new();
        for speaker_id in self.speakers.keys() {
            if speaker_id != &identity {
                state
                    .speaker_gains
                    .insert(speaker_id.clone(), DEFAULT_SPEAKER_GAIN);
            }
        }
        self.listeners.insert(identity, state);
    }

    /// Registers a brand-new listener together with its initial preferences
    /// (for example on initial room join or a live `direct -> mixed`
    /// transition).
    ///
    /// Initial gains are seeded directly from `prefs` so already-split or
    /// already-muted speakers start at `0.0` with zero leakage on the first
    /// tick. `applied_revision` remains `0` until the first [`Self::tick`]
    /// produces a mix frame reflecting `prefs`.
    ///
    /// If the listener already exists, delegates to [`Self::set_preferences`].
    pub fn add_listener_with_preferences(
        &mut self,
        identity: impl Into<String>,
        revision: u64,
        prefs: BTreeMap<String, SpeakerMixConfig>,
    ) -> Result<bool, MixerError> {
        let identity = identity.into();
        if self.listeners.contains_key(&identity) {
            return self.set_preferences(&identity, revision, prefs);
        }
        let normalized = normalize_prefs(prefs)?;
        let mut state = ListenerState::new();
        state.target_revision = revision;
        for (speaker_id, cfg) in &normalized {
            if speaker_id != &identity {
                state
                    .speaker_gains
                    .insert(speaker_id.clone(), cfg.effective_target_gain());
            }
        }
        for speaker_id in self.speakers.keys() {
            if speaker_id != &identity {
                let initial = normalized
                    .get(speaker_id)
                    .copied()
                    .unwrap_or_default()
                    .effective_target_gain();
                state
                    .speaker_gains
                    .entry(speaker_id.clone())
                    .or_insert(initial);
            }
        }
        state.prefs = normalized;
        self.listeners.insert(identity, state);
        Ok(true)
    }

    /// Removes a listener and its output buffer.
    pub fn remove_listener(&mut self, identity: &str) -> bool {
        self.listeners.remove(identity).is_some()
    }

    /// Reports whether `identity` is registered as a listener.
    pub fn has_listener(&self, identity: &str) -> bool {
        self.listeners.contains_key(identity)
    }

    /// Returns the number of registered listeners.
    pub fn listener_count(&self) -> usize {
        self.listeners.len()
    }

    /// Iterates over registered listener identities.
    pub fn listeners(&self) -> impl Iterator<Item = &str> {
        self.listeners.keys().map(String::as_str)
    }

    /// Iterates over registered speaker identities.
    pub fn speakers(&self) -> impl Iterator<Item = &str> {
        self.speakers.keys().map(String::as_str)
    }

    /// Replaces the set of priority-speaker identities used for ducking.
    pub fn set_priority_speakers<I, S>(&mut self, speakers: I)
    where
        I: IntoIterator<Item = S>,
        S: Into<String>,
    {
        self.priority_speakers.clear();
        for speaker in speakers {
            let id = speaker.into();
            if !id.trim().is_empty() {
                self.priority_speakers.insert(id);
            }
        }
    }

    /// Updates a listener's per-speaker preferences at `revision`.
    ///
    /// - Rejects any non-finite gain (`NaN`, `±Inf`) atomically before mutating
    ///   state.
    /// - Clamps finite gains into `[0.0, 3.0]`.
    /// - Ignores any `revision` lower than the listener's stored revision
    ///   (returns `Ok(false)`).
    /// - Does **not** advance [`Self::applied_revision`] synchronously;
    ///   `applied_revision` advances only inside [`Self::tick`] (and for any
    ///   speaker transitioning to `split = true` while audible, only after the
    ///   first tick whose output contains strictly zero contribution from that
    ///   speaker).
    pub fn set_preferences(
        &mut self,
        listener: &str,
        revision: u64,
        prefs: BTreeMap<String, SpeakerMixConfig>,
    ) -> Result<bool, MixerError> {
        let normalized = normalize_prefs(prefs)?;
        let state =
            self.listeners
                .get_mut(listener)
                .ok_or_else(|| MixerError::UnknownListener {
                    listener: listener.to_string(),
                })?;
        if revision < state.target_revision {
            return Ok(false);
        }
        if revision == state.target_revision && normalized == state.prefs {
            return Ok(false);
        }
        // Preserve existing per-speaker gains so changes ramp smoothly on the
        // next tick rather than stepping at the frame boundary.
        for speaker_id in self.speakers.keys() {
            if speaker_id != listener {
                let prev = state.effective_config(speaker_id).effective_target_gain();
                state
                    .speaker_gains
                    .entry(speaker_id.clone())
                    .or_insert(prev);
            }
        }
        state.prefs = normalized;
        state.target_revision = revision;
        Ok(true)
    }

    /// Returns the highest preference revision confirmed applied for `listener`.
    pub fn applied_revision(&self, listener: &str) -> Option<u64> {
        self.listeners.get(listener).map(|l| l.applied_revision)
    }

    /// Returns the latest accepted target preference revision for `listener`.
    pub fn target_revision(&self, listener: &str) -> Option<u64> {
        self.listeners.get(listener).map(|l| l.target_revision)
    }

    /// Pushes one 20 ms PCM frame for `speaker` for the upcoming [`Self::tick`].
    ///
    /// Accepts either stereo interleaved (`1_920` samples) or mono (`960`
    /// samples, automatically upmixed by duplicating each sample to both left
    /// and right channels). Non-finite samples (`NaN`, `±Inf`) are replaced
    /// with `0.0` before mixing.
    pub fn push_speaker_frame(&mut self, speaker: &str, samples: &[f32]) -> Result<(), MixerError> {
        if samples.len() != INTERLEAVED_SAMPLES && samples.len() != FRAMES_PER_CHANNEL {
            return Err(MixerError::InvalidFrameLength {
                expected_mono: FRAMES_PER_CHANNEL,
                expected_stereo: INTERLEAVED_SAMPLES,
                actual: samples.len(),
            });
        }
        if !self.speakers.contains_key(speaker) {
            self.add_speaker(speaker.to_string());
        }
        let state = self
            .speakers
            .get_mut(speaker)
            .expect("speaker was just ensured present");

        let mut all_zero = true;
        if samples.len() == FRAMES_PER_CHANNEL {
            for (i, &raw) in samples.iter().enumerate() {
                let s = sanitize_sample(raw);
                if s != 0.0 {
                    all_zero = false;
                }
                state.frame[2 * i] = s;
                state.frame[2 * i + 1] = s;
            }
        } else {
            for (dst, &raw) in state.frame.iter_mut().zip(samples.iter()) {
                let s = sanitize_sample(raw);
                if s != 0.0 {
                    all_zero = false;
                }
                *dst = s;
            }
        }
        state.has_frame = true;
        state.is_silent = all_zero;
        state.rms = if all_zero {
            0.0
        } else {
            frame_rms_stereo(&state.frame[..])
        };
        Ok(())
    }

    /// Runs one 20 ms mixing tick for every registered listener, consumes all
    /// pushed speaker frames for this tick, and returns a zero-allocation view
    /// of each listener's output.
    pub fn tick(&mut self) -> TickResult<'_> {
        let speakers = &self.speakers;
        let priority_speakers = &self.priority_speakers;
        let duck_scratch = &mut self.duck_scratch;

        for (listener_id, listener) in &mut self.listeners {
            // 1. Determine whether any audible priority speaker triggers ducking
            // for this listener. A priority speaker who is the listener
            // themselves (S == L) or is muted/split for this listener never
            // triggers ducking.
            let mut priority_active = false;
            if !priority_speakers.is_empty() {
                for priority_id in priority_speakers {
                    if priority_id == listener_id {
                        continue;
                    }
                    let Some(spk) = speakers.get(priority_id) else {
                        continue;
                    };
                    if !spk.has_frame || spk.is_silent || spk.rms < DUCKING_THRESHOLD_RMS {
                        continue;
                    }
                    let cfg = listener.effective_config(priority_id);
                    if !cfg.muted && !cfg.split {
                        priority_active = true;
                        break;
                    }
                }
            }

            // 2. Check the silence fast path:
            //    - ducking envelope is settled at 1.0 (no priority activity),
            //    - every contributing speaker S != L has settled gain, and
            //    - every speaker S != L with non-zero gain is absent or silent.
            let mut all_gains_settled = true;
            let mut any_audible_input = false;
            for (speaker_id, spk) in speakers {
                if speaker_id == listener_id {
                    continue;
                }
                let cfg = listener.effective_config(speaker_id);
                let target_gain = cfg.effective_target_gain();
                let start_gain = listener
                    .speaker_gains
                    .get(speaker_id)
                    .copied()
                    .unwrap_or(target_gain);
                if start_gain != target_gain {
                    all_gains_settled = false;
                }
                let has_audio = spk.has_frame && !spk.is_silent;
                if has_audio && (start_gain > 0.0 || target_gain > 0.0) {
                    any_audible_input = true;
                }
            }

            let duck_settled = listener.duck_envelope.is_settled_unducked(priority_active);

            if !any_audible_input && all_gains_settled && duck_settled {
                // Silence fast path: skip the per-sample sum completely and
                // confirm any pending revision (all split speakers already have
                // gain 0.0 and produced strictly zero output).
                listener.last_output_silent = true;
                listener.applied_revision = listener.target_revision;
                continue;
            }

            // 3. Advance per-listener ducking envelope into scratch buffer.
            let apply_ducking = !duck_settled;
            if apply_ducking {
                listener
                    .duck_envelope
                    .fill_frame(priority_active, duck_scratch);
            }

            // 4. Sum all speakers S != L with smooth per-sample linear gain
            //    ramps and per-sample ducking (non-priority speakers only).
            listener.output_buf.fill(0.0);
            let mut split_speaker_contributed_nonzero = false;

            for (speaker_id, spk) in speakers {
                if speaker_id == listener_id {
                    continue;
                }
                let cfg = listener.effective_config(speaker_id);
                let target_gain = cfg.effective_target_gain();
                let start_gain = if let Some(slot) = listener.speaker_gains.get_mut(speaker_id) {
                    let prev = *slot;
                    *slot = target_gain;
                    prev
                } else {
                    target_gain
                };

                let has_audio = spk.has_frame && !spk.is_silent;
                if !has_audio || (start_gain == 0.0 && target_gain == 0.0) {
                    continue;
                }

                if cfg.split && start_gain > 0.0 {
                    // This tick still carries the fade-out ramp tail of a
                    // newly split speaker; defer advancing applied_revision
                    // until the next tick whose output has strictly zero
                    // contribution from all split speakers.
                    split_speaker_contributed_nonzero = true;
                }

                let is_priority = priority_speakers.contains(speaker_id);
                let spk_frame = &spk.frame;
                let out_buf = &mut listener.output_buf;

                if !apply_ducking || is_priority {
                    if start_gain == target_gain {
                        let g = target_gain;
                        for (out, &sample) in out_buf.iter_mut().zip(spk_frame.iter()) {
                            *out += sample * g;
                        }
                    } else {
                        for frame_idx in 0..FRAMES_PER_CHANNEL {
                            let g = linear_ramp_gain(start_gain, target_gain, frame_idx);
                            let idx = frame_idx * 2;
                            out_buf[idx] += spk_frame[idx] * g;
                            out_buf[idx + 1] += spk_frame[idx + 1] * g;
                        }
                    }
                } else if start_gain == target_gain {
                    let g = target_gain;
                    for frame_idx in 0..FRAMES_PER_CHANNEL {
                        let eff = g * duck_scratch[frame_idx];
                        let idx = frame_idx * 2;
                        out_buf[idx] += spk_frame[idx] * eff;
                        out_buf[idx + 1] += spk_frame[idx + 1] * eff;
                    }
                } else {
                    for frame_idx in 0..FRAMES_PER_CHANNEL {
                        let g = linear_ramp_gain(start_gain, target_gain, frame_idx)
                            * duck_scratch[frame_idx];
                        let idx = frame_idx * 2;
                        out_buf[idx] += spk_frame[idx] * g;
                        out_buf[idx + 1] += spk_frame[idx + 1] * g;
                    }
                }
            }

            // 5. Apply C1 soft-clipping limiter to the final stereo bus.
            for sample in listener.output_buf.iter_mut() {
                *sample = soft_clip_limiter(*sample);
            }

            listener.last_output_silent = false;
            if !split_speaker_contributed_nonzero {
                listener.applied_revision = listener.target_revision;
            }
        }

        // 6. Consume speaker frames: any missing frame next tick is treated as
        //    silence for that tick only.
        for spk in self.speakers.values_mut() {
            spk.clear_frame();
        }

        TickResult { room: self }
    }
}

fn normalize_prefs(
    prefs: BTreeMap<String, SpeakerMixConfig>,
) -> Result<BTreeMap<String, SpeakerMixConfig>, MixerError> {
    let mut normalized = BTreeMap::new();
    for (speaker, cfg) in prefs {
        let norm = cfg.normalized(&speaker)?;
        normalized.insert(speaker, norm);
    }
    Ok(normalized)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::dsp::DUCKING_TARGET_GAIN;

    fn const_stereo(val: f32) -> [f32; INTERLEAVED_SAMPLES] {
        [val; INTERLEAVED_SAMPLES]
    }

    fn prefs_one(speaker: &str, cfg: SpeakerMixConfig) -> BTreeMap<String, SpeakerMixConfig> {
        let mut map = BTreeMap::new();
        map.insert(speaker.to_string(), cfg);
        map
    }

    #[test]
    fn mix_minus_three_speakers_plus_passive_listener() {
        let mut room = MixerRoom::new();
        for id in ["A", "B", "C"] {
            room.add_speaker(id);
            room.add_listener(id);
        }
        // Passive listener (not a speaker).
        room.add_listener("L");

        // Distinct constant amplitudes whose pairwise sums stay strictly inside
        // the linear limiter region (<= 0.8).
        room.push_speaker_frame("A", &const_stereo(0.1)).unwrap();
        room.push_speaker_frame("B", &const_stereo(0.2)).unwrap();
        room.push_speaker_frame("C", &const_stereo(0.4)).unwrap();

        let out = room.tick();
        let a = out.get("A").unwrap();
        let b = out.get("B").unwrap();
        let c = out.get("C").unwrap();
        let l = out.get("L").unwrap();

        assert!(!a.is_silence());
        assert!(!b.is_silence());
        assert!(!c.is_silence());
        assert!(!l.is_silence());

        // A hears B + C = 0.6 (never A).
        assert!((a.samples()[0] - 0.6).abs() < 1e-6);
        assert!((a.samples()[INTERLEAVED_SAMPLES - 1] - 0.6).abs() < 1e-6);
        // B hears A + C = 0.5 (never B).
        assert!((b.samples()[0] - 0.5).abs() < 1e-6);
        // C hears A + B = 0.3 (never C).
        assert!((c.samples()[0] - 0.3).abs() < 1e-6);
        // Passive listener L hears A + B + C = 0.7.
        assert!((l.samples()[0] - 0.7).abs() < 1e-6);

        // Single speaker who is also a listener never hears themselves.
        let mut solo = MixerRoom::new();
        solo.add_speaker("self");
        solo.add_listener("self");
        solo.push_speaker_frame("self", &const_stereo(0.5)).unwrap();
        let solo_out = solo.tick();
        assert!(solo_out.get("self").unwrap().is_silence());
    }

    #[test]
    fn gain_clamping_non_finite_rejection_smooth_ramp_and_mute() {
        let mut room = MixerRoom::new();
        room.add_speaker("bob");
        room.add_listener("alice");

        // Reject NaN, +Inf, -Inf atomically.
        for bad in [f32::NAN, f32::INFINITY, f32::NEG_INFINITY] {
            let err = room
                .set_preferences(
                    "alice",
                    1,
                    prefs_one(
                        "bob",
                        SpeakerMixConfig {
                            volume: bad,
                            muted: false,
                            split: false,
                        },
                    ),
                )
                .unwrap_err();
            assert_eq!(
                err,
                MixerError::NonFiniteGain {
                    speaker: "bob".to_string()
                }
            );
        }

        // Baseline tick at default gain 1.0 with amplitude 0.2 (so 3.0 * 0.2 = 0.6 <= 0.8 knee).
        room.push_speaker_frame("bob", &const_stereo(0.2)).unwrap();
        let base = room.tick();
        let last_prev = base.get("alice").unwrap().samples()[INTERLEAVED_SAMPLES - 1];
        assert!((last_prev - 0.2).abs() < 1e-6);

        // Gain above 3.0 clamps to 3.0 and ramps monotonically from 1.0 -> 3.0.
        room.set_preferences(
            "alice",
            2,
            prefs_one(
                "bob",
                SpeakerMixConfig {
                    volume: 5.0, // clamped to 3.0
                    muted: false,
                    split: false,
                },
            ),
        )
        .unwrap();

        room.push_speaker_frame("bob", &const_stereo(0.2)).unwrap();
        let ramp_out = room.tick();
        let samples = ramp_out.get("alice").unwrap().samples();

        // Check no step discontinuity at frame boundary.
        let expected_step = 0.2 * (3.0 - 1.0) / (FRAMES_PER_CHANNEL as f32);
        let boundary_delta = (samples[0] - last_prev).abs();
        assert!(
            boundary_delta <= expected_step * 1.1,
            "frame boundary discontinuity: delta={boundary_delta}, expected_step={expected_step}"
        );

        // Strictly monotonic ramp across all 960 stereo frames with bounded adjacent delta.
        let mut prev_l = last_prev;
        for frame_idx in 0..FRAMES_PER_CHANNEL {
            let l = samples[2 * frame_idx];
            let r = samples[2 * frame_idx + 1];
            assert!((l - r).abs() < 1e-6);
            assert!(
                l > prev_l,
                "ramp not strictly increasing at frame {frame_idx}: prev={prev_l}, cur={l}"
            );
            assert!(
                (l - prev_l) <= expected_step * 1.1,
                "step too large at frame {frame_idx}: delta={}",
                l - prev_l
            );
            prev_l = l;
        }
        assert!(
            (samples[INTERLEAVED_SAMPLES - 1] - 0.6).abs() < 1e-5,
            "expected clamped 3.0 * 0.2 = 0.6 at end of ramp, got {}",
            samples[INTERLEAVED_SAMPLES - 1]
        );

        // Negative gain clamps to 0.0.
        room.set_preferences(
            "alice",
            3,
            prefs_one(
                "bob",
                SpeakerMixConfig {
                    volume: -2.0,
                    muted: false,
                    split: false,
                },
            ),
        )
        .unwrap();
        room.push_speaker_frame("bob", &const_stereo(0.2)).unwrap();
        let neg_out = room.tick();
        assert_eq!(
            neg_out.get("alice").unwrap().samples()[INTERLEAVED_SAMPLES - 1],
            0.0
        );

        // Restore to 1.0 then mute: mute removes speaker with smooth monotonic ramp to 0.0.
        room.set_preferences("alice", 4, BTreeMap::new()).unwrap();
        room.push_speaker_frame("bob", &const_stereo(0.2)).unwrap();
        let _ = room.tick();
        room.push_speaker_frame("bob", &const_stereo(0.2)).unwrap();
        let steady = room.tick();
        let pre_mute = steady.get("alice").unwrap().samples()[INTERLEAVED_SAMPLES - 1];
        assert!((pre_mute - 0.2).abs() < 1e-6);

        room.set_preferences(
            "alice",
            5,
            prefs_one(
                "bob",
                SpeakerMixConfig {
                    volume: 1.0,
                    muted: true,
                    split: false,
                },
            ),
        )
        .unwrap();
        room.push_speaker_frame("bob", &const_stereo(0.2)).unwrap();
        let mute_out = room.tick();
        let m_samples = mute_out.get("alice").unwrap().samples();
        let mut prev_m = pre_mute;
        for frame_idx in 0..FRAMES_PER_CHANNEL {
            let l = m_samples[2 * frame_idx];
            assert!(
                l < prev_m,
                "mute ramp not strictly decreasing at {frame_idx}"
            );
            assert!((prev_m - l) <= (0.2 / FRAMES_PER_CHANNEL as f32) * 1.1);
            prev_m = l;
        }
        assert_eq!(m_samples[INTERLEAVED_SAMPLES - 1], 0.0);
    }

    #[test]
    fn split_out_revision_ack_refold_and_isolation() {
        let mut room = MixerRoom::new();
        room.add_speaker("bob");
        room.add_speaker("carol");
        room.add_listener("alice");
        room.add_listener("dave");

        // Warm up at revision 1 with bob + carol audible.
        room.set_preferences("alice", 1, BTreeMap::new()).unwrap();
        room.push_speaker_frame("bob", &const_stereo(0.3)).unwrap();
        room.push_speaker_frame("carol", &const_stereo(0.2))
            .unwrap();
        let out0 = room.tick();
        assert_eq!(out0.applied_revision("alice"), Some(1));
        assert!((out0.get("alice").unwrap().samples()[0] - 0.5).abs() < 1e-6);
        assert!((out0.get("dave").unwrap().samples()[0] - 0.5).abs() < 1e-6);

        // Split bob out for alice at revision 2.
        assert!(room
            .set_preferences(
                "alice",
                2,
                prefs_one(
                    "bob",
                    SpeakerMixConfig {
                        volume: 1.5,
                        muted: false,
                        split: true,
                    },
                ),
            )
            .unwrap());
        // Revision has NOT advanced before tick.
        assert_eq!(room.applied_revision("alice"), Some(1));

        // Older revision is ignored.
        assert!(!room.set_preferences("alice", 1, BTreeMap::new()).unwrap());
        assert_eq!(room.target_revision("alice"), Some(2));

        // Tick 1 (ramp-down tick): bob's contribution ramps monotonically from
        // 0.3 down to exact 0.0 at sample 959, leaving only carol (0.2) at end.
        room.push_speaker_frame("bob", &const_stereo(0.3)).unwrap();
        room.push_speaker_frame("carol", &const_stereo(0.2))
            .unwrap();
        let out1 = room.tick();
        let alice1 = out1.get("alice").unwrap().samples();
        let mut prev = 0.5_f32;
        for frame_idx in 0..FRAMES_PER_CHANNEL {
            let v = alice1[2 * frame_idx];
            assert!(
                v < prev,
                "split ramp not monotonically decreasing at {frame_idx}"
            );
            prev = v;
        }
        assert!(
            (alice1[INTERLEAVED_SAMPLES - 1] - 0.2).abs() < 1e-6,
            "bob's contribution must reach exact 0.0 by end of tick 1"
        );
        // Tick 1 still carried bob's fade-out tail, so applied_revision has NOT
        // advanced to 2 yet (prevents premature raw subscription / double audio).
        assert_eq!(out1.applied_revision("alice"), Some(1));
        // Dave's mix is completely unaffected.
        assert!((out1.get("dave").unwrap().samples()[0] - 0.5).abs() < 1e-6);

        // Tick 2: first tick whose output has strictly zero contribution from bob.
        room.push_speaker_frame("bob", &const_stereo(0.3)).unwrap();
        room.push_speaker_frame("carol", &const_stereo(0.2))
            .unwrap();
        let out2 = room.tick();
        let alice2 = out2.get("alice").unwrap().samples();
        for &s in alice2.iter() {
            assert!((s - 0.2).abs() < 1e-6, "bob leaked after split: {s}");
        }
        // Now applied_revision advances to 2!
        assert_eq!(out2.applied_revision("alice"), Some(2));
        // Dave still hears bob + carol.
        assert!((out2.get("dave").unwrap().samples()[0] - 0.5).abs() < 1e-6);

        // Re-fold: split becomes false with configured volume 1.5 -> ramps smoothly
        // from 0.0 to 1.5 * 0.3 = 0.45 (+ carol 0.2 = 0.65) within one tick.
        room.set_preferences(
            "alice",
            3,
            prefs_one(
                "bob",
                SpeakerMixConfig {
                    volume: 1.5,
                    muted: false,
                    split: false,
                },
            ),
        )
        .unwrap();
        room.push_speaker_frame("bob", &const_stereo(0.3)).unwrap();
        room.push_speaker_frame("carol", &const_stereo(0.2))
            .unwrap();
        let out3 = room.tick();
        let alice3 = out3.get("alice").unwrap().samples();
        let mut prev_up = 0.2_f32;
        for frame_idx in 0..FRAMES_PER_CHANNEL {
            let v = alice3[2 * frame_idx];
            assert!(
                v > prev_up,
                "re-fold ramp not monotonically increasing at {frame_idx}"
            );
            prev_up = v;
        }
        assert!((alice3[INTERLEAVED_SAMPLES - 1] - 0.65).abs() < 1e-5);
        assert_eq!(out3.applied_revision("alice"), Some(3));
    }

    #[test]
    fn priority_speaker_ducking_and_exclusions() {
        let mut room = MixerRoom::new();
        room.add_speaker("prio");
        room.add_speaker("normal");
        room.add_listener("prio");
        room.add_listener("listener");
        room.add_listener("muted_prio");
        room.add_listener("split_prio");
        room.set_priority_speakers(["prio"]);

        // Configure muted_prio and split_prio before audio starts.
        room.set_preferences(
            "muted_prio",
            1,
            prefs_one(
                "prio",
                SpeakerMixConfig {
                    volume: 1.0,
                    muted: true,
                    split: false,
                },
            ),
        )
        .unwrap();
        room.set_preferences(
            "split_prio",
            1,
            prefs_one(
                "prio",
                SpeakerMixConfig {
                    volume: 1.0,
                    muted: false,
                    split: true,
                },
            ),
        )
        .unwrap();
        // Settle initial gains via one silent tick.
        let _ = room.tick();

        // Priority speaker below -40 dBFS (0.005 < 0.01) does NOT trigger ducking.
        room.push_speaker_frame("prio", &const_stereo(0.005))
            .unwrap();
        room.push_speaker_frame("normal", &const_stereo(0.2))
            .unwrap();
        let below = room.tick();
        assert!(
            (below.get("listener").unwrap().samples()[INTERLEAVED_SAMPLES - 1] - 0.205).abs()
                < 1e-5
        );

        // Priority speaker above -40 dBFS (0.1 >= 0.01):
        // - `listener` ducks `normal` smoothly toward 0.25 * 0.2 = 0.05 while keeping `prio` at 0.1 (total 0.15).
        // - `prio` does not hear themselves (S != L) and does NOT duck `normal` (hears 0.2).
        // - `muted_prio` has prio muted -> NO ducking (hears 0.2).
        // - `split_prio` has prio split -> NO ducking (hears 0.2).
        room.push_speaker_frame("prio", &const_stereo(0.1)).unwrap();
        room.push_speaker_frame("normal", &const_stereo(0.2))
            .unwrap();
        let attack = room.tick();
        let l_attack = attack.get("listener").unwrap().samples();
        // Smooth attack (starts near 0.3, monotonically decreases to 0.1 + 0.25*0.2 = 0.15).
        assert!(l_attack[0] > 0.29);
        for frame_idx in 1..FRAMES_PER_CHANNEL {
            assert!(l_attack[2 * frame_idx] <= l_attack[2 * (frame_idx - 1)]);
        }
        assert!(
            (l_attack[INTERLEAVED_SAMPLES - 1] - (0.1 + 0.2 * DUCKING_TARGET_GAIN)).abs() < 1e-5
        );
        // Priority speaker itself is never ducked and hears normal at full 0.2.
        assert!(
            (attack.get("prio").unwrap().samples()[INTERLEAVED_SAMPLES - 1] - 0.2).abs() < 1e-5
        );
        // Muted/split listeners do NOT experience ducking.
        assert!(
            (attack.get("muted_prio").unwrap().samples()[INTERLEAVED_SAMPLES - 1] - 0.2).abs()
                < 1e-5
        );
        assert!(
            (attack.get("split_prio").unwrap().samples()[INTERLEAVED_SAMPLES - 1] - 0.2).abs()
                < 1e-5
        );

        // Priority speaker stops -> smooth release over ~250 ms back to 0.2.
        room.push_speaker_frame("normal", &const_stereo(0.2))
            .unwrap();
        let rel1 = room.tick();
        let r1 = rel1.get("listener").unwrap().samples();
        assert!(r1[0] < 0.06);
        assert!(r1[INTERLEAVED_SAMPLES - 1] > 0.055 && r1[INTERLEAVED_SAMPLES - 1] < 0.1);
        for frame_idx in 1..FRAMES_PER_CHANNEL {
            assert!(r1[2 * frame_idx] >= r1[2 * (frame_idx - 1)]);
        }

        // After 12 more release ticks (total 260 ms), fully released back to 0.2.
        for _ in 0..12 {
            room.push_speaker_frame("normal", &const_stereo(0.2))
                .unwrap();
            let _ = room.tick();
        }
        room.push_speaker_frame("normal", &const_stereo(0.2))
            .unwrap();
        let released = room.tick();
        assert!(
            (released.get("listener").unwrap().samples()[INTERLEAVED_SAMPLES - 1] - 0.2).abs()
                < 1e-5
        );
    }

    #[test]
    fn silence_fast_path_single_sample_wakeup_and_missing_frame_isolation() {
        let mut room = MixerRoom::new();
        room.add_speaker("bob");
        room.add_listener("alice");

        // Missing inputs with settled gains -> Silence fast path (exact zero frame).
        let out_missing = room.tick();
        let alice = out_missing.get("alice").unwrap();
        assert!(alice.is_silence());
        assert!(alice.samples().iter().all(|&s| s == 0.0));

        // Explicit digital silence frame -> still Silence fast path.
        room.push_speaker_frame("bob", &const_stereo(0.0)).unwrap();
        let out_zero = room.tick();
        assert!(out_zero.get("alice").unwrap().is_silence());

        // Single non-silent sample switches back to the mixing path.
        let mut one_sample = [0.0_f32; INTERLEAVED_SAMPLES];
        one_sample[500] = 0.001;
        room.push_speaker_frame("bob", &one_sample).unwrap();
        let out_active = room.tick();
        assert!(!out_active.get("alice").unwrap().is_silence());
        assert!((out_active.get("alice").unwrap().samples()[500] - 0.001).abs() < 1e-6);

        // One-tick missing frame returns silence for that tick only...
        let out_drop = room.tick();
        assert!(out_drop.get("alice").unwrap().is_silence());

        // ...and does not affect later ticks.
        room.push_speaker_frame("bob", &const_stereo(0.25)).unwrap();
        let out_recovered = room.tick();
        assert!(!out_recovered.get("alice").unwrap().is_silence());
        assert!((out_recovered.get("alice").unwrap().samples()[0] - 0.25).abs() < 1e-6);
    }

    #[test]
    fn nan_and_inf_inputs_are_sanitized_and_mono_is_upmixed() {
        let mut room = MixerRoom::new();
        room.add_speaker("bad");
        room.add_speaker("mono");
        room.add_listener("alice");

        let mut bad_frame = [0.0_f32; INTERLEAVED_SAMPLES];
        bad_frame[0] = f32::NAN;
        bad_frame[1] = f32::INFINITY;
        bad_frame[2] = f32::NEG_INFINITY;
        bad_frame[3] = 50.0;
        room.push_speaker_frame("bad", &bad_frame).unwrap();
        room.push_speaker_frame("mono", &[0.25_f32; FRAMES_PER_CHANNEL])
            .unwrap();

        let out = room.tick();
        let samples = out.get("alice").unwrap().samples();
        for &s in samples.iter() {
            assert!(s.is_finite());
            assert!((-1.0..=1.0).contains(&s));
        }
        // NaN / Inf replaced with 0.0 before mixing -> mono 0.25 survives cleanly.
        assert!((samples[0] - 0.25).abs() < 1e-6);
        assert!((samples[1] - 0.25).abs() < 1e-6);
        assert!((samples[2] - 0.25).abs() < 1e-6);
        // 50.0 + 0.25 soft-clipped strictly inside [-1.0, 1.0].
        assert!(samples[3] > 0.99 && samples[3] <= 1.0);
    }
}
