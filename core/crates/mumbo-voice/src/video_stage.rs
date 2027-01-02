//! Opt-in video stage, RGBA8888 frame staging buffer, independent screen-audio
//! volume policy, and local screen-share publishing support for `mumbo-voice`.
//!
//! Pure-Rust state management, frame buffering, preset validation, volume
//! clamping, and redaction helpers are always compiled with zero heavy
//! dependencies so default CI builds (`--no-default-features`) remain fast and
//! offline-testable.
//!
//! LiveKit SDK video subscription (`NativeVideoStream`), YUV conversion
//! (`VideoFormatType::ABGR` / `libyuv::I420ToABGR` -> tightly packed `[R, G, B, A]`),
//! and local screen-share publishing (`DesktopCapturer` + `NativeVideoSource`)
//! are strictly gated behind `#[cfg(feature = "livekit")]`.

use std::collections::{BTreeMap, HashMap, HashSet};

use serde::{Deserialize, Serialize};

use crate::VoiceError;

/// Maximum number of concurrently subscribed remote video tracks per channel.
pub const MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS: usize = 2;
/// Maximum decoded video frame width retained in the RGBA staging buffer.
pub const MAX_VIDEO_WIDTH: u32 = 1920;
/// Maximum decoded video frame height retained in the RGBA staging buffer.
pub const MAX_VIDEO_HEIGHT: u32 = 1080;
/// Screen-share audio volume threshold at or below which the remote audio track
/// is hard-muted via `RemoteAudioTrack::disable()`.
pub const SCREEN_AUDIO_MUTE_THRESHOLD: f32 = 0.001;
/// Honest backend identifier reported in `screen_audio_tracks[].volume_backend`.
///
/// `livekit = 0.15.0` / `libwebrtc = 0.5.2` expose only binary
/// `enable()` / `disable()` on `RemoteAudioTrack` (no per-track playout
/// `set_volume`), so continuous playout attenuation under WebRTC ADM awaits a
/// decoupled software audio output sink or a future `webrtc-sys`
/// `AudioSource::SetVolume` binding.
pub const SCREEN_AUDIO_VOLUME_BACKEND: &str = "hard_mute_and_software_gain_pending";

/// Maximum byte size of a single staged RGBA8888 frame (1920×1080×4).
pub const MAX_RGBA_FRAME_BYTES: usize =
    (MAX_VIDEO_WIDTH as usize) * (MAX_VIDEO_HEIGHT as usize) * 4;

const MAX_STAGE_ERROR_LEN: usize = 256;

/// Errors produced by [`VideoStageController`] and [`RgbaFrameBuffer`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VideoStageError {
    /// Subscription limit exceeded (maps to `MUMBO_VOICE_ERR_LIMIT = -8`).
    LimitExceeded(String),
    /// Caller buffer is smaller than `height * stride`
    /// (maps to `MUMBO_VOICE_ERR_BUFFER_TOO_SMALL = -9`).
    BufferTooSmall {
        width: u32,
        height: u32,
        stride: u32,
    },
    /// No unread frame is currently available (maps to `MUMBO_VOICE_NO_FRAME = 1`).
    NoFrame,
    /// Invalid argument or policy refusal (maps to `MUMBO_VOICE_ERR_INVALID_ARG = -6`).
    InvalidArg(String),
    /// JSON parsing or serialization error (maps to `MUMBO_VOICE_ERR_JSON = -3`).
    Json(String),
    /// Transport, disconnect, or capture backend error
    /// (maps to `MUMBO_VOICE_ERR_TRANSPORT = -4`).
    Transport(String),
}

impl std::fmt::Display for VideoStageError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::LimitExceeded(msg) => write!(f, "{msg}"),
            Self::BufferTooSmall {
                width,
                height,
                stride,
            } => write!(
                f,
                "video frame buffer too small for {width}x{height} (stride {stride})"
            ),
            Self::NoFrame => write!(f, "no new video frame available"),
            Self::InvalidArg(msg) => write!(f, "{msg}"),
            Self::Json(msg) => write!(f, "{msg}"),
            Self::Transport(msg) => write!(f, "{msg}"),
        }
    }
}

impl std::error::Error for VideoStageError {}

/// Supported local screen-share publishing presets.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub enum ScreenSharePreset {
    #[default]
    #[serde(rename = "720p30")]
    P720Fps30,
    #[serde(rename = "1080p60")]
    P1080Fps60,
}

impl ScreenSharePreset {
    /// Returns the wire identifier (`"720p30"` or `"1080p60"`).
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::P720Fps30 => "720p30",
            Self::P1080Fps60 => "1080p60",
        }
    }

    /// Target capture/publish width in pixels.
    pub const fn width(self) -> u32 {
        match self {
            Self::P720Fps30 => 1280,
            Self::P1080Fps60 => 1920,
        }
    }

    /// Target capture/publish height in pixels.
    pub const fn height(self) -> u32 {
        match self {
            Self::P720Fps30 => 720,
            Self::P1080Fps60 => 1080,
        }
    }

    /// Target frame rate in frames per second.
    pub const fn fps(self) -> u32 {
        match self {
            Self::P720Fps30 => 30,
            Self::P1080Fps60 => 60,
        }
    }

    /// Target maximum bitrate in bits per second.
    pub const fn max_bitrate_bps(self) -> u64 {
        match self {
            Self::P720Fps30 => 2_500_000,
            Self::P1080Fps60 => 6_000_000,
        }
    }

    /// Parses a wire preset name strictly.
    pub fn parse(raw: &str) -> Result<Self, VoiceError> {
        match raw.trim() {
            "720p30" => Ok(Self::P720Fps30),
            "1080p60" => Ok(Self::P1080Fps60),
            other => Err(VoiceError::Unsupported(format!(
                "unsupported screen share preset: {other}"
            ))),
        }
    }
}

/// Optional JSON configuration passed to `mumbo_voice_set_screen_share_enabled`.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(default)]
pub struct ScreenSharePublishConfig {
    pub preset: ScreenSharePreset,
    pub include_cursor: bool,
    pub source_id: Option<u64>,
}

impl ScreenSharePublishConfig {
    /// Parses an optional JSON payload (`None` or empty returns the default
    /// `720p30` config with `include_cursor: false` and `source_id: None`).
    pub fn parse_json(raw: Option<&str>) -> Result<Self, VideoStageError> {
        let Some(text) = raw else {
            return Ok(Self::default());
        };
        let trimmed = text.trim();
        if trimmed.is_empty() {
            return Ok(Self::default());
        }
        serde_json::from_str::<Self>(trimmed).map_err(|err| {
            VideoStageError::Json(format!("invalid screen share preset_json: {err}"))
        })
    }
}

/// Snapshot of local screen-share publishing state.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LocalScreenShareState {
    pub enabled: bool,
    pub preset: ScreenSharePreset,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub max_bitrate_bps: u64,
    pub track_sid: Option<String>,
    pub last_error: Option<String>,
}

impl Default for LocalScreenShareState {
    fn default() -> Self {
        Self::from_preset(ScreenSharePreset::default())
    }
}

impl LocalScreenShareState {
    /// Constructs a disabled state populated with `preset` metrics.
    pub fn from_preset(preset: ScreenSharePreset) -> Self {
        Self {
            enabled: false,
            preset,
            width: preset.width(),
            height: preset.height(),
            fps: preset.fps(),
            max_bitrate_bps: preset.max_bitrate_bps(),
            track_sid: None,
            last_error: None,
        }
    }
}

/// Wire source label for remote video tracks.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LiveVideoTrackSource {
    ScreenShare,
    Camera,
    Unknown,
}

/// Dual-track origin classification for remote video tracks.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LiveVideoTrackOrigin {
    ClientScreenShare,
    WhipIngress,
    Camera,
}

/// Wire source label for independently controlled screen/WHIP audio tracks.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScreenAudioTrackSource {
    ScreenShareAudio,
    Unknown,
}

/// Redacted metadata for a discovered remote video track.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LiveVideoTrackInfo {
    pub track_sid: String,
    pub participant_identity: String,
    pub participant_name: String,
    pub source: LiveVideoTrackSource,
    pub origin: LiveVideoTrackOrigin,
    pub subscribed: bool,
    pub muted: bool,
    pub width: u32,
    pub height: u32,
    pub simulcasted: bool,
    pub has_frame: bool,
    pub last_timestamp_us: i64,
    pub dropped_frames: u64,
    pub paired_audio_track_sid: Option<String>,
    pub screen_audio_volume: f32,
}

/// Redacted metadata for a screen-share or WHIP audio track.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ScreenAudioTrackInfo {
    pub track_sid: String,
    pub participant_identity: String,
    pub source: ScreenAudioTrackSource,
    pub volume: f32,
    pub muted: bool,
    pub effective_enabled: bool,
    pub volume_backend: String,
}

/// Exact JSON snapshot returned by `mumbo_voice_live_tracks_json`.
///
/// Never contains JWTs, room join tokens, WHIP `stream_key` values, or private
/// endpoints.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LiveTracksSnapshot {
    pub max_concurrent_streams: usize,
    pub subscribed_video_count: usize,
    pub default_screen_audio_volume: f32,
    pub local_screen_share: LocalScreenShareState,
    pub video_tracks: Vec<LiveVideoTrackInfo>,
    pub screen_audio_tracks: Vec<ScreenAudioTrackInfo>,
    #[serde(default)]
    pub stream_split: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_node_id: Option<String>,
    #[serde(default = "default_stream_room_state")]
    pub stream_room_state: String,
}

fn default_stream_room_state() -> String {
    "disconnected".to_string()
}

/// Metadata returned when a frame is copied by [`RgbaFrameBuffer::poll_into`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct FrameCopyResult {
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub timestamp_us: i64,
}

/// Clamps screen-share audio volume to `[0.0, 1.0]`.
/// `NaN` and non-finite (`±inf`) inputs safely fall back to `1.0`.
#[inline]
pub fn clamp_screen_audio_volume(raw: f32) -> f32 {
    if !raw.is_finite() {
        1.0
    } else {
        raw.clamp(0.0, 1.0)
    }
}

/// Returns `true` when `volume` is at or below [`SCREEN_AUDIO_MUTE_THRESHOLD`].
#[inline]
pub fn is_screen_audio_hard_muted(volume: f32) -> bool {
    clamp_screen_audio_volume(volume) <= SCREEN_AUDIO_MUTE_THRESHOLD
}

/// Scales signed 16-bit PCM samples in place using clamped linear gain.
/// Gains `<= SCREEN_AUDIO_MUTE_THRESHOLD` silence the entire buffer.
pub fn apply_pcm_i16_gain(samples: &mut [i16], gain: f32) {
    let g = clamp_screen_audio_volume(gain);
    if g <= SCREEN_AUDIO_MUTE_THRESHOLD {
        samples.fill(0);
        return;
    }
    if (g - 1.0).abs() <= f32::EPSILON {
        return;
    }
    for sample in samples.iter_mut() {
        let scaled = (*sample as f32 * g).round();
        *sample = scaled.clamp(i16::MIN as f32, i16::MAX as f32) as i16;
    }
}

/// Computes aspect-ratio-preserving target dimensions bounded by
/// `(max_width, max_height)`. Frames already inside the bounds are returned
/// unchanged. Scaled dimensions are rounded to even integers (>= 2) for clean
/// I420 chroma alignment.
pub fn compute_scaled_dimensions(
    src_width: u32,
    src_height: u32,
    max_width: u32,
    max_height: u32,
) -> (u32, u32) {
    if src_width == 0 || src_height == 0 || max_width == 0 || max_height == 0 {
        return (0, 0);
    }
    if src_width <= max_width && src_height <= max_height {
        return (src_width, src_height);
    }
    let scale_w = (max_width as f64) / (src_width as f64);
    let scale_h = (max_height as f64) / (src_height as f64);
    let scale = scale_w.min(scale_h);

    let mut dst_w = ((src_width as f64) * scale).floor() as u32;
    let mut dst_h = ((src_height as f64) * scale).floor() as u32;

    if max_width >= 2 {
        dst_w = (dst_w & !1).max(2).min(max_width);
    } else {
        dst_w = 1;
    }
    if max_height >= 2 {
        dst_h = (dst_h & !1).max(2).min(max_height);
    } else {
        dst_h = 1;
    }
    (dst_w, dst_h)
}

/// Pure-Rust BT.601 limited-range I420 -> tightly-packed RGBA8888 (`[R, G, B, A]`)
/// reference converter for offline unit tests.
#[allow(clippy::too_many_arguments)]
pub fn i420_to_rgba8888_reference(
    src_y: &[u8],
    stride_y: u32,
    src_u: &[u8],
    stride_u: u32,
    src_v: &[u8],
    stride_v: u32,
    width: u32,
    height: u32,
    dst: &mut [u8],
    dst_stride: u32,
) -> Result<(), VideoStageError> {
    if width == 0 || height == 0 {
        return Err(VideoStageError::InvalidArg(
            "video dimensions must be non-zero".to_string(),
        ));
    }
    let row_bytes = width
        .checked_mul(4)
        .ok_or_else(|| VideoStageError::InvalidArg("video width overflow".to_string()))?;
    if dst_stride < row_bytes {
        return Err(VideoStageError::InvalidArg(
            "dst_stride smaller than width * 4".to_string(),
        ));
    }
    let dst_needed = (dst_stride as usize)
        .checked_mul(height as usize)
        .ok_or_else(|| VideoStageError::InvalidArg("dst size overflow".to_string()))?;
    if dst.len() < dst_needed {
        return Err(VideoStageError::BufferTooSmall {
            width,
            height,
            stride: dst_stride,
        });
    }
    let chroma_h = height.div_ceil(2) as usize;
    let chroma_w = width.div_ceil(2) as usize;
    if stride_y < width || stride_u < (chroma_w as u32) || stride_v < (chroma_w as u32) {
        return Err(VideoStageError::InvalidArg(
            "I420 source stride smaller than plane width".to_string(),
        ));
    }
    let y_needed = (stride_y as usize).saturating_mul(height as usize);
    let u_needed = (stride_u as usize).saturating_mul(chroma_h);
    let v_needed = (stride_v as usize).saturating_mul(chroma_h);
    if src_y.len() < y_needed || src_u.len() < u_needed || src_v.len() < v_needed {
        return Err(VideoStageError::InvalidArg(
            "I420 source plane buffer too small".to_string(),
        ));
    }

    for row in 0..(height as usize) {
        let y_row = &src_y[row * (stride_y as usize)..];
        let u_row = &src_u[(row / 2) * (stride_u as usize)..];
        let v_row = &src_v[(row / 2) * (stride_v as usize)..];
        let dst_row = &mut dst[row * (dst_stride as usize)..];
        for col in 0..(width as usize) {
            let y = (y_row[col] as i32 - 16).max(0);
            let u = u_row[col / 2] as i32 - 128;
            let v = v_row[col / 2] as i32 - 128;
            let c = 298 * y;
            let r = (c + 409 * v + 128) >> 8;
            let g = (c - 100 * u - 208 * v + 128) >> 8;
            let b = (c + 516 * u + 128) >> 8;
            let idx = col * 4;
            dst_row[idx] = r.clamp(0, 255) as u8;
            dst_row[idx + 1] = g.clamp(0, 255) as u8;
            dst_row[idx + 2] = b.clamp(0, 255) as u8;
            dst_row[idx + 3] = 255;
        }
    }
    Ok(())
}

/// Classifies a discovered video track into the dual-track watch/broadcast model.
pub fn classify_video_origin(
    source: LiveVideoTrackSource,
    participant_identity: &str,
) -> LiveVideoTrackOrigin {
    if source == LiveVideoTrackSource::Camera {
        return LiveVideoTrackOrigin::Camera;
    }
    let id_lower = participant_identity.to_ascii_lowercase();
    if id_lower.starts_with("whip")
        || id_lower.starts_with("ingress")
        || source == LiveVideoTrackSource::Unknown
    {
        LiveVideoTrackOrigin::WhipIngress
    } else {
        LiveVideoTrackOrigin::ClientScreenShare
    }
}

/// Sanitizes error strings before storing in `local_screen_share.last_error` so
/// JWTs, bearer tokens, WHIP stream keys, and private endpoints can never leak.
pub fn sanitize_stage_error(raw: &str) -> String {
    let mut out = raw.replace(['\r', '\n'], " ");
    for marker in ["eyJ", "Bearer ", "bearer "] {
        if let Some(pos) = out.find(marker) {
            let prefix = &out[..pos];
            out = format!("{prefix}[redacted]");
        }
    }
    for key in [
        "stream_key=",
        "streamKey=",
        "token=",
        "secret=",
        "password=",
        "api_secret=",
    ] {
        let mut search_from = 0usize;
        while let Some(rel) = out[search_from..].find(key) {
            let start = search_from + rel + key.len();
            let end = out[start..]
                .find(|c: char| c.is_whitespace() || c == '&' || c == ';' || c == '"' || c == '\'')
                .map(|off| start + off)
                .unwrap_or(out.len());
            out.replace_range(start..end, "[redacted]");
            search_from = start + "[redacted]".len();
            if search_from >= out.len() {
                break;
            }
        }
    }
    for scheme in ["wss://", "ws://", "https://", "http://"] {
        while let Some(pos) = out.find(scheme) {
            let end = out[pos..]
                .find(|c: char| c.is_whitespace() || c == '"' || c == '\'')
                .map(|off| pos + off)
                .unwrap_or(out.len());
            out.replace_range(pos..end, "[endpoint]");
        }
    }
    let trimmed = out.trim();
    if trimmed.chars().count() > MAX_STAGE_ERROR_LEN {
        trimmed.chars().take(MAX_STAGE_ERROR_LEN).collect()
    } else {
        trimmed.to_string()
    }
}

/// Bounded single-slot latest-frame RGBA8888 staging buffer.
#[derive(Debug, Default)]
pub struct RgbaFrameBuffer {
    width: u32,
    height: u32,
    stride: u32,
    timestamp_us: i64,
    data: Vec<u8>,
    dirty: bool,
    dropped_frames: u64,
}

impl RgbaFrameBuffer {
    /// Creates an empty staging buffer.
    pub fn new() -> Self {
        Self::default()
    }

    /// Stores a new RGBA8888 frame, compacting rows to tightly packed
    /// `stride = width * 4`. Replaces any unread previous frame and increments
    /// `dropped_frames` when overwriting an unpolled frame.
    pub fn store_rgba(
        &mut self,
        width: u32,
        height: u32,
        src_stride: u32,
        timestamp_us: i64,
        pixels: &[u8],
    ) -> Result<(), VideoStageError> {
        if width == 0 || height == 0 {
            return Err(VideoStageError::InvalidArg(
                "frame width and height must be non-zero".to_string(),
            ));
        }
        let tight_stride = width
            .checked_mul(4)
            .ok_or_else(|| VideoStageError::InvalidArg("frame width overflow".to_string()))?;
        if src_stride < tight_stride {
            return Err(VideoStageError::InvalidArg(
                "source stride smaller than width * 4".to_string(),
            ));
        }
        let src_needed = (src_stride as usize)
            .checked_mul(height as usize)
            .ok_or_else(|| VideoStageError::InvalidArg("source size overflow".to_string()))?;
        if pixels.len() < src_needed {
            return Err(VideoStageError::InvalidArg(
                "source pixel buffer smaller than height * stride".to_string(),
            ));
        }
        let dst_needed = (tight_stride as usize)
            .checked_mul(height as usize)
            .ok_or_else(|| VideoStageError::InvalidArg("destination size overflow".to_string()))?;
        if dst_needed > MAX_RGBA_FRAME_BYTES {
            return Err(VideoStageError::LimitExceeded(format!(
                "frame {width}x{height} exceeds max RGBA buffer bound ({MAX_RGBA_FRAME_BYTES} bytes)"
            )));
        }

        if self.dirty {
            self.dropped_frames = self.dropped_frames.saturating_add(1);
        }

        self.data.resize(dst_needed, 0);
        if src_stride == tight_stride {
            self.data[..dst_needed].copy_from_slice(&pixels[..dst_needed]);
        } else {
            let row_bytes = tight_stride as usize;
            let s_stride = src_stride as usize;
            for row in 0..(height as usize) {
                let src_off = row * s_stride;
                let dst_off = row * row_bytes;
                self.data[dst_off..dst_off + row_bytes]
                    .copy_from_slice(&pixels[src_off..src_off + row_bytes]);
            }
        }
        self.width = width;
        self.height = height;
        self.stride = tight_stride;
        self.timestamp_us = timestamp_us;
        self.dirty = true;
        Ok(())
    }

    /// Copies the latest unread frame into `dst`.
    ///
    /// - Returns [`VideoStageError::NoFrame`] when empty or already consumed.
    /// - Returns [`VideoStageError::BufferTooSmall`] (leaving the frame unread
    ///   for retry) when `dst.len() < height * stride`.
    pub fn poll_into(&mut self, dst: &mut [u8]) -> Result<FrameCopyResult, VideoStageError> {
        if !self.dirty || self.width == 0 || self.height == 0 {
            return Err(VideoStageError::NoFrame);
        }
        let required = (self.height as usize)
            .checked_mul(self.stride as usize)
            .ok_or_else(|| VideoStageError::InvalidArg("frame size overflow".to_string()))?;
        if dst.len() < required {
            return Err(VideoStageError::BufferTooSmall {
                width: self.width,
                height: self.height,
                stride: self.stride,
            });
        }
        dst[..required].copy_from_slice(&self.data[..required]);
        self.dirty = false;
        Ok(FrameCopyResult {
            width: self.width,
            height: self.height,
            stride: self.stride,
            timestamp_us: self.timestamp_us,
        })
    }

    /// Returns whether a frame has been stored (unread or previously read).
    pub fn has_frame(&self) -> bool {
        self.width > 0 && self.height > 0 && !self.data.is_empty()
    }

    /// Returns whether an unread frame is waiting to be polled.
    pub fn has_unread_frame(&self) -> bool {
        self.dirty
    }

    /// Returns the most recent frame timestamp in microseconds.
    pub fn last_timestamp_us(&self) -> i64 {
        self.timestamp_us
    }

    /// Returns the number of unread frames overwritten before polling.
    pub fn dropped_frames(&self) -> u64 {
        self.dropped_frames
    }

    /// Returns the current frame dimensions `(width, height)`.
    pub fn dimensions(&self) -> (u32, u32) {
        (self.width, self.height)
    }

    /// Clears staged pixel data and resets dirty state.
    pub fn clear(&mut self) {
        self.width = 0;
        self.height = 0;
        self.stride = 0;
        self.timestamp_us = 0;
        self.data.clear();
        self.dirty = false;
    }
}

#[derive(Debug)]
struct VideoTrackEntry {
    track_sid: String,
    participant_identity: String,
    participant_name: String,
    source: LiveVideoTrackSource,
    origin: LiveVideoTrackOrigin,
    subscribed: bool,
    muted: bool,
    width: u32,
    height: u32,
    simulcasted: bool,
    frame_buffer: RgbaFrameBuffer,
}

#[derive(Debug)]
struct ScreenAudioTrackEntry {
    track_sid: String,
    participant_identity: String,
    source: ScreenAudioTrackSource,
    volume: f32,
    muted: bool,
}

#[derive(Debug)]
struct PendingUnknownAudioEntry {
    track_sid: String,
    participant_identity: String,
    muted: bool,
}

/// Pure-Rust controller managing discovered video tracks, paired screen/WHIP
/// audio tracks, the 2-stream subscription cap, independent volume settings,
/// local screen-share state, and redacted JSON snapshots.
#[derive(Debug)]
pub struct VideoStageController {
    default_screen_audio_volume: f32,
    local_screen_share: LocalScreenShareState,
    video_tracks: BTreeMap<String, VideoTrackEntry>,
    screen_audio_tracks: BTreeMap<String, ScreenAudioTrackEntry>,
    pending_unknown_audio: BTreeMap<String, PendingUnknownAudioEntry>,
    microphone_track_sids: HashSet<String>,
    explicit_screen_audio_volumes: HashMap<String, f32>,
    stream_split: bool,
    stream_node_id: Option<String>,
    stream_room_state: String,
}

impl Default for VideoStageController {
    fn default() -> Self {
        Self::new()
    }
}

impl VideoStageController {
    /// Creates an empty controller with default `720p30` screen-share metadata
    /// and `default_screen_audio_volume = 1.0`.
    pub fn new() -> Self {
        Self {
            default_screen_audio_volume: 1.0,
            local_screen_share: LocalScreenShareState::default(),
            video_tracks: BTreeMap::new(),
            screen_audio_tracks: BTreeMap::new(),
            pending_unknown_audio: BTreeMap::new(),
            microphone_track_sids: HashSet::new(),
            explicit_screen_audio_volumes: HashMap::new(),
            stream_split: false,
            stream_node_id: None,
            stream_room_state: default_stream_room_state(),
        }
    }

    /// Updates redacted secondary Live-Stream room metadata reflected in
    /// [`LiveTracksSnapshot`].
    pub fn set_stream_room_metadata(
        &mut self,
        stream_split: bool,
        stream_node_id: Option<String>,
        stream_room_state: String,
    ) {
        self.stream_split = stream_split;
        self.stream_node_id = stream_node_id;
        self.stream_room_state = stream_room_state;
    }

    /// Clears all room-scoped tracks, staged frame buffers, explicit per-track
    /// volumes, and local screen-share publishing state while keeping user
    /// preference `default_screen_audio_volume` and selected preset.
    pub fn reset_session(&mut self) {
        self.video_tracks.clear();
        self.screen_audio_tracks.clear();
        self.pending_unknown_audio.clear();
        self.microphone_track_sids.clear();
        self.explicit_screen_audio_volumes.clear();
        let preset = self.local_screen_share.preset;
        self.local_screen_share = LocalScreenShareState::from_preset(preset);
        self.stream_split = false;
        self.stream_node_id = None;
        self.stream_room_state = default_stream_room_state();
    }

    /// Clears primary-room tracks while preserving entries owned by a retained
    /// secondary `stream_room` (and optionally preserving local screen-share state).
    pub fn reset_primary_tracks_preserving_stream(
        &mut self,
        keep_video_sids: &HashSet<String>,
        keep_audio_sids: &HashSet<String>,
        reset_local_screen: bool,
    ) {
        self.video_tracks
            .retain(|sid, _| keep_video_sids.contains(sid));
        self.screen_audio_tracks
            .retain(|sid, _| keep_audio_sids.contains(sid));
        self.pending_unknown_audio
            .retain(|sid, _| keep_audio_sids.contains(sid));
        self.microphone_track_sids.clear();
        self.explicit_screen_audio_volumes
            .retain(|sid, _| keep_audio_sids.contains(sid));
        if reset_local_screen {
            let preset = self.local_screen_share.preset;
            self.local_screen_share = LocalScreenShareState::from_preset(preset);
        }
    }

    /// Registers or updates a discovered remote video track.
    ///
    /// Automatically promotes any previously discovered `TrackSource::Unknown`
    /// audio track belonging to the same participant into `screen_audio_tracks`
    /// (supporting WHIP Ingress when audio is published ahead of video).
    #[allow(clippy::too_many_arguments)]
    pub fn upsert_video_track(
        &mut self,
        track_sid: String,
        participant_identity: String,
        participant_name: String,
        source: LiveVideoTrackSource,
        subscribed: bool,
        muted: bool,
        width: u32,
        height: u32,
        simulcasted: bool,
    ) {
        let origin = classify_video_origin(source, &participant_identity);
        if let Some(entry) = self.video_tracks.get_mut(&track_sid) {
            entry.participant_identity = participant_identity.clone();
            entry.participant_name = participant_name;
            entry.source = source;
            entry.origin = origin;
            entry.subscribed = subscribed;
            entry.muted = muted;
            if width > 0 {
                entry.width = width;
            }
            if height > 0 {
                entry.height = height;
            }
            entry.simulcasted = simulcasted;
            if !subscribed {
                entry.frame_buffer.clear();
            }
        } else {
            self.video_tracks.insert(
                track_sid.clone(),
                VideoTrackEntry {
                    track_sid,
                    participant_identity: participant_identity.clone(),
                    participant_name,
                    source,
                    origin,
                    subscribed,
                    muted,
                    width,
                    height,
                    simulcasted,
                    frame_buffer: RgbaFrameBuffer::new(),
                },
            );
        }
        self.promote_pending_unknown_audio_for_participant(&participant_identity);
    }

    fn promote_pending_unknown_audio_for_participant(&mut self, participant_identity: &str) {
        let promote_sids: Vec<String> = self
            .pending_unknown_audio
            .iter()
            .filter(|(_, entry)| entry.participant_identity == participant_identity)
            .map(|(sid, _)| sid.clone())
            .collect();
        for sid in promote_sids {
            if let Some(pending) = self.pending_unknown_audio.remove(&sid) {
                let volume = self
                    .explicit_screen_audio_volumes
                    .get(&sid)
                    .copied()
                    .unwrap_or(self.default_screen_audio_volume);
                self.screen_audio_tracks.insert(
                    sid,
                    ScreenAudioTrackEntry {
                        track_sid: pending.track_sid,
                        participant_identity: pending.participant_identity,
                        source: ScreenAudioTrackSource::Unknown,
                        volume,
                        muted: pending.muted,
                    },
                );
            }
        }
    }

    /// Removes a remote video track and frees its staged RGBA buffer.
    pub fn remove_video_track(&mut self, track_sid: &str) {
        self.video_tracks.remove(track_sid);
    }

    /// Updates mute state for a video track.
    pub fn set_video_track_muted(&mut self, track_sid: &str, muted: bool) {
        if let Some(entry) = self.video_tracks.get_mut(track_sid) {
            entry.muted = muted;
        }
    }

    /// Updates published dimensions for a video track.
    pub fn set_video_track_dimensions(&mut self, track_sid: &str, width: u32, height: u32) {
        if let Some(entry) = self.video_tracks.get_mut(track_sid) {
            entry.width = width;
            entry.height = height;
        }
    }

    /// Updates subscription state mirrored from LiveKit events.
    pub fn set_video_track_subscribed_state(&mut self, track_sid: &str, subscribed: bool) {
        if let Some(entry) = self.video_tracks.get_mut(track_sid) {
            entry.subscribed = subscribed;
            if !subscribed {
                entry.frame_buffer.clear();
            }
        }
    }

    /// Validates and applies a requested video subscription toggle, enforcing
    /// [`MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS`].
    ///
    /// Returns `Ok(true)` if subscription state changed, `Ok(false)` if it was
    /// already in the requested state.
    pub fn request_video_track_subscription(
        &mut self,
        track_sid: &str,
        subscribed: bool,
    ) -> Result<bool, VideoStageError> {
        let trimmed = track_sid.trim();
        if trimmed.is_empty() {
            return Err(VideoStageError::InvalidArg(
                "track_sid must be non-empty".to_string(),
            ));
        }
        let Some(current_subscribed) = self.video_tracks.get(trimmed).map(|e| e.subscribed) else {
            return Err(VideoStageError::InvalidArg(format!(
                "unknown remote video track_sid: {trimmed}"
            )));
        };
        if current_subscribed == subscribed {
            return Ok(false);
        }
        if subscribed && self.subscribed_video_count() >= MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS {
            return Err(VideoStageError::LimitExceeded(format!(
                "cannot subscribe to more than {MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS} concurrent video tracks"
            )));
        }
        if let Some(entry) = self.video_tracks.get_mut(trimmed) {
            entry.subscribed = subscribed;
            if !subscribed {
                entry.frame_buffer.clear();
            }
        }
        Ok(true)
    }

    /// Returns the number of currently subscribed remote video tracks.
    pub fn subscribed_video_count(&self) -> usize {
        self.video_tracks.values().filter(|e| e.subscribed).count()
    }

    /// Registers a discovered remote audio track for independent screen/WHIP
    /// volume classification. Ordinary microphone tracks are recorded strictly
    /// in `microphone_track_sids` and never placed in `screen_audio_tracks`.
    pub fn register_audio_track(
        &mut self,
        track_sid: String,
        participant_identity: String,
        is_microphone: bool,
        is_screenshare_audio: bool,
        is_unknown: bool,
        muted: bool,
    ) {
        if is_microphone {
            self.microphone_track_sids.insert(track_sid.clone());
            self.screen_audio_tracks.remove(&track_sid);
            self.pending_unknown_audio.remove(&track_sid);
            return;
        }
        self.microphone_track_sids.remove(&track_sid);

        let has_explicit = self.explicit_screen_audio_volumes.contains_key(&track_sid);
        let participant_has_video = self
            .video_tracks
            .values()
            .any(|v| v.participant_identity == participant_identity);

        if is_screenshare_audio || (is_unknown && (participant_has_video || has_explicit)) {
            let source = if is_screenshare_audio {
                ScreenAudioTrackSource::ScreenShareAudio
            } else {
                ScreenAudioTrackSource::Unknown
            };
            let volume = self
                .explicit_screen_audio_volumes
                .get(&track_sid)
                .copied()
                .unwrap_or(self.default_screen_audio_volume);
            self.pending_unknown_audio.remove(&track_sid);
            self.screen_audio_tracks.insert(
                track_sid.clone(),
                ScreenAudioTrackEntry {
                    track_sid,
                    participant_identity,
                    source,
                    volume,
                    muted,
                },
            );
        } else if is_unknown {
            self.pending_unknown_audio.insert(
                track_sid.clone(),
                PendingUnknownAudioEntry {
                    track_sid,
                    participant_identity,
                    muted,
                },
            );
        }
    }

    /// Removes a remote audio track from tracking.
    pub fn remove_audio_track(&mut self, track_sid: &str) {
        self.screen_audio_tracks.remove(track_sid);
        self.pending_unknown_audio.remove(track_sid);
        self.microphone_track_sids.remove(track_sid);
    }

    /// Updates mute state for a screen/WHIP audio track.
    pub fn set_audio_track_muted(&mut self, track_sid: &str, muted: bool) {
        if let Some(entry) = self.screen_audio_tracks.get_mut(track_sid) {
            entry.muted = muted;
        }
        if let Some(entry) = self.pending_unknown_audio.get_mut(track_sid) {
            entry.muted = muted;
        }
    }

    /// Removes all video and audio tracks belonging to `participant_identity`.
    pub fn remove_participant(&mut self, participant_identity: &str) {
        self.video_tracks
            .retain(|_, v| v.participant_identity != participant_identity);
        self.screen_audio_tracks
            .retain(|_, a| a.participant_identity != participant_identity);
        self.pending_unknown_audio
            .retain(|_, a| a.participant_identity != participant_identity);
    }

    /// Sets independent volume for either a specific screen/WHIP audio track or
    /// the global default (`track_sid == None` or `Some("")`).
    ///
    /// Returns `(clamped_volume, affected_tracks)` where each tuple is
    /// `(track_sid, should_hard_mute)`. Ordinary microphone tracks are never
    /// affected (and explicitly targeting a known microphone returns
    /// [`VideoStageError::InvalidArg`]).
    pub fn set_screen_audio_volume(
        &mut self,
        track_sid: Option<&str>,
        volume: f32,
    ) -> Result<(f32, Vec<(String, bool)>), VideoStageError> {
        let clamped = clamp_screen_audio_volume(volume);
        let hard_muted = is_screen_audio_hard_muted(clamped);

        match track_sid.map(str::trim).filter(|s| !s.is_empty()) {
            None => {
                self.default_screen_audio_volume = clamped;
                let mut affected = Vec::with_capacity(self.screen_audio_tracks.len());
                for entry in self.screen_audio_tracks.values_mut() {
                    entry.volume = clamped;
                    affected.push((entry.track_sid.clone(), hard_muted));
                }
                Ok((clamped, affected))
            }
            Some(sid) => {
                if self.microphone_track_sids.contains(sid) {
                    return Err(VideoStageError::InvalidArg(
                        "cannot adjust screen audio volume on a microphone track".to_string(),
                    ));
                }
                self.explicit_screen_audio_volumes
                    .insert(sid.to_string(), clamped);
                if let Some(pending) = self.pending_unknown_audio.remove(sid) {
                    self.screen_audio_tracks.insert(
                        sid.to_string(),
                        ScreenAudioTrackEntry {
                            track_sid: pending.track_sid,
                            participant_identity: pending.participant_identity,
                            source: ScreenAudioTrackSource::Unknown,
                            volume: clamped,
                            muted: pending.muted,
                        },
                    );
                } else if let Some(entry) = self.screen_audio_tracks.get_mut(sid) {
                    entry.volume = clamped;
                }
                Ok((clamped, vec![(sid.to_string(), hard_muted)]))
            }
        }
    }

    /// Returns `true` if `track_sid` is an independently controlled screen/WHIP
    /// audio track currently hard-muted (`volume <= SCREEN_AUDIO_MUTE_THRESHOLD`).
    /// Always returns `false` for microphone tracks.
    pub fn is_audio_track_hard_muted(&self, track_sid: &str) -> bool {
        if self.microphone_track_sids.contains(track_sid) {
            return false;
        }
        if let Some(entry) = self.screen_audio_tracks.get(track_sid) {
            return is_screen_audio_hard_muted(entry.volume);
        }
        if let Some(&vol) = self.explicit_screen_audio_volumes.get(track_sid) {
            return is_screen_audio_hard_muted(vol);
        }
        false
    }

    /// Returns the linear playback gain in `[0.0, 1.0]` for `track_sid`.
    /// Returns `1.0` for ordinary microphone tracks or unknown tracks without
    /// an explicit override.
    pub fn screen_audio_gain_for_track(&self, track_sid: &str) -> f32 {
        if self.microphone_track_sids.contains(track_sid) {
            return 1.0;
        }
        if let Some(entry) = self.screen_audio_tracks.get(track_sid) {
            return clamp_screen_audio_volume(entry.volume);
        }
        if let Some(&vol) = self.explicit_screen_audio_volumes.get(track_sid) {
            return clamp_screen_audio_volume(vol);
        }
        1.0
    }

    /// Stores a decoded RGBA8888 frame into the staging buffer for `track_sid`.
    pub fn store_video_frame_rgba(
        &mut self,
        track_sid: &str,
        width: u32,
        height: u32,
        stride: u32,
        timestamp_us: i64,
        pixels: &[u8],
    ) -> Result<(), VideoStageError> {
        let Some(entry) = self.video_tracks.get_mut(track_sid) else {
            return Err(VideoStageError::InvalidArg(format!(
                "unknown remote video track_sid: {track_sid}"
            )));
        };
        if !entry.subscribed {
            return Ok(());
        }
        entry
            .frame_buffer
            .store_rgba(width, height, stride, timestamp_us, pixels)?;
        entry.width = width;
        entry.height = height;
        Ok(())
    }

    /// Polls the latest unread RGBA8888 frame for `track_sid` into `dst`.
    pub fn poll_video_frame_rgba(
        &mut self,
        track_sid: &str,
        dst: &mut [u8],
    ) -> Result<FrameCopyResult, VideoStageError> {
        let trimmed = track_sid.trim();
        if trimmed.is_empty() {
            return Err(VideoStageError::InvalidArg(
                "track_sid must be non-empty".to_string(),
            ));
        }
        let Some(entry) = self.video_tracks.get_mut(trimmed) else {
            return Err(VideoStageError::NoFrame);
        };
        entry.frame_buffer.poll_into(dst)
    }

    /// Updates local screen-share state (always sanitizing `last_error`).
    pub fn set_local_screen_share_state(
        &mut self,
        enabled: bool,
        preset: ScreenSharePreset,
        track_sid: Option<String>,
        last_error: Option<String>,
    ) {
        self.local_screen_share = LocalScreenShareState {
            enabled,
            preset,
            width: preset.width(),
            height: preset.height(),
            fps: preset.fps(),
            max_bitrate_bps: preset.max_bitrate_bps(),
            track_sid,
            last_error: last_error.map(|s| sanitize_stage_error(&s)),
        };
    }

    /// Builds a strictly redacted [`LiveTracksSnapshot`].
    pub fn snapshot(&self, global_deafened: bool) -> LiveTracksSnapshot {
        let mut video_tracks = Vec::with_capacity(self.video_tracks.len());
        for entry in self.video_tracks.values() {
            let paired = self
                .screen_audio_tracks
                .values()
                .find(|a| a.participant_identity == entry.participant_identity);
            let (buf_w, buf_h) = entry.frame_buffer.dimensions();
            let width = if buf_w > 0 { buf_w } else { entry.width };
            let height = if buf_h > 0 { buf_h } else { entry.height };
            video_tracks.push(LiveVideoTrackInfo {
                track_sid: entry.track_sid.clone(),
                participant_identity: entry.participant_identity.clone(),
                participant_name: entry.participant_name.clone(),
                source: entry.source,
                origin: entry.origin,
                subscribed: entry.subscribed,
                muted: entry.muted,
                width,
                height,
                simulcasted: entry.simulcasted,
                has_frame: entry.frame_buffer.has_frame(),
                last_timestamp_us: entry.frame_buffer.last_timestamp_us(),
                dropped_frames: entry.frame_buffer.dropped_frames(),
                paired_audio_track_sid: paired.map(|a| a.track_sid.clone()),
                screen_audio_volume: paired
                    .map(|a| a.volume)
                    .unwrap_or(self.default_screen_audio_volume),
            });
        }

        let mut screen_audio_tracks = Vec::with_capacity(self.screen_audio_tracks.len());
        for entry in self.screen_audio_tracks.values() {
            let effective_enabled =
                !global_deafened && !entry.muted && !is_screen_audio_hard_muted(entry.volume);
            screen_audio_tracks.push(ScreenAudioTrackInfo {
                track_sid: entry.track_sid.clone(),
                participant_identity: entry.participant_identity.clone(),
                source: entry.source,
                volume: entry.volume,
                muted: entry.muted,
                effective_enabled,
                volume_backend: SCREEN_AUDIO_VOLUME_BACKEND.to_string(),
            });
        }

        LiveTracksSnapshot {
            max_concurrent_streams: MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS,
            subscribed_video_count: self.subscribed_video_count(),
            default_screen_audio_volume: self.default_screen_audio_volume,
            local_screen_share: self.local_screen_share.clone(),
            video_tracks,
            screen_audio_tracks,
            stream_split: self.stream_split,
            stream_node_id: self.stream_node_id.clone(),
            stream_room_state: self.stream_room_state.clone(),
        }
    }

    /// Serializes a strictly redacted [`LiveTracksSnapshot`] to JSON.
    pub fn snapshot_json(&self, global_deafened: bool) -> Result<String, VideoStageError> {
        serde_json::to_string(&self.snapshot(global_deafened)).map_err(|err| {
            VideoStageError::Json(format!("failed to serialize LiveTracksSnapshot: {err}"))
        })
    }
}

// ---------------------------------------------------------------------------
// LiveKit SDK runtime (strictly gated behind `--features livekit`)
// ---------------------------------------------------------------------------

#[cfg(feature = "livekit")]
pub mod livekit_runtime {
    use std::collections::{HashMap, HashSet};
    use std::future::poll_fn;
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::{Arc, Mutex};
    use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

    use livekit::options::{DegradationPreference, VideoEncoding};
    use livekit::prelude::{
        LocalTrack, LocalTrackPublication, LocalVideoTrack, RemoteParticipant,
        RemoteTrackPublication, RemoteVideoTrack, Room, TrackKind, TrackPublishOptions,
        TrackSource,
    };
    use livekit::track::VideoQuality;
    use livekit::webrtc::desktop_capturer::{
        CaptureError, DesktopCaptureSourceType, DesktopCapturer, DesktopCapturerOptions,
    };
    use livekit::webrtc::native::yuv_helper;
    use livekit::webrtc::video_frame::{I420Buffer, VideoFrame, VideoRotation};
    use livekit::webrtc::video_source::native::NativeVideoSource;
    use livekit::webrtc::video_source::{RtcVideoSource, VideoResolution};
    use livekit::webrtc::video_stream::native::{NativeVideoStream, NativeVideoStreamOptions};
    use tokio::sync::{oneshot, watch};
    use tokio::task::JoinHandle;
    use tokio_stream::Stream;

    use super::{
        compute_scaled_dimensions, sanitize_stage_error, LiveVideoTrackSource,
        ScreenSharePublishConfig, VideoStageController, VideoStageError, MAX_VIDEO_HEIGHT,
        MAX_VIDEO_WIDTH,
    };

    const VIDEO_STREAM_QUEUE_FRAMES: usize = 2;
    const SCREEN_CAPTURE_INIT_TIMEOUT: Duration = Duration::from_secs(5);

    fn map_video_source(source: TrackSource) -> LiveVideoTrackSource {
        match source {
            TrackSource::Screenshare => LiveVideoTrackSource::ScreenShare,
            TrackSource::Camera => LiveVideoTrackSource::Camera,
            _ => LiveVideoTrackSource::Unknown,
        }
    }

    struct VideoStreamTask {
        cancel_tx: watch::Sender<bool>,
        task: JoinHandle<()>,
    }

    impl VideoStreamTask {
        fn stop(self) {
            let _ = self.cancel_tx.send(true);
            self.task.abort();
        }
    }

    struct ScreenCaptureHandle {
        stop_flag: Arc<AtomicBool>,
        thread: Option<std::thread::JoinHandle<()>>,
    }

    impl ScreenCaptureHandle {
        fn stop(mut self) {
            self.stop_flag.store(true, Ordering::Release);
            if let Some(handle) = self.thread.take() {
                let _ = handle.join();
            }
        }
    }

    /// Runtime owning per-track `NativeVideoStream` decode/convert tasks,
    /// remote video publication handles, and local `DesktopCapturer` publishing.
    pub struct LiveKitVideoStageRuntime {
        controller: Arc<Mutex<VideoStageController>>,
        video_pubs: Arc<Mutex<HashMap<String, RemoteTrackPublication>>>,
        video_tasks: Arc<Mutex<HashMap<String, VideoStreamTask>>>,
        local_screen_pub: Mutex<Option<LocalTrackPublication>>,
        local_screen_capture: Mutex<Option<ScreenCaptureHandle>>,
        stream_room_video_sids: Mutex<HashSet<String>>,
        stream_room_audio_sids: Mutex<HashSet<String>>,
        local_screen_on_stream_room: Mutex<bool>,
    }

    impl Default for LiveKitVideoStageRuntime {
        fn default() -> Self {
            Self::new()
        }
    }

    impl LiveKitVideoStageRuntime {
        /// Creates an idle video stage runtime with empty track registries.
        pub fn new() -> Self {
            Self {
                controller: Arc::new(Mutex::new(VideoStageController::new())),
                video_pubs: Arc::new(Mutex::new(HashMap::new())),
                video_tasks: Arc::new(Mutex::new(HashMap::new())),
                local_screen_pub: Mutex::new(None),
                local_screen_capture: Mutex::new(None),
                stream_room_video_sids: Mutex::new(HashSet::new()),
                stream_room_audio_sids: Mutex::new(HashSet::new()),
                local_screen_on_stream_room: Mutex::new(false),
            }
        }

        /// Records whether the currently published local screen-share track
        /// lives on the secondary `stream_room`.
        pub fn set_local_screen_on_stream_room(&self, on_stream_room: bool) {
            if let Ok(mut slot) = self.local_screen_on_stream_room.lock() {
                *slot = on_stream_room;
            }
        }

        /// Returns a clone of the shared [`VideoStageController`] lock.
        pub fn controller(&self) -> Arc<Mutex<VideoStageController>> {
            Arc::clone(&self.controller)
        }

        fn map_audio_source(source: TrackSource) -> crate::audio_mix::RemoteAudioTrackSource {
            match source {
                TrackSource::Microphone => crate::audio_mix::RemoteAudioTrackSource::Microphone,
                TrackSource::ScreenshareAudio => {
                    crate::audio_mix::RemoteAudioTrackSource::ScreenShareAudio
                }
                TrackSource::Unknown => crate::audio_mix::RemoteAudioTrackSource::UnknownWhip,
                _ => crate::audio_mix::RemoteAudioTrackSource::Other,
            }
        }

        /// Shared audio-only auto-subscribe helper called during initial room
        /// join (`connect_async`), warm channel switch
        /// (`switch_channel_warm_async`), and `RoomEvent::TrackPublished`.
        ///
        /// Auto-subscribes `TrackKind::Audio` only (excluding hidden mixer
        /// tracks) and keeps `TrackKind::Video` unsubscribed until explicitly
        /// requested via [`Self::set_video_track_subscribed`].
        pub fn handle_remote_publication_discovered(
            &self,
            publication: &RemoteTrackPublication,
            participant: &RemoteParticipant,
        ) {
            self.handle_remote_publication_discovered_routed(publication, participant, None);
        }

        /// Router-aware variant of [`Self::handle_remote_publication_discovered`].
        ///
        /// When `router` is `Some`, audio track subscriptions are driven strictly
        /// by [`crate::audio_mix::AudioMixSubscriptionRouter::decide`]. When
        /// `router` is `None`, non-mixer audio tracks subscribe as in `Direct`
        /// mode while hidden `mumbo-mixer` tracks remain unsubscribed.
        pub fn handle_remote_publication_discovered_routed(
            &self,
            publication: &RemoteTrackPublication,
            participant: &RemoteParticipant,
            router: Option<&crate::audio_mix::AudioMixSubscriptionRouter>,
        ) {
            let sid = publication.sid().to_string();
            let participant_id = participant.identity().0;
            match publication.kind() {
                TrackKind::Audio => {
                    let source = publication.source();
                    let is_mixer = router.is_some_and(|r| {
                        crate::audio_mix::is_mixer_identity(&participant_id, &r.mixer_identity)
                    }) || crate::audio_mix::is_mixer_identity(
                        &participant_id,
                        crate::audio_mix::DEFAULT_MIXER_IDENTITY,
                    );
                    if !is_mixer {
                        if let Ok(mut ctrl) = self.controller.lock() {
                            ctrl.register_audio_track(
                                sid,
                                participant_id.clone(),
                                source == TrackSource::Microphone,
                                source == TrackSource::ScreenshareAudio,
                                source == TrackSource::Unknown,
                                publication.is_muted(),
                            );
                        }
                    }
                    let decision = match router {
                        Some(r) => {
                            let remote_pub = crate::audio_mix::RemoteAudioPublication {
                                participant_identity: participant_id,
                                track_name: publication.name(),
                                source: Self::map_audio_source(source),
                                is_muted: publication.is_muted(),
                            };
                            r.decide(&remote_pub).decision
                        }
                        None => {
                            if is_mixer {
                                crate::audio_mix::SubscriptionDecision::Unsubscribe
                            } else {
                                crate::audio_mix::SubscriptionDecision::Subscribe
                            }
                        }
                    };
                    match decision {
                        crate::audio_mix::SubscriptionDecision::Subscribe => {
                            if !publication.is_subscribed() && !publication.is_desired() {
                                publication.set_subscribed(true);
                            }
                        }
                        crate::audio_mix::SubscriptionDecision::Unsubscribe => {
                            if publication.is_subscribed() || publication.is_desired() {
                                publication.set_subscribed(false);
                            }
                        }
                    }
                }
                TrackKind::Video => {
                    let dim = publication.dimension();
                    if let Ok(mut pubs) = self.video_pubs.lock() {
                        pubs.insert(sid.clone(), publication.clone());
                    }
                    if let Ok(mut ctrl) = self.controller.lock() {
                        ctrl.upsert_video_track(
                            sid,
                            participant_id,
                            participant.name(),
                            map_video_source(publication.source()),
                            publication.is_subscribed(),
                            publication.is_muted(),
                            dim.0,
                            dim.1,
                            publication.simulcasted(),
                        );
                    }
                }
            }
        }

        /// Scans existing remote participants on room join / warm switch and
        /// invokes [`Self::handle_remote_publication_discovered`] for each track.
        pub fn scan_room_publications(&self, room: &Room) {
            self.scan_room_publications_filtered_routed(room, true, None);
        }

        /// Scans existing remote participants on the primary room. When
        /// `include_video_and_screen_audio` is `false` (split-node mode), only
        /// microphone audio auto-subscribes on the primary voice room.
        pub fn scan_room_publications_filtered(
            &self,
            room: &Room,
            include_video_and_screen_audio: bool,
        ) {
            self.scan_room_publications_filtered_routed(room, include_video_and_screen_audio, None);
        }

        /// Router-aware variant of [`Self::scan_room_publications_filtered`].
        pub fn scan_room_publications_filtered_routed(
            &self,
            room: &Room,
            include_video_and_screen_audio: bool,
            router: Option<&crate::audio_mix::AudioMixSubscriptionRouter>,
        ) {
            for (_, participant) in room.remote_participants() {
                for (_, publication) in participant.track_publications() {
                    if !include_video_and_screen_audio
                        && (publication.kind() == TrackKind::Video
                            || publication.source() == TrackSource::ScreenshareAudio)
                    {
                        continue;
                    }
                    self.handle_remote_publication_discovered_routed(
                        &publication,
                        &participant,
                        router,
                    );
                }
            }
        }

        /// Generation-fenced publication handler for the secondary `stream_room`.
        /// Registers video tracks (unsubscribed) and registers only
        /// `ScreenshareAudio` / `Unknown` (WHIP) audio tracks; microphone tracks
        /// are ignored to preserve primary voice isolation. Audio auto-subscribe
        /// only runs when `auto_subscribe_audio` is `true` (active primary voice).
        pub fn handle_stream_room_publication_discovered_fenced(
            &self,
            publication: &RemoteTrackPublication,
            participant: &RemoteParticipant,
            auto_subscribe_audio: bool,
            expected_stream_gen: u64,
            stream_generation: &Arc<AtomicU64>,
        ) {
            if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                return;
            }
            let sid = publication.sid().to_string();
            match publication.kind() {
                TrackKind::Audio => {
                    let source = publication.source();
                    if source != TrackSource::ScreenshareAudio && source != TrackSource::Unknown {
                        return;
                    }
                    if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                        return;
                    }
                    if let Ok(mut sids) = self.stream_room_audio_sids.lock() {
                        sids.insert(sid.clone());
                    }
                    if let Ok(mut ctrl) = self.controller.lock() {
                        ctrl.register_audio_track(
                            sid,
                            participant.identity().0,
                            false,
                            source == TrackSource::ScreenshareAudio,
                            source == TrackSource::Unknown,
                            publication.is_muted(),
                        );
                    }
                    if auto_subscribe_audio
                        && !publication.is_subscribed()
                        && !publication.is_desired()
                    {
                        publication.set_subscribed(true);
                    }
                }
                TrackKind::Video => {
                    if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                        return;
                    }
                    if let Ok(mut sids) = self.stream_room_video_sids.lock() {
                        sids.insert(sid);
                    }
                    self.handle_remote_publication_discovered(publication, participant);
                }
            }
        }

        /// Generation-fenced `TrackUnpublished` handler for `stream_room`.
        pub fn handle_stream_room_track_unpublished_fenced(
            &self,
            publication: &RemoteTrackPublication,
            expected_stream_gen: u64,
            stream_generation: &Arc<AtomicU64>,
        ) {
            if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                return;
            }
            let sid = publication.sid().to_string();
            let owned = match publication.kind() {
                TrackKind::Video => self
                    .stream_room_video_sids
                    .lock()
                    .ok()
                    .is_some_and(|mut sids| sids.remove(&sid)),
                TrackKind::Audio => self
                    .stream_room_audio_sids
                    .lock()
                    .ok()
                    .is_some_and(|mut sids| sids.remove(&sid)),
            };
            if owned && stream_generation.load(Ordering::Acquire) == expected_stream_gen {
                self.handle_track_unpublished(publication);
            }
        }

        /// Generation-fenced `TrackSubscribed` handler for remote video on `stream_room`.
        pub fn handle_stream_room_video_track_subscribed_fenced(
            &self,
            video_track: RemoteVideoTrack,
            publication: &RemoteTrackPublication,
            participant: &RemoteParticipant,
            expected_stream_gen: u64,
            stream_generation: Arc<AtomicU64>,
        ) {
            if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                return;
            }
            let sid = publication.sid().to_string();
            if let Ok(mut sids) = self.stream_room_video_sids.lock() {
                sids.insert(sid);
            }
            self.handle_video_track_subscribed(
                video_track,
                publication,
                participant,
                expected_stream_gen,
                stream_generation,
            );
        }

        /// Generation-fenced `TrackUnsubscribed` handler for remote video on `stream_room`.
        pub fn handle_stream_room_video_track_unsubscribed_fenced(
            &self,
            track_sid: &str,
            expected_stream_gen: u64,
            stream_generation: &Arc<AtomicU64>,
        ) {
            if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                return;
            }
            let owned = self
                .stream_room_video_sids
                .lock()
                .ok()
                .is_some_and(|sids| sids.contains(track_sid));
            if owned && stream_generation.load(Ordering::Acquire) == expected_stream_gen {
                self.handle_video_track_unsubscribed(track_sid);
            }
        }

        /// Generation-fenced mute/unmute handler for tracks owned by `stream_room`.
        pub fn handle_stream_room_track_muted_fenced(
            &self,
            publication: &RemoteTrackPublication,
            muted: bool,
            expected_stream_gen: u64,
            stream_generation: &Arc<AtomicU64>,
        ) {
            if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                return;
            }
            let sid = publication.sid().to_string();
            let owned = match publication.kind() {
                TrackKind::Video => self
                    .stream_room_video_sids
                    .lock()
                    .ok()
                    .is_some_and(|sids| sids.contains(&sid)),
                TrackKind::Audio => self
                    .stream_room_audio_sids
                    .lock()
                    .ok()
                    .is_some_and(|sids| sids.contains(&sid)),
            };
            if owned && stream_generation.load(Ordering::Acquire) == expected_stream_gen {
                self.handle_track_muted(publication, muted);
            }
        }

        /// Generation-fenced participant disconnect handler removing only
        /// tracks owned by `stream_room`.
        pub fn handle_stream_room_participant_disconnected_fenced(
            &self,
            participant_identity: &str,
            expected_stream_gen: u64,
            stream_generation: &Arc<AtomicU64>,
        ) {
            if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                return;
            }
            let owned_video = self
                .stream_room_video_sids
                .lock()
                .ok()
                .map(|s| s.clone())
                .unwrap_or_default();
            let owned_audio = self
                .stream_room_audio_sids
                .lock()
                .ok()
                .map(|s| s.clone())
                .unwrap_or_default();
            let (video_sids, audio_sids): (Vec<String>, Vec<String>) = self
                .controller
                .lock()
                .ok()
                .map(|ctrl| {
                    let vs = ctrl
                        .video_tracks
                        .values()
                        .filter(|v| {
                            v.participant_identity == participant_identity
                                && owned_video.contains(&v.track_sid)
                        })
                        .map(|v| v.track_sid.clone())
                        .collect();
                    let aus = ctrl
                        .screen_audio_tracks
                        .values()
                        .filter(|a| {
                            a.participant_identity == participant_identity
                                && owned_audio.contains(&a.track_sid)
                        })
                        .map(|a| a.track_sid.clone())
                        .chain(
                            ctrl.pending_unknown_audio
                                .values()
                                .filter(|a| {
                                    a.participant_identity == participant_identity
                                        && owned_audio.contains(&a.track_sid)
                                })
                                .map(|a| a.track_sid.clone()),
                        )
                        .collect();
                    (vs, aus)
                })
                .unwrap_or_default();
            if stream_generation.load(Ordering::Acquire) != expected_stream_gen {
                return;
            }
            for sid in &video_sids {
                self.stop_video_task(sid);
                if let Ok(mut pubs) = self.video_pubs.lock() {
                    pubs.remove(sid);
                }
                if let Ok(mut sids) = self.stream_room_video_sids.lock() {
                    sids.remove(sid);
                }
            }
            for sid in &audio_sids {
                if let Ok(mut sids) = self.stream_room_audio_sids.lock() {
                    sids.remove(sid);
                }
            }
            if let Ok(mut ctrl) = self.controller.lock() {
                for sid in &video_sids {
                    ctrl.remove_video_track(sid);
                }
                for sid in &audio_sids {
                    ctrl.remove_audio_track(sid);
                }
            }
        }

        /// Handles `RoomEvent::TrackUnpublished`.
        pub fn handle_track_unpublished(&self, publication: &RemoteTrackPublication) {
            let sid = publication.sid().to_string();
            match publication.kind() {
                TrackKind::Audio => {
                    if let Ok(mut ctrl) = self.controller.lock() {
                        ctrl.remove_audio_track(&sid);
                    }
                }
                TrackKind::Video => {
                    self.stop_video_task(&sid);
                    if let Ok(mut pubs) = self.video_pubs.lock() {
                        pubs.remove(&sid);
                    }
                    if let Ok(mut ctrl) = self.controller.lock() {
                        ctrl.remove_video_track(&sid);
                    }
                }
            }
        }

        /// Handles `RoomEvent::TrackSubscribed` for remote video tracks by
        /// starting a bounded `NativeVideoStream` (`queue_size_frames = Some(2)`)
        /// task converting frames via `VideoFormatType::ABGR` (`libyuv::I420ToABGR`
        /// -> tightly-packed `[R, G, B, A]`).
        pub fn handle_video_track_subscribed(
            &self,
            video_track: RemoteVideoTrack,
            publication: &RemoteTrackPublication,
            participant: &RemoteParticipant,
            expected_room_gen: u64,
            room_generation: Arc<AtomicU64>,
        ) {
            let sid = publication.sid().to_string();
            let dim = publication.dimension();
            if let Ok(mut pubs) = self.video_pubs.lock() {
                pubs.insert(sid.clone(), publication.clone());
            }
            if let Ok(mut ctrl) = self.controller.lock() {
                ctrl.upsert_video_track(
                    sid.clone(),
                    participant.identity().0,
                    participant.name(),
                    map_video_source(publication.source()),
                    true,
                    publication.is_muted(),
                    dim.0,
                    dim.1,
                    publication.simulcasted(),
                );
            }
            if publication.simulcasted() {
                publication.set_video_quality(VideoQuality::High);
            }

            let (cancel_tx, cancel_rx) = watch::channel(false);
            let stream = NativeVideoStream::with_options(
                video_track.rtc_track(),
                NativeVideoStreamOptions {
                    queue_size_frames: Some(VIDEO_STREAM_QUEUE_FRAMES),
                },
            );
            let task = tokio::spawn(run_remote_video_stream_task(
                sid.clone(),
                stream,
                cancel_rx,
                Arc::clone(&self.controller),
                expected_room_gen,
                room_generation,
            ));
            let replaced = self
                .video_tasks
                .lock()
                .ok()
                .and_then(|mut tasks| tasks.insert(sid, VideoStreamTask { cancel_tx, task }));
            if let Some(old) = replaced {
                old.stop();
            }
        }

        /// Handles `RoomEvent::TrackUnsubscribed` for remote video tracks.
        pub fn handle_video_track_unsubscribed(&self, track_sid: &str) {
            self.stop_video_task(track_sid);
            if let Ok(mut ctrl) = self.controller.lock() {
                ctrl.set_video_track_subscribed_state(track_sid, false);
            }
        }

        /// Handles `RoomEvent::TrackMuted` / `RoomEvent::TrackUnmuted`.
        pub fn handle_track_muted(&self, publication: &RemoteTrackPublication, muted: bool) {
            let sid = publication.sid().to_string();
            if let Ok(mut ctrl) = self.controller.lock() {
                match publication.kind() {
                    TrackKind::Video => ctrl.set_video_track_muted(&sid, muted),
                    TrackKind::Audio => ctrl.set_audio_track_muted(&sid, muted),
                }
            }
        }

        /// Handles `RoomEvent::ParticipantDisconnected`.
        pub fn handle_participant_disconnected(&self, participant_identity: &str) {
            let sids_to_stop: Vec<String> = self
                .controller
                .lock()
                .ok()
                .map(|ctrl| {
                    ctrl.video_tracks
                        .values()
                        .filter(|v| v.participant_identity == participant_identity)
                        .map(|v| v.track_sid.clone())
                        .collect()
                })
                .unwrap_or_default();
            for sid in &sids_to_stop {
                self.stop_video_task(sid);
                if let Ok(mut pubs) = self.video_pubs.lock() {
                    pubs.remove(sid);
                }
            }
            if let Ok(mut ctrl) = self.controller.lock() {
                ctrl.remove_participant(participant_identity);
            }
        }

        /// Explicitly subscribes or unsubscribes a remote video track,
        /// enforcing `MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS = 2`.
        pub fn set_video_track_subscribed(
            &self,
            track_sid: &str,
            subscribed: bool,
        ) -> Result<(), VideoStageError> {
            let trimmed = track_sid.trim();
            let (prev_subscribed, changed) = {
                let mut ctrl = self.controller.lock().map_err(|_| {
                    VideoStageError::Transport("video stage lock poisoned".to_string())
                })?;
                let prev = ctrl.video_tracks.get(trimmed).map(|e| e.subscribed);
                let changed = ctrl.request_video_track_subscription(trimmed, subscribed)?;
                (prev, changed)
            };

            if !changed {
                return Ok(());
            }

            let pub_handle = self
                .video_pubs
                .lock()
                .ok()
                .and_then(|pubs| pubs.get(trimmed).cloned());
            let Some(publication) = pub_handle else {
                if let Some(prev) = prev_subscribed {
                    if let Ok(mut ctrl) = self.controller.lock() {
                        ctrl.set_video_track_subscribed_state(trimmed, prev);
                    }
                }
                return Err(VideoStageError::InvalidArg(format!(
                    "remote video publication not found: {trimmed}"
                )));
            };

            if !subscribed {
                self.stop_video_task(trimmed);
            } else if publication.simulcasted() {
                publication.set_video_quality(VideoQuality::High);
            }
            publication.set_subscribed(subscribed);
            Ok(())
        }

        /// Starts or stops local screen-share video publishing (track 1).
        pub async fn set_screen_share_enabled(
            &self,
            room: Option<&Arc<Room>>,
            allow_screen_share: bool,
            enabled: bool,
            config: ScreenSharePublishConfig,
        ) -> Result<(), VideoStageError> {
            let preset = config.preset;
            if !enabled {
                self.stop_screen_share_async(room).await;
                if let Ok(mut ctrl) = self.controller.lock() {
                    ctrl.set_local_screen_share_state(false, preset, None, None);
                }
                return Ok(());
            }

            if !allow_screen_share {
                let msg = "screen share disabled by options.allow_screen_share";
                if let Ok(mut ctrl) = self.controller.lock() {
                    ctrl.set_local_screen_share_state(false, preset, None, Some(msg.to_string()));
                }
                return Err(VideoStageError::InvalidArg(msg.to_string()));
            }

            let Some(room) = room else {
                let msg = "cannot start screen share while disconnected";
                if let Ok(mut ctrl) = self.controller.lock() {
                    ctrl.set_local_screen_share_state(false, preset, None, Some(msg.to_string()));
                }
                return Err(VideoStageError::Transport(msg.to_string()));
            };

            // Stop any previous capture/publish before starting a new one.
            self.stop_screen_share_async(Some(room)).await;

            let target_w = preset.width();
            let target_h = preset.height();
            let fps = preset.fps();
            let max_bitrate = preset.max_bitrate_bps();

            let native_source = NativeVideoSource::new(
                VideoResolution {
                    width: target_w,
                    height: target_h,
                },
                true,
            );
            let source_for_thread = native_source.clone();
            let stop_flag = Arc::new(AtomicBool::new(false));
            let stop_for_thread = Arc::clone(&stop_flag);
            let (init_tx, init_rx) = oneshot::channel::<Result<(), String>>();

            let thread_res = std::thread::Builder::new()
                .name("mumbo-screen-capture".to_string())
                .spawn(move || {
                    run_screen_capture_thread(
                        config,
                        target_w,
                        target_h,
                        fps,
                        source_for_thread,
                        stop_for_thread,
                        init_tx,
                    );
                });

            let thread = match thread_res {
                Ok(handle) => handle,
                Err(err) => {
                    let msg = sanitize_stage_error(&format!(
                        "failed to spawn screen capture thread: {err}"
                    ));
                    if let Ok(mut ctrl) = self.controller.lock() {
                        ctrl.set_local_screen_share_state(false, preset, None, Some(msg.clone()));
                    }
                    return Err(VideoStageError::Transport(msg));
                }
            };

            let init_result = tokio::time::timeout(SCREEN_CAPTURE_INIT_TIMEOUT, init_rx).await;
            match init_result {
                Ok(Ok(Ok(()))) => {}
                Ok(Ok(Err(err))) => {
                    stop_flag.store(true, Ordering::Release);
                    let _ = thread.join();
                    let msg = sanitize_stage_error(&err);
                    if let Ok(mut ctrl) = self.controller.lock() {
                        ctrl.set_local_screen_share_state(false, preset, None, Some(msg.clone()));
                    }
                    return Err(VideoStageError::Transport(msg));
                }
                Ok(Err(_)) | Err(_) => {
                    stop_flag.store(true, Ordering::Release);
                    let _ = thread.join();
                    let msg = "screen capture initialization failed or timed out".to_string();
                    if let Ok(mut ctrl) = self.controller.lock() {
                        ctrl.set_local_screen_share_state(false, preset, None, Some(msg.clone()));
                    }
                    return Err(VideoStageError::Transport(msg));
                }
            }

            let track = LocalVideoTrack::create_video_track(
                "screen",
                RtcVideoSource::Native(native_source),
            );
            let publish_opts = TrackPublishOptions {
                source: TrackSource::Screenshare,
                video_encoding: Some(VideoEncoding {
                    max_bitrate,
                    max_framerate: fps as f64,
                }),
                degradation_preference: Some(DegradationPreference::MaintainResolution),
                simulcast: false,
                ..Default::default()
            };

            match room
                .local_participant()
                .publish_track(LocalTrack::Video(track), publish_opts)
                .await
            {
                Ok(pub_track) => {
                    let track_sid = pub_track.sid().to_string();
                    if let Ok(mut slot) = self.local_screen_capture.lock() {
                        *slot = Some(ScreenCaptureHandle {
                            stop_flag,
                            thread: Some(thread),
                        });
                    }
                    if let Ok(mut slot) = self.local_screen_pub.lock() {
                        *slot = Some(pub_track);
                    }
                    if let Ok(mut ctrl) = self.controller.lock() {
                        ctrl.set_local_screen_share_state(true, preset, Some(track_sid), None);
                    }
                    Ok(())
                }
                Err(err) => {
                    stop_flag.store(true, Ordering::Release);
                    let _ = thread.join();
                    let msg = sanitize_stage_error(&format!(
                        "failed to publish screen share track: {err}"
                    ));
                    if let Ok(mut ctrl) = self.controller.lock() {
                        ctrl.set_local_screen_share_state(false, preset, None, Some(msg.clone()));
                    }
                    Err(VideoStageError::Transport(msg))
                }
            }
        }

        /// Stops local screen-share capture and unpublishes the track if `room`
        /// is present.
        pub async fn stop_screen_share_async(&self, room: Option<&Arc<Room>>) {
            let capture = self
                .local_screen_capture
                .lock()
                .ok()
                .and_then(|mut slot| slot.take());
            if let Some(handle) = capture {
                handle.stop();
            }
            let pub_track = self
                .local_screen_pub
                .lock()
                .ok()
                .and_then(|mut slot| slot.take());
            if let (Some(pub_track), Some(room)) = (pub_track, room) {
                let _ = room
                    .local_participant()
                    .unpublish_track(&pub_track.sid())
                    .await;
            }
        }

        /// Stops all video decode tasks, stops local screen share, clears
        /// publication maps, and resets session state asynchronously.
        pub async fn reset_session_async(&self, room: Option<&Arc<Room>>) {
            self.stop_screen_share_async(room).await;
            self.set_local_screen_on_stream_room(false);
            self.stop_all_video_tasks();
            if let Ok(mut pubs) = self.video_pubs.lock() {
                pubs.clear();
            }
            if let Ok(mut sids) = self.stream_room_video_sids.lock() {
                sids.clear();
            }
            if let Ok(mut sids) = self.stream_room_audio_sids.lock() {
                sids.clear();
            }
            if let Ok(mut ctrl) = self.controller.lock() {
                ctrl.reset_session();
            }
        }

        /// Resets primary-room video/audio tracks and (unless published on the
        /// retained `stream_room`) local screen-share state without touching any
        /// tracks owned by the secondary `stream_room`.
        pub async fn reset_primary_room_tracks_async(&self, primary_room: Option<&Arc<Room>>) {
            let local_on_stream = self
                .local_screen_on_stream_room
                .lock()
                .ok()
                .map(|flag| *flag)
                .unwrap_or(false);
            if !local_on_stream {
                self.stop_screen_share_async(primary_room).await;
            }
            let keep_video = self
                .stream_room_video_sids
                .lock()
                .ok()
                .map(|s| s.clone())
                .unwrap_or_default();
            let keep_audio = self
                .stream_room_audio_sids
                .lock()
                .ok()
                .map(|s| s.clone())
                .unwrap_or_default();
            let primary_video_sids: Vec<String> = self
                .video_tasks
                .lock()
                .ok()
                .map(|map| {
                    map.keys()
                        .filter(|sid| !keep_video.contains(*sid))
                        .cloned()
                        .collect()
                })
                .unwrap_or_default();
            for sid in &primary_video_sids {
                self.stop_video_task(sid);
            }
            if let Ok(mut pubs) = self.video_pubs.lock() {
                pubs.retain(|sid, _| keep_video.contains(sid));
            }
            if let Ok(mut ctrl) = self.controller.lock() {
                ctrl.reset_primary_tracks_preserving_stream(
                    &keep_video,
                    &keep_audio,
                    !local_on_stream,
                );
            }
        }

        /// Stops local screen share (when published on `stream_room`) and clears
        /// only remote video/screen-share-audio tracks sourced from `stream_room`,
        /// leaving primary-room tracks untouched.
        pub async fn reset_stream_room_tracks_async(&self, stream_room: Option<&Arc<Room>>) {
            let stop_local = self
                .local_screen_on_stream_room
                .lock()
                .ok()
                .map(|mut flag| {
                    let prev = *flag;
                    *flag = false;
                    prev
                })
                .unwrap_or(false);
            if stop_local {
                self.stop_screen_share_async(stream_room).await;
                if let Ok(mut ctrl) = self.controller.lock() {
                    let preset = ctrl.local_screen_share.preset;
                    ctrl.local_screen_share = super::LocalScreenShareState::from_preset(preset);
                }
            }
            self.clear_stream_room_remote_tracks();
        }

        /// Non-blocking teardown helper for `stream_room` disconnect or `Drop`.
        pub fn reset_stream_room_tracks_sync(
            &self,
            stream_room: Option<Arc<Room>>,
            rt_handle: Option<&tokio::runtime::Handle>,
        ) {
            let stop_local = self
                .local_screen_on_stream_room
                .lock()
                .ok()
                .map(|mut flag| {
                    let prev = *flag;
                    *flag = false;
                    prev
                })
                .unwrap_or(false);
            if stop_local {
                let capture = self
                    .local_screen_capture
                    .lock()
                    .ok()
                    .and_then(|mut slot| slot.take());
                if let Some(mut handle) = capture {
                    handle.stop_flag.store(true, Ordering::Release);
                    drop(handle.thread.take());
                }
                let pub_track = self
                    .local_screen_pub
                    .lock()
                    .ok()
                    .and_then(|mut slot| slot.take());
                if let (Some(pub_track), Some(room), Some(rt)) = (pub_track, stream_room, rt_handle)
                {
                    let sid = pub_track.sid();
                    drop(rt.spawn(async move {
                        let _ = room.local_participant().unpublish_track(&sid).await;
                    }));
                }
                if let Ok(mut ctrl) = self.controller.lock() {
                    let preset = ctrl.local_screen_share.preset;
                    ctrl.local_screen_share = super::LocalScreenShareState::from_preset(preset);
                }
            }
            self.clear_stream_room_remote_tracks();
        }

        fn clear_stream_room_remote_tracks(&self) {
            let video_sids: Vec<String> = self
                .stream_room_video_sids
                .lock()
                .ok()
                .map(|mut set| set.drain().collect())
                .unwrap_or_default();
            let audio_sids: Vec<String> = self
                .stream_room_audio_sids
                .lock()
                .ok()
                .map(|mut set| set.drain().collect())
                .unwrap_or_default();
            for sid in &video_sids {
                self.stop_video_task(sid);
                if let Ok(mut pubs) = self.video_pubs.lock() {
                    pubs.remove(sid);
                }
            }
            if let Ok(mut ctrl) = self.controller.lock() {
                for sid in &video_sids {
                    ctrl.remove_video_track(sid);
                }
                for sid in &audio_sids {
                    ctrl.remove_audio_track(sid);
                }
            }
        }

        /// Non-blocking teardown helper for `Drop` and `RoomEvent::Disconnected`.
        pub fn reset_session_sync(
            &self,
            room: Option<Arc<Room>>,
            rt_handle: Option<&tokio::runtime::Handle>,
        ) {
            let capture = self
                .local_screen_capture
                .lock()
                .ok()
                .and_then(|mut slot| slot.take());
            if let Some(mut handle) = capture {
                handle.stop_flag.store(true, Ordering::Release);
                drop(handle.thread.take());
            }
            let pub_track = self
                .local_screen_pub
                .lock()
                .ok()
                .and_then(|mut slot| slot.take());
            if let (Some(pub_track), Some(room), Some(rt)) = (pub_track, room, rt_handle) {
                let sid = pub_track.sid();
                drop(rt.spawn(async move {
                    let _ = room.local_participant().unpublish_track(&sid).await;
                }));
            }
            self.set_local_screen_on_stream_room(false);
            self.stop_all_video_tasks();
            if let Ok(mut pubs) = self.video_pubs.lock() {
                pubs.clear();
            }
            if let Ok(mut sids) = self.stream_room_video_sids.lock() {
                sids.clear();
            }
            if let Ok(mut sids) = self.stream_room_audio_sids.lock() {
                sids.clear();
            }
            if let Ok(mut ctrl) = self.controller.lock() {
                ctrl.reset_session();
            }
        }

        fn stop_video_task(&self, track_sid: &str) {
            let removed = self
                .video_tasks
                .lock()
                .ok()
                .and_then(|mut tasks| tasks.remove(track_sid));
            if let Some(task) = removed {
                task.stop();
            }
        }

        fn stop_all_video_tasks(&self) {
            let tasks: Vec<VideoStreamTask> = self
                .video_tasks
                .lock()
                .ok()
                .map(|mut map| map.drain().map(|(_, t)| t).collect())
                .unwrap_or_default();
            for task in tasks {
                task.stop();
            }
        }
    }

    async fn run_remote_video_stream_task(
        track_sid: String,
        mut stream: NativeVideoStream,
        mut cancel_rx: watch::Receiver<bool>,
        controller: Arc<Mutex<VideoStageController>>,
        expected_room_gen: u64,
        room_generation: Arc<AtomicU64>,
    ) {
        let mut rgba_buf = Vec::<u8>::new();
        loop {
            if *cancel_rx.borrow() || room_generation.load(Ordering::Acquire) != expected_room_gen {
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
                    if room_generation.load(Ordering::Acquire) != expected_room_gen {
                        break;
                    }
                    let src_w = frame.buffer.width();
                    let src_h = frame.buffer.height();
                    if src_w == 0 || src_h == 0 {
                        continue;
                    }
                    let (dst_w, dst_h) = compute_scaled_dimensions(
                        src_w,
                        src_h,
                        MAX_VIDEO_WIDTH,
                        MAX_VIDEO_HEIGHT,
                    );
                    if dst_w == 0 || dst_h == 0 {
                        continue;
                    }
                    let mut i420 = frame.buffer.to_i420();
                    if dst_w != src_w || dst_h != src_h {
                        i420 = i420.scale(dst_w as i32, dst_h as i32);
                    }
                    let (stride_y, stride_u, stride_v) = i420.strides();
                    let (data_y, data_u, data_v) = i420.data();
                    let dst_stride = dst_w.saturating_mul(4);
                    let needed = (dst_stride as usize).saturating_mul(dst_h as usize);
                    rgba_buf.resize(needed, 0);

                    // CRITICAL: On little-endian hosts, libyuv::I420ToABGR
                    // writes tightly-packed [R, G, B, A] (RGBA8888), whereas
                    // libyuv::I420ToRGBA writes [A, B, G, R].
                    yuv_helper::i420_to_abgr(
                        data_y,
                        stride_y,
                        data_u,
                        stride_u,
                        data_v,
                        stride_v,
                        &mut rgba_buf,
                        dst_stride,
                        dst_w as i32,
                        dst_h as i32,
                    );

                    if let Ok(mut ctrl) = controller.lock() {
                        let _ = ctrl.store_video_frame_rgba(
                            &track_sid,
                            dst_w,
                            dst_h,
                            dst_stride,
                            frame.timestamp_us,
                            &rgba_buf,
                        );
                    }
                }
            }
        }
        stream.close();
    }

    fn run_screen_capture_thread(
        config: ScreenSharePublishConfig,
        target_w: u32,
        target_h: u32,
        fps: u32,
        native_source: NativeVideoSource,
        stop_flag: Arc<AtomicBool>,
        init_tx: oneshot::Sender<Result<(), String>>,
    ) {
        let mut opts = DesktopCapturerOptions::new(DesktopCaptureSourceType::Screen);
        opts.set_include_cursor(config.include_cursor);
        let Some(mut capturer) = DesktopCapturer::new(opts) else {
            let _ = init_tx.send(Err(
                "DesktopCapturer unavailable or screen capture permission denied".to_string(),
            ));
            return;
        };

        let sources = capturer.get_source_list();
        let selected_source = if let Some(requested_id) = config.source_id {
            sources.into_iter().find(|s| s.id() == requested_id)
        } else {
            sources.into_iter().next()
        };

        let callback_stop = Arc::clone(&stop_flag);
        capturer.start_capture(selected_source, move |result| {
            if callback_stop.load(Ordering::Acquire) {
                return;
            }
            let Ok(frame) = result else {
                if matches!(result, Err(CaptureError::Permanent)) {
                    callback_stop.store(true, Ordering::Release);
                }
                return;
            };
            let src_w = frame.width().max(0) as u32;
            let src_h = frame.height().max(0) as u32;
            if src_w == 0 || src_h == 0 {
                return;
            }
            let mut i420 = I420Buffer::new(src_w, src_h);
            let (stride_y, stride_u, stride_v) = i420.strides();
            let (data_y, data_u, data_v) = i420.data_mut();
            yuv_helper::argb_to_i420(
                frame.data(),
                frame.stride(),
                data_y,
                stride_y,
                data_u,
                stride_u,
                data_v,
                stride_v,
                src_w as i32,
                src_h as i32,
            );
            let (scaled_w, scaled_h) = compute_scaled_dimensions(src_w, src_h, target_w, target_h);
            let out_buf =
                if scaled_w > 0 && scaled_h > 0 && (scaled_w != src_w || scaled_h != src_h) {
                    i420.scale(scaled_w as i32, scaled_h as i32)
                } else {
                    i420
                };
            let timestamp_us = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .map(|d| d.as_micros() as i64)
                .unwrap_or(0);
            native_source.capture_frame(&VideoFrame {
                rotation: VideoRotation::VideoRotation0,
                timestamp_us,
                frame_metadata: None,
                buffer: out_buf,
            });
        });

        let _ = init_tx.send(Ok(()));

        let frame_interval = Duration::from_micros((1_000_000u64 / u64::from(fps.max(1))).max(1));
        while !stop_flag.load(Ordering::Acquire) {
            let started = Instant::now();
            capturer.capture_frame();
            let elapsed = started.elapsed();
            if elapsed < frame_interval {
                std::thread::sleep(frame_interval - elapsed);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn screen_share_preset_specs_match_contract() {
        assert_eq!(ScreenSharePreset::P720Fps30.as_str(), "720p30");
        assert_eq!(ScreenSharePreset::P720Fps30.width(), 1280);
        assert_eq!(ScreenSharePreset::P720Fps30.height(), 720);
        assert_eq!(ScreenSharePreset::P720Fps30.fps(), 30);
        assert_eq!(ScreenSharePreset::P720Fps30.max_bitrate_bps(), 2_500_000);

        assert_eq!(ScreenSharePreset::P1080Fps60.as_str(), "1080p60");
        assert_eq!(ScreenSharePreset::P1080Fps60.width(), 1920);
        assert_eq!(ScreenSharePreset::P1080Fps60.height(), 1080);
        assert_eq!(ScreenSharePreset::P1080Fps60.fps(), 60);
        assert_eq!(ScreenSharePreset::P1080Fps60.max_bitrate_bps(), 6_000_000);

        let default_cfg = ScreenSharePublishConfig::parse_json(None).unwrap();
        assert_eq!(default_cfg.preset, ScreenSharePreset::P720Fps30);
        assert!(!default_cfg.include_cursor);
        assert_eq!(default_cfg.source_id, None);

        let parsed = ScreenSharePublishConfig::parse_json(Some(
            r#"{"preset":"1080p60","include_cursor":true,"source_id":42}"#,
        ))
        .unwrap();
        assert_eq!(parsed.preset, ScreenSharePreset::P1080Fps60);
        assert!(parsed.include_cursor);
        assert_eq!(parsed.source_id, Some(42));

        assert!(ScreenSharePublishConfig::parse_json(Some(r#"{"preset":"4k120"}"#)).is_err());
        assert!(ScreenSharePublishConfig::parse_json(Some("not-json")).is_err());
    }

    #[test]
    fn volume_clamp_and_pcm_gain_handle_nan_and_hard_mute() {
        assert_eq!(clamp_screen_audio_volume(f32::NAN), 1.0);
        assert_eq!(clamp_screen_audio_volume(f32::INFINITY), 1.0);
        assert_eq!(clamp_screen_audio_volume(f32::NEG_INFINITY), 1.0);
        assert_eq!(clamp_screen_audio_volume(-0.5), 0.0);
        assert_eq!(clamp_screen_audio_volume(1.8), 1.0);
        assert_eq!(clamp_screen_audio_volume(0.35), 0.35);

        assert!(is_screen_audio_hard_muted(0.0));
        assert!(is_screen_audio_hard_muted(0.001));
        assert!(!is_screen_audio_hard_muted(0.002));
        assert!(!is_screen_audio_hard_muted(f32::NAN));

        let mut samples = [1000i16, -1000, 2000, -2000];
        apply_pcm_i16_gain(&mut samples, 0.5);
        assert_eq!(samples, [500, -500, 1000, -1000]);

        apply_pcm_i16_gain(&mut samples, 0.001);
        assert_eq!(samples, [0, 0, 0, 0]);
    }

    #[test]
    fn scaled_dimensions_preserve_aspect_ratio_and_cap_1080p() {
        assert_eq!(
            compute_scaled_dimensions(1280, 720, 1920, 1080),
            (1280, 720)
        );
        assert_eq!(
            compute_scaled_dimensions(1920, 1080, 1920, 1080),
            (1920, 1080)
        );
        assert_eq!(
            compute_scaled_dimensions(3840, 2160, 1920, 1080),
            (1920, 1080)
        );
        assert_eq!(
            compute_scaled_dimensions(2560, 1440, 1920, 1080),
            (1920, 1080)
        );
        let (w, h) = compute_scaled_dimensions(3440, 1440, 1920, 1080);
        assert!(w <= 1920 && h <= 1080);
        assert_eq!(w % 2, 0);
        assert_eq!(h % 2, 0);
        assert_eq!(compute_scaled_dimensions(0, 720, 1920, 1080), (0, 0));
    }

    #[test]
    fn i420_to_rgba8888_reference_produces_rgb_byte_order() {
        // 2x2 solid red-ish BT.601 color: Y=81, U=90, V=240
        let y = [81u8; 4];
        let u = [90u8; 1];
        let v = [240u8; 1];
        let mut rgba = [0u8; 16];
        i420_to_rgba8888_reference(&y, 2, &u, 1, &v, 1, 2, 2, &mut rgba, 8).unwrap();
        // Verify [R, G, B, A] ordering: red dominates green and blue, alpha is 255.
        assert!(rgba[0] > 200, "R channel expected high, got {}", rgba[0]);
        assert!(rgba[1] < 40, "G channel expected low, got {}", rgba[1]);
        assert!(rgba[2] < 40, "B channel expected low, got {}", rgba[2]);
        assert_eq!(rgba[3], 255, "A channel expected 255");
    }

    #[test]
    fn rgba_frame_buffer_handles_stride_compaction_drop_count_and_retry() {
        let mut buf = RgbaFrameBuffer::new();
        let mut out = [0u8; 16];
        assert_eq!(buf.poll_into(&mut out), Err(VideoStageError::NoFrame));

        // 2x2 image with padded source stride = 12 (8 useful bytes + 4 pad bytes per row).
        let src = [
            10, 20, 30, 255, 40, 50, 60, 255, 0xAA, 0xAA, 0xAA, 0xAA, 70, 80, 90, 255, 100, 110,
            120, 255, 0xBB, 0xBB, 0xBB, 0xBB,
        ];
        buf.store_rgba(2, 2, 12, 100, &src).unwrap();
        // Overwriting unread frame increments dropped_frames.
        buf.store_rgba(2, 2, 12, 200, &src).unwrap();
        assert_eq!(buf.dropped_frames(), 1);

        let mut tiny = [0u8; 8];
        assert_eq!(
            buf.poll_into(&mut tiny),
            Err(VideoStageError::BufferTooSmall {
                width: 2,
                height: 2,
                stride: 8,
            })
        );
        // Frame remains unread after BufferTooSmall.
        assert!(buf.has_unread_frame());

        let copied = buf.poll_into(&mut out).unwrap();
        assert_eq!(
            copied,
            FrameCopyResult {
                width: 2,
                height: 2,
                stride: 8,
                timestamp_us: 200,
            }
        );
        assert_eq!(
            out,
            [10, 20, 30, 255, 40, 50, 60, 255, 70, 80, 90, 255, 100, 110, 120, 255]
        );
        assert_eq!(buf.poll_into(&mut out), Err(VideoStageError::NoFrame));
    }

    #[test]
    fn controller_enforces_max_two_subscriptions_and_protects_microphone() {
        let mut ctrl = VideoStageController::new();
        for (sid, id) in [
            ("TR_V1", "alice"),
            ("TR_V2", "bob"),
            ("TR_V3", "whip-room1"),
        ] {
            let src = if id.starts_with("whip") {
                LiveVideoTrackSource::Unknown
            } else {
                LiveVideoTrackSource::ScreenShare
            };
            ctrl.upsert_video_track(
                sid.into(),
                id.into(),
                id.into(),
                src,
                false,
                false,
                1280,
                720,
                false,
            );
        }

        // Audio tracks: microphone must never be touched by default volume changes.
        ctrl.register_audio_track("TR_MIC".into(), "alice".into(), true, false, false, false);
        ctrl.register_audio_track("TR_SA1".into(), "alice".into(), false, true, false, false);
        // WHIP unknown audio track promoted because participant "whip-room1" publishes video.
        ctrl.register_audio_track(
            "TR_WHIP_A".into(),
            "whip-room1".into(),
            false,
            false,
            true,
            false,
        );

        assert!(ctrl
            .request_video_track_subscription("TR_V1", true)
            .unwrap());
        assert!(ctrl
            .request_video_track_subscription("TR_V2", true)
            .unwrap());
        assert!(matches!(
            ctrl.request_video_track_subscription("TR_V3", true),
            Err(VideoStageError::LimitExceeded(_))
        ));
        assert!(ctrl
            .request_video_track_subscription("TR_V1", false)
            .unwrap());
        assert!(ctrl
            .request_video_track_subscription("TR_V3", true)
            .unwrap());

        // Global screen audio mute affects screen/WHIP audio, never microphone.
        let (vol, affected) = ctrl.set_screen_audio_volume(None, 0.0).unwrap();
        assert_eq!(vol, 0.0);
        assert_eq!(affected.len(), 2);
        assert!(ctrl.is_audio_track_hard_muted("TR_SA1"));
        assert!(ctrl.is_audio_track_hard_muted("TR_WHIP_A"));
        assert!(!ctrl.is_audio_track_hard_muted("TR_MIC"));

        // Explicitly targeting a microphone track is rejected.
        assert!(matches!(
            ctrl.set_screen_audio_volume(Some("TR_MIC"), 0.0),
            Err(VideoStageError::InvalidArg(_))
        ));

        let snap = ctrl.snapshot(false);
        assert_eq!(snap.max_concurrent_streams, 2);
        assert_eq!(snap.subscribed_video_count, 2);
        assert!(snap
            .screen_audio_tracks
            .iter()
            .all(|a| !a.effective_enabled && a.volume_backend == SCREEN_AUDIO_VOLUME_BACKEND));
    }

    #[test]
    fn sanitize_stage_error_redacts_tokens_keys_and_endpoints() {
        let raw = "connect failed wss://private.example.internal/rtc?token=abc123 stream_key=sk_live_secret Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig";
        let sanitized = sanitize_stage_error(raw);
        assert!(!sanitized.contains("private.example.internal"));
        assert!(!sanitized.contains("sk_live_secret"));
        assert!(!sanitized.contains("eyJhbGci"));
        assert!(!sanitized.contains("abc123"));
    }

    #[test]
    fn reset_primary_tracks_preserving_stream_keeps_stream_owned_state() {
        let mut ctrl = VideoStageController::new();
        ctrl.upsert_video_track(
            "v-primary".to_string(),
            "alice".to_string(),
            "Alice".to_string(),
            LiveVideoTrackSource::ScreenShare,
            true,
            false,
            1280,
            720,
            false,
        );
        ctrl.upsert_video_track(
            "v-stream".to_string(),
            "bob".to_string(),
            "Bob".to_string(),
            LiveVideoTrackSource::ScreenShare,
            true,
            false,
            1920,
            1080,
            false,
        );
        ctrl.register_audio_track(
            "a-mic".to_string(),
            "alice".to_string(),
            true,
            false,
            false,
            false,
        );
        ctrl.register_audio_track(
            "a-primary-screen".to_string(),
            "alice".to_string(),
            false,
            true,
            false,
            false,
        );
        ctrl.register_audio_track(
            "a-stream-screen".to_string(),
            "bob".to_string(),
            false,
            true,
            false,
            false,
        );
        ctrl.set_local_screen_share_state(
            true,
            ScreenSharePreset::P1080Fps60,
            Some("local-stream-ss".to_string()),
            None,
        );

        let keep_v = HashSet::from(["v-stream".to_string()]);
        let keep_a = HashSet::from(["a-stream-screen".to_string()]);
        ctrl.reset_primary_tracks_preserving_stream(&keep_v, &keep_a, false);

        let snap = ctrl.snapshot(false);
        assert_eq!(snap.video_tracks.len(), 1);
        assert_eq!(snap.video_tracks[0].track_sid, "v-stream");
        assert_eq!(snap.screen_audio_tracks.len(), 1);
        assert_eq!(snap.screen_audio_tracks[0].track_sid, "a-stream-screen");
        assert!(snap.local_screen_share.enabled);
        assert_eq!(
            snap.local_screen_share.track_sid.as_deref(),
            Some("local-stream-ss")
        );
        assert_eq!(snap.subscribed_video_count, 1);

        // When reset_local_screen == true, local screen share resets while stream tracks remain.
        ctrl.reset_primary_tracks_preserving_stream(&keep_v, &keep_a, true);
        let snap2 = ctrl.snapshot(false);
        assert!(!snap2.local_screen_share.enabled);
        assert_eq!(snap2.video_tracks.len(), 1);
    }
}
