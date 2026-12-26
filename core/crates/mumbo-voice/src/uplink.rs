//! Per-path microphone budget. The native SDK accepts an audio bitrate at
//! publication, so observations never change capture or user preferences.
use std::collections::VecDeque;
use std::time::{Duration, Instant};

use crate::{AudioProfile, AudioPublishParams, VoiceMediaOptions};

const WINDOW: Duration = Duration::from_secs(60);
const MAX_GAP: Duration = Duration::from_secs(15);
const SPEECH_FLOOR: u64 = 16_000;

#[derive(Clone, Copy)]
pub(crate) struct Report {
    pub ssrc: u32,
    pub timestamp_us: i64,
    pub sent: u64,
    pub loss: f64,
    pub rtt: f64,
}

#[derive(Default)]
pub(crate) struct SpeechUplink {
    previous: Option<(Report, Instant)>,
    rtts: VecDeque<(Instant, f64)>,
    bad: u8,
    good: u8,
    limit: Option<(u64, Instant)>,
}

impl SpeechUplink {
    /// Retain only the short-lived budget across a pause or same-path republish.
    pub fn reset_feedback(&mut self) {
        self.previous = None;
        self.rtts.clear();
        self.bad = 0;
        self.good = 0;
    }

    pub fn eligible(options: &VoiceMediaOptions) -> bool {
        !options.hi_res_audio
            && options.audio_profile == AudioProfile::Voice
            && options
                .audio_preset
                .as_ref()
                .is_none_or(|p| p.profile == AudioProfile::Voice && !p.stereo)
    }

    pub fn publish_params(&self, options: &VoiceMediaOptions, now: Instant) -> AudioPublishParams {
        let mut params = AudioPublishParams::from_media_options(options);
        if let Some((limit, at)) = self.limit {
            if Self::eligible(options) && now.duration_since(at) < WINDOW {
                params.max_bitrate_bps = params.max_bitrate_bps.min(limit);
            }
        }
        params
    }

    pub fn observe(&mut self, options: &VoiceMediaOptions, report: Option<Report>, now: Instant) {
        if !Self::eligible(options) {
            *self = Self::default();
            return;
        }
        let Some(sample) = report.filter(|s| {
            s.timestamp_us > 0 && (0.0..=1.0).contains(&s.loss) && s.rtt.is_finite() && s.rtt > 0.0
        }) else {
            self.reset_feedback();
            return;
        };
        if let Some((prev, _)) = self.previous {
            if prev.ssrc == sample.ssrc && sample.timestamp_us <= prev.timestamp_us {
                return;
            }
        }
        let baseline_only = self.previous.is_none_or(|(prev, at)| {
            sample.ssrc != prev.ssrc
                || now.duration_since(at) > MAX_GAP
                || sample.timestamp_us - prev.timestamp_us > MAX_GAP.as_micros() as i64
                || sample.sent.saturating_sub(prev.sent) < 20
        });
        if baseline_only {
            self.reset_feedback();
        }
        self.previous = Some((sample, now));
        self.rtts
            .retain(|(at, _)| now.duration_since(*at) <= WINDOW);
        self.rtts.push_back((now, sample.rtt));
        if baseline_only {
            return;
        }

        let baseline = self
            .rtts
            .iter()
            .map(|(_, rtt)| *rtt)
            .fold(sample.rtt, f64::min);
        let excess = sample.rtt - baseline;
        self.bad = if sample.loss >= 0.05 && excess >= 0.060 {
            self.bad + 1
        } else {
            0
        };
        self.good = if sample.loss <= 0.02 && excess <= 0.030 {
            self.good + 1
        } else {
            0
        };
        let ceiling = AudioPublishParams::from_media_options(options).max_bitrate_bps;
        let current = self.publish_params(options, now).max_bitrate_bps;
        let next = if self.bad >= 2 {
            self.bad = 0;
            (current / 2).max(SPEECH_FLOOR).min(ceiling)
        } else if self.good >= 4 {
            self.good = 0;
            (current * 3).div_ceil(2).min(ceiling)
        } else {
            return;
        };
        self.limit = (next < ceiling).then_some((next, now));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn sample(n: u64, loss: f64, rtt: f64) -> Report {
        Report {
            ssrc: 1,
            timestamp_us: (n * 2_000_000) as i64,
            sent: n * 100,
            loss,
            rtt,
        }
    }

    #[test]
    fn only_fresh_loss_with_excess_rtt_reduces_speech_then_recovers_in_steps() {
        let options = VoiceMediaOptions {
            target_bitrate_bps: Some(128_000),
            ..Default::default()
        };
        let start = Instant::now();
        let mut uplink = SpeechUplink::default();
        let mut poll = |n, loss, rtt| {
            let at = start + Duration::from_secs(n * 2);
            uplink.observe(&options, Some(sample(n, loss, rtt)), at);
            uplink.publish_params(&options, at).max_bitrate_bps
        };
        for n in 1..=3 {
            assert_eq!(poll(n, 0.2, 0.04), 128_000);
        }
        for n in [4, 4, 3] {
            assert_eq!(poll(n, 0.1, 0.21), 128_000);
        }
        assert_eq!(poll(5, 0.1, 0.21), 64_000);
        assert_eq!(poll(6, 0.1, 0.21), 64_000);
        assert_eq!(poll(7, 0.1, 0.21), 32_000);
        for n in 8..=10 {
            assert_eq!(poll(n, 0.0, 0.04), 32_000);
        }
        assert_eq!(poll(11, 0.03, 0.04), 32_000);
        let rates: Vec<_> = (12..=27).map(|n| poll(n, 0.0, 0.04)).collect();
        assert_eq!(
            rates.chunks(4).map(|s| s[3]).collect::<Vec<_>>(),
            [48_000, 72_000, 108_000, 128_000]
        );
        assert_eq!(options.target_bitrate_bps, Some(128_000));
    }

    #[test]
    fn pending_budget_is_temporary_and_respects_room_and_music_settings() {
        let mut options = VoiceMediaOptions::default();
        let mut uplink = SpeechUplink::default();
        let now = Instant::now();
        for n in 1..=9 {
            let r = if n == 1 {
                sample(n, 0.0, 0.04)
            } else {
                sample(n, 0.1, 0.21)
            };
            uplink.observe(&options, Some(r), now);
        }
        uplink.reset_feedback();
        assert_eq!(uplink.publish_params(&options, now).max_bitrate_bps, 16_000);
        assert_eq!(
            uplink
                .publish_params(&options, now + WINDOW)
                .max_bitrate_bps,
            128_000
        );
        options.hi_res_audio = true;
        assert_eq!(
            uplink.publish_params(&options, now).max_bitrate_bps,
            128_000
        );
        options.hi_res_audio = false;
        options.audio_profile = AudioProfile::MusicHiFi;
        assert_eq!(
            uplink.publish_params(&options, now).max_bitrate_bps,
            256_000
        );
        options.audio_profile = AudioProfile::LowBandwidth;
        let mut preset = options.audio_profile.preset();
        preset.max_bitrate_bps = 128_000;
        options.audio_preset = Some(preset);
        assert_eq!(uplink.publish_params(&options, now).max_bitrate_bps, 12_000);
    }

    #[test]
    fn missing_feedback_gaps_dtx_and_sender_changes_break_streaks() {
        let now = Instant::now();
        let options = VoiceMediaOptions::default();
        for invalid in [
            None,
            Some(sample(3, f64::NAN, 0.2)),
            Some(sample(3, 0.1, 0.0)),
            Some(Report {
                sent: 202,
                ..sample(3, 0.1, 0.2)
            }),
            Some(Report {
                ssrc: 2,
                ..sample(3, 0.1, 0.2)
            }),
            Some(sample(14, 0.1, 0.2)),
        ] {
            let mut uplink = SpeechUplink::default();
            uplink.observe(&options, Some(sample(1, 0.0, 0.04)), now);
            uplink.observe(&options, Some(sample(2, 0.1, 0.2)), now);
            uplink.observe(&options, invalid, now);
            assert!(uplink.limit.is_none());
        }
    }
}
