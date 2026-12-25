//! Headless pure-Rust presentation logic for the Apple-benchmark iMessage chat
//! experience (`docs/ui-reference/imessage-chat/README.md`).
//!
//! Contains zero GTK/GLib imports so every grouping rule, corner-radius matrix,
//! tail suppression rule, time-separator bucketing, typing wave calculation,
//! entrance-motion curve, Photo Stack cycling/bounds clamping, clipboard paste
//! routing decision, and Quick Look `Space` key arbitration is exhaustively
//! unit-tested under `cargo test -p mumbo-linux --no-default-features`.

use crate::attachments::infer_image_mime_from_filename;
use crate::state::ChannelMessage;

/// Outer corner radius (px) for standalone bubbles and non-grouped edges.
pub const OUTER_CORNER_RADIUS: i32 = 18;
/// Tighter corner radius (px) along the sender edge between grouped bubbles.
pub const GROUPED_CORNER_RADIUS: i32 = 5;
/// Horizontal reach (px) of the curved Bézier bottom tail beyond the bubble body.
pub const TAIL_WIDTH: i32 = 7;
/// Vertical span (px) of the curved Bézier bottom tail from the bottom edge.
pub const TAIL_HEIGHT: i32 = 11;
/// Minimum silence gap (seconds) that inserts a centered time separator (`15 min`).
pub const TIMESTAMP_GAP_SECONDS: i64 = 900;
/// Minimum silence gap (minutes) matching [`TIMESTAMP_GAP_SECONDS`].
pub const TIMESTAMP_GAP_MINUTES: u32 = 15;

/// Typing indicator dot diameter (px).
pub const TYPING_DOT_DIAMETER: f64 = 6.5;
/// Gap between adjacent typing dots (px).
pub const TYPING_DOT_SPACING: f64 = 4.0;
/// Peak upward displacement (px) of oscillating typing dots.
pub const TYPING_DOT_WAVE_OFFSET: f64 = -3.5;
/// Phase delay (seconds) between consecutive typing dots.
pub const TYPING_DOT_STAGGER_SECONDS: f64 = 0.16;
/// Full oscillation wave period (seconds).
pub const TYPING_DOT_CYCLE_DURATION: f64 = 0.96;
/// Static dot opacity when reduced motion is enabled.
pub const TYPING_REDUCED_MOTION_OPACITY: f64 = 0.45;

/// Diameter (px) of the circular floating glass scroll-to-bottom button.
pub const SCROLL_TO_BOTTOM_BUTTON_SIZE: i32 = 36;
/// Distance (px) above the bottom before showing the scroll-to-bottom pill.
pub const SCROLL_TO_BOTTOM_THRESHOLD_PX: f64 = 80.0;

/// Entrance animation durations (ms).
pub const OUTGOING_ENTRANCE_DURATION_MS: f64 = 340.0;
pub const INCOMING_ENTRANCE_DURATION_MS: f64 = 380.0;
pub const REDUCED_MOTION_FADE_DURATION_MS: f64 = 150.0;
/// Quick Look open/close transition durations (ms).
pub const GALLERY_TRANSITION_DURATION_MS: f64 = 240.0;

/// Maximum rendered card layers inside a fanned Photo Stack deck.
pub const PHOTO_STACK_MAX_VISIBLE_LAYERS: usize = 4;
/// Alternating fan rotation angles (degrees). Layer 0 (top card) is `0°`.
pub const PHOTO_STACK_FAN_ANGLES_DEG: [f64; 4] = [0.0, -4.5, 4.8, -3.2];
/// Front-to-back layer offsets (px).
pub const PHOTO_STACK_LAYER_OFFSETS: [(f64, f64); 4] =
    [(0.0, 0.0), (-10.0, 3.0), (11.0, 4.0), (-6.0, 6.0)];
/// Strictly decreasing front-to-back layer scale factors.
pub const PHOTO_STACK_LAYER_SCALES: [f64; 4] = [1.0, 0.96, 0.92, 0.88];
/// Horizontal drag commit threshold (px) to flip the top Photo Stack card.
pub const PHOTO_STACK_SWIPE_THRESHOLD_PX: f64 = 48.0;
/// Maximum card dimensions (px) in fanned `.stack` mode.
pub const PHOTO_STACK_CARD_MAX_WIDTH: u32 = 248;
pub const PHOTO_STACK_CARD_MAX_HEIGHT: u32 = 212;
/// Horizontal/vertical bleed reserved around the deck so rotated cards never clip.
pub const PHOTO_STACK_H_MARGIN: i32 = 18;
pub const PHOTO_STACK_V_MARGIN: i32 = 10;
/// Fixed compact tile dimensions (px) for 2-column `.grid` mode.
pub const PHOTO_STACK_GRID_TILE_WIDTH: i32 = 136;
pub const PHOTO_STACK_GRID_TILE_HEIGHT: i32 = 120;
/// Spacing (px) between tiles in 2-column `.grid` mode.
pub const PHOTO_STACK_GRID_SPACING: u32 = 6;
/// Corner radius (px) for single frameless photos, stack cards, and grid tiles.
pub const SINGLE_IMAGE_CORNER_RADIUS: i32 = 16;
pub const PHOTO_STACK_CORNER_RADIUS: i32 = 18;
pub const PHOTO_STACK_GRID_CORNER_RADIUS: i32 = 12;

/// Default outer capsule height (px) for chat sender header pills (`docs/ui-reference/neomumble-chrome-v3/README.md`).
pub const SENDER_PILL_DEFAULT_HEIGHT: f64 = 24.0;
/// Equal leading, top, and bottom inset (px) keeping the circular avatar concentric with the capsule.
pub const SENDER_PILL_PADDING: f64 = 3.0;
/// Trailing horizontal padding (px) beside the sender label and timestamp.
pub const SENDER_PILL_TRAILING_PADDING: f64 = 10.0;
/// Minimum circular avatar diameter (px) enforced inside sender pills.
pub const SENDER_PILL_MIN_AVATAR_DIAMETER: f64 = 12.0;

/// Exact concentric circle-in-capsule metrics for chat sender header pills.
///
/// Guarantees `D = H - 2 * p`, `R = H / 2`, `r = R - p`, and avatar center
/// `(R, R)` matching the outer capsule's leading semicircle center (or
/// `(total_width - R, R)` when mirrored for outgoing/local messages).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct SenderPillMetrics {
    pub height: f64,
    pub outer_radius: f64,
    pub padding: f64,
    pub trailing_padding: f64,
    pub avatar_diameter: f64,
    pub avatar_radius: f64,
    pub avatar_center_x: f64,
    pub avatar_center_y: f64,
}

impl SenderPillMetrics {
    /// Returns the horizontal center of the circular avatar badge when mirrored
    /// to the trailing edge of a pill with width `total_width`.
    pub fn avatar_center_mirrored_x(&self, total_width: f64) -> f64 {
        total_width - self.outer_radius
    }
}

/// Computes concentric sender-pill metrics for a given `content_height` and equal inset `padding`.
pub fn sender_pill_metrics(content_height: f64, padding: f64) -> SenderPillMetrics {
    let p = if padding.is_finite() {
        padding.max(0.0)
    } else {
        SENDER_PILL_PADDING
    };
    let min_height = 2.0 * p + SENDER_PILL_MIN_AVATAR_DIAMETER;
    let h = if content_height.is_finite() {
        content_height.max(min_height)
    } else {
        SENDER_PILL_DEFAULT_HEIGHT.max(min_height)
    };
    let r = h * 0.5;
    let d = h - 2.0 * p;
    SenderPillMetrics {
        height: h,
        outer_radius: r,
        padding: p,
        trailing_padding: SENDER_PILL_TRAILING_PADDING,
        avatar_diameter: d,
        avatar_radius: d * 0.5,
        avatar_center_x: r,
        avatar_center_y: r,
    }
}

/// Returns the default `24px` concentric sender-pill metrics (`p = 3px`, `D = 18px`, `R = 12px`).
pub fn default_sender_pill_metrics() -> SenderPillMetrics {
    sender_pill_metrics(SENDER_PILL_DEFAULT_HEIGHT, SENDER_PILL_PADDING)
}

/// Position of a chat bubble within a consecutive same-sender message run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum BubblePosition {
    Single,
    First,
    Middle,
    Last,
}

impl BubblePosition {
    /// Classifies item `index` inside a run of `count` consecutive messages.
    pub const fn classify(count: usize, index: usize) -> Self {
        if count <= 1 {
            return Self::Single;
        }
        if index == 0 {
            Self::First
        } else if index + 1 >= count {
            Self::Last
        } else {
            Self::Middle
        }
    }

    /// Whether this position normally carries a curved bottom tail.
    pub const fn shows_tail(self) -> bool {
        matches!(self, Self::Single | Self::Last)
    }

    /// Suppresses the text bubble tail when image attachments immediately follow
    /// inside the same message so the visual endpoint stays crisp.
    pub const fn effective_shows_tail(self, has_trailing_attachments: bool) -> bool {
        !has_trailing_attachments && self.shows_tail()
    }

    /// CSS modifier class applied alongside `.mumbo-bubble-outgoing` / `.mumbo-bubble-incoming`.
    pub const fn css_class(self) -> &'static str {
        match self {
            Self::Single => "mumbo-pos-single",
            Self::First => "mumbo-pos-first",
            Self::Middle => "mumbo-pos-middle",
            Self::Last => "mumbo-pos-last",
        }
    }
}

/// Logical horizontal side of a chat bubble (mirrors cleanly for RTL layouts).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum BubbleSide {
    Leading,
    Trailing,
}

/// Physical corner radii in CSS order (`top-left`, `top-right`, `bottom-right`, `bottom-left`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CornerRadii {
    pub top_left: i32,
    pub top_right: i32,
    pub bottom_right: i32,
    pub bottom_left: i32,
}

impl CornerRadii {
    /// Resolves uniform bubble corner radii across all four corners matching
    /// `docs/ui-reference/imessage-chat-v2/README.md` (zero inner-corner pinching).
    pub const fn uniform(radius: i32) -> Self {
        Self {
            top_left: radius,
            top_right: radius,
            bottom_right: radius,
            bottom_left: radius,
        }
    }

    /// Resolves bubble corner radii (uniform `18px` on all four corners across
    /// every position and side in both LTR and RTL).
    pub const fn resolve(_position: BubblePosition, _side: BubbleSide, _is_rtl: bool) -> Self {
        Self::uniform(OUTER_CORNER_RADIUS)
    }

    /// Returns whether the tail renders on the physical right edge after RTL mirroring.
    pub const fn tail_on_physical_right(side: BubbleSide, is_rtl: bool) -> bool {
        matches!(
            (side, is_rtl),
            (BubbleSide::Trailing, false) | (BubbleSide::Leading, true)
        )
    }
}

/// Returns `true` when `current` continues the same consecutive visual bubble group as `previous`.
pub fn is_same_bubble_group(previous: Option<&ChannelMessage>, current: &ChannelMessage) -> bool {
    if current.is_system {
        return false;
    }
    let Some(prev) = previous else {
        return false;
    };
    !prev.is_system
        && prev.sender_identity == current.sender_identity
        && prev.is_local == current.is_local
        && prev.is_direct == current.is_direct
        && prev.direct_peer == current.direct_peer
        && prev.timestamp_label == current.timestamp_label
}

/// Classifies the [`BubblePosition`] for every message in `messages`.
///
/// System messages always receive [`BubblePosition::Single`] and split adjacent runs.
pub fn classify_message_positions(messages: &[ChannelMessage]) -> Vec<BubblePosition> {
    let mut positions = vec![BubblePosition::Single; messages.len()];
    let mut i = 0;
    while i < messages.len() {
        if messages[i].is_system {
            positions[i] = BubblePosition::Single;
            i += 1;
            continue;
        }
        let start = i;
        let mut end = i + 1;
        while end < messages.len() && is_same_bubble_group(Some(&messages[end - 1]), &messages[end])
        {
            end += 1;
        }
        let count = end - start;
        for (offset, slot) in positions[start..end].iter_mut().enumerate() {
            *slot = BubblePosition::classify(count, offset);
        }
        i = end;
    }
    positions
}

/// Extracts `(day_prefix, minutes_since_midnight)` from labels like `"01:52"`,
/// `"Today 01:52"`, or `"Yesterday 23:45"`.
pub fn parse_timestamp_bucket(label: &str) -> Option<(Option<&str>, u32)> {
    let trimmed = label.trim();
    if trimmed.is_empty() {
        return None;
    }
    let (prefix, clock) = match trimmed.rsplit_once(' ') {
        Some((p, c)) if c.contains(':') => (Some(p.trim()), c.trim()),
        _ => (None, trimmed),
    };
    let (hh, mm) = clock.split_once(':')?;
    let hour: u32 = hh.parse().ok()?;
    let minute: u32 = mm.parse().ok()?;
    if hour > 23 || minute > 59 {
        return None;
    }
    Some((prefix, hour * 60 + minute))
}

/// Determines whether a centered time separator header renders **above** `current`
/// (first message, day prefix change, or silence gap `>= 15 min`).
pub fn should_show_time_separator(
    previous_non_system: Option<&ChannelMessage>,
    current: &ChannelMessage,
) -> bool {
    if current.is_system || current.timestamp_label.trim().is_empty() {
        return false;
    }
    let Some(prev) = previous_non_system else {
        return true;
    };
    if prev.timestamp_label == current.timestamp_label {
        return false;
    }
    match (
        parse_timestamp_bucket(&prev.timestamp_label),
        parse_timestamp_bucket(&current.timestamp_label),
    ) {
        (Some((prev_day, prev_min)), Some((curr_day, curr_min))) => {
            if prev_day != curr_day {
                return true;
            }
            if curr_min < prev_min {
                // Midnight wrap or date jump.
                return true;
            }
            curr_min - prev_min >= TIMESTAMP_GAP_MINUTES
        }
        _ => true,
    }
}

/// Formats a centered time-separator label (matching Apple's `"Today HH:MM"` style).
pub fn format_time_separator_label(timestamp_label: &str) -> String {
    let trimmed = timestamp_label.trim();
    if trimmed.is_empty() {
        return String::new();
    }
    if trimmed.contains(' ') {
        trimmed.to_string()
    } else {
        format!("Today {trimmed}")
    }
}

/// Lightweight delivery / read-receipt status subtitle for outgoing messages.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DeliveryCaption {
    None,
    Sending,
    Delivered,
    Read,
    ReadBy(usize),
    Failed(String),
}

impl DeliveryCaption {
    pub fn label(&self) -> Option<String> {
        match self {
            Self::None => None,
            Self::Sending => Some("Sending…".to_string()),
            Self::Delivered => Some("Delivered".to_string()),
            Self::Read => Some("Read".to_string()),
            Self::ReadBy(n) => Some(format!("Read by {n}")),
            Self::Failed(reason) => Some(if reason.is_empty() {
                "Not sent".to_string()
            } else {
                reason.clone()
            }),
        }
    }
}

/// Resolves the delivery caption for `messages[index]` — renders `"Delivered"`
/// solely beneath the latest outgoing non-system message.
pub fn resolve_delivery_caption(messages: &[ChannelMessage], index: usize) -> DeliveryCaption {
    resolve_delivery_caption_with_receipts(messages, index, false, 0)
}

/// Resolves the delivery / read-receipt caption for `messages[index]`:
/// - Direct message covered by peer cursor -> `"Read"`
/// - Channel message covered by `N >= 1` other readers -> `"Read by N"`
/// - Otherwise latest outgoing non-system message -> `"Delivered"`
pub fn resolve_delivery_caption_with_receipts(
    messages: &[ChannelMessage],
    index: usize,
    is_direct_read: bool,
    channel_reader_count: usize,
) -> DeliveryCaption {
    let Some(msg) = messages.get(index) else {
        return DeliveryCaption::None;
    };
    if msg.is_system || !msg.is_local {
        return DeliveryCaption::None;
    }
    let latest_outgoing = messages.iter().rposition(|m| !m.is_system && m.is_local);
    if latest_outgoing != Some(index) {
        return DeliveryCaption::None;
    }
    if msg.is_direct && is_direct_read {
        DeliveryCaption::Read
    } else if !msg.is_direct && channel_reader_count > 0 {
        DeliveryCaption::ReadBy(channel_reader_count)
    } else {
        DeliveryCaption::Delivered
    }
}

/// Formats a sidebar unread badge count capped at `"99+"`. Returns `None` when `count == 0`.
pub fn format_unread_badge(count: u64) -> Option<String> {
    if count == 0 {
        None
    } else if count > 99 {
        Some("99+".to_string())
    } else {
        Some(count.to_string())
    }
}

/// Returns `true` when the embedded composer `↑` send button should be visible
/// (non-whitespace text or at least one pending attachment exists).
pub fn should_show_send_button(draft_text: &str, pending_attachment_count: usize) -> bool {
    !draft_text.trim().is_empty() || pending_attachment_count > 0
}

/// Returns `true` when the timeline container is allowed to trigger swipe-for-timestamp
/// reveal (never while a Photo Stack drag or pointer interaction lock is active).
pub const fn should_allow_timeline_timestamp_swipe(
    photo_stack_pointer_inside: bool,
    photo_stack_dragging: bool,
) -> bool {
    !photo_stack_pointer_inside && !photo_stack_dragging
}

/// Minimum drag distance (px) before Photo Stack locks drag direction.
pub const PHOTO_STACK_DRAG_LOCK_DISTANCE_PX: f64 = 6.0;

/// Drag direction classification for Photo Stack gesture deconfliction.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PhotoStackDragLock {
    Undecided,
    Horizontal,
    Vertical,
}

/// Classifies a Photo Stack drag delta once `max(|dx|, |dy|) >= 6px`.
pub fn classify_photo_stack_drag(dx: f64, dy: f64) -> PhotoStackDragLock {
    if !dx.is_finite() || !dy.is_finite() {
        return PhotoStackDragLock::Undecided;
    }
    if dx.abs().max(dy.abs()) < PHOTO_STACK_DRAG_LOCK_DISTANCE_PX {
        return PhotoStackDragLock::Undecided;
    }
    if dx.abs() >= dy.abs() * 0.9 {
        PhotoStackDragLock::Horizontal
    } else {
        PhotoStackDragLock::Vertical
    }
}

/// Computes the vertical wave offset (px) for typing indicator dot `dot_index`.
/// Returns `0.0` when `reduced_motion` is `true`.
pub fn typing_dot_offset(dot_index: usize, time_seconds: f64, reduced_motion: bool) -> f64 {
    if reduced_motion {
        return 0.0;
    }
    let phase =
        (time_seconds - dot_index as f64 * TYPING_DOT_STAGGER_SECONDS) / TYPING_DOT_CYCLE_DURATION;
    let wave = (phase * 2.0 * std::f64::consts::PI).sin().max(0.0);
    wave * TYPING_DOT_WAVE_OFFSET
}

/// Computes the opacity for typing indicator dot `dot_index`.
/// Returns static `0.45` when `reduced_motion` is `true`.
pub fn typing_dot_opacity(dot_index: usize, time_seconds: f64, reduced_motion: bool) -> f64 {
    if reduced_motion {
        return TYPING_REDUCED_MOTION_OPACITY;
    }
    let phase =
        (time_seconds - dot_index as f64 * TYPING_DOT_STAGGER_SECONDS) / TYPING_DOT_CYCLE_DURATION;
    let wave = (phase * 2.0 * std::f64::consts::PI).sin().max(0.0);
    0.36 + 0.54 * wave
}

/// Builds a concise accessible summary for active typing participants.
pub fn typing_accessibility_summary(participants: &[String]) -> String {
    let cleaned: Vec<&str> = participants
        .iter()
        .map(|s| s.trim())
        .filter(|s| !s.is_empty())
        .collect();
    match cleaned.as_slice() {
        [] => String::new(),
        [one] => format!("{one} typing"),
        [one, two] => format!("{one} and {two} typing"),
        [one, two, rest @ ..] => format!("{one}, {two}, and {} more typing", rest.len()),
    }
}

/// Initial spatial offset `(dx, dy)` for message entrance motion (`(0, 0)` under reduced motion).
pub const fn message_entrance_offset(is_outgoing: bool, reduced_motion: bool) -> (f64, f64) {
    if reduced_motion {
        return (0.0, 0.0);
    }
    if is_outgoing {
        (14.0, 18.0)
    } else {
        (-10.0, 8.0)
    }
}

/// Initial scale factor for message entrance motion (`1.0` under reduced motion).
pub const fn message_entrance_scale(is_outgoing: bool, reduced_motion: bool) -> f64 {
    if reduced_motion {
        return 1.0;
    }
    if is_outgoing {
        0.92
    } else {
        0.94
    }
}

/// Returns `true` when the chat scroll viewport is far enough above the bottom
/// to reveal the floating glass scroll-to-bottom button.
pub fn should_show_scroll_to_bottom(upper: f64, value: f64, page_size: f64) -> bool {
    if !upper.is_finite() || !value.is_finite() || !page_size.is_finite() {
        return false;
    }
    (upper - (value + page_size)) > SCROLL_TO_BOTTOM_THRESHOLD_PX
}

/// Display layout mode for multi-image attachments (2+ images).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum PhotoStackMode {
    #[default]
    Stack,
    Grid,
}

impl PhotoStackMode {
    pub fn toggle(&mut self) {
        *self = match *self {
            Self::Stack => Self::Grid,
            Self::Grid => Self::Stack,
        };
    }
}

/// Pure state helper governing fanned Photo Stack cycling, safe bounds clamping
/// when lists shrink, badge formatting, Stack/Grid mode toggling, and accessibility.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoStackState {
    count: usize,
    active_index: usize,
    mode: PhotoStackMode,
}

impl PhotoStackState {
    pub fn new(count: usize, initial_index: usize, initial_mode: PhotoStackMode) -> Self {
        let active_index = if count > 0 { initial_index % count } else { 0 };
        let mode = if count >= 2 {
            initial_mode
        } else {
            PhotoStackMode::Stack
        };
        Self {
            count,
            active_index,
            mode,
        }
    }

    pub const fn count(&self) -> usize {
        self.count
    }

    pub const fn active_index(&self) -> usize {
        self.active_index
    }

    pub const fn mode(&self) -> PhotoStackMode {
        self.mode
    }

    pub const fn is_stackable(&self) -> bool {
        self.count >= 2
    }

    /// Clamps `self` safely to `new_count` so shrinking attachment lists never index OOB.
    pub fn clamped(&self, new_count: usize) -> Self {
        if new_count == self.count {
            return self.clone();
        }
        if new_count == 0 {
            return Self {
                count: 0,
                active_index: 0,
                mode: PhotoStackMode::Stack,
            };
        }
        Self {
            count: new_count,
            active_index: self.active_index.min(new_count - 1),
            mode: if new_count >= 2 {
                self.mode
            } else {
                PhotoStackMode::Stack
            },
        }
    }

    /// Mutates `self` in place to safely clamp against a new list length.
    pub fn clamp_to(&mut self, new_count: usize) {
        *self = self.clamped(new_count);
    }

    /// Modular step forward to the next card in the deck.
    pub fn step_forward(&mut self) {
        if self.count > 1 {
            self.active_index = (self.active_index + 1) % self.count;
        }
    }

    /// Modular step backward to the previous card in the deck.
    pub fn step_backward(&mut self) {
        if self.count > 1 {
            self.active_index = (self.active_index + self.count - 1) % self.count;
        }
    }

    /// Commits a card flip when horizontal drag magnitude reaches `threshold`.
    /// Negative `dx` (swipe left) steps forward; positive `dx` (swipe right) steps backward.
    pub fn apply_swipe(&mut self, dx: f64, threshold: f64) -> bool {
        if self.count <= 1 || !dx.is_finite() {
            return false;
        }
        let min_dist = threshold.max(1.0);
        if dx <= -min_dist {
            self.step_forward();
            true
        } else if dx >= min_dist {
            self.step_backward();
            true
        } else {
            false
        }
    }

    /// Toggles between [`PhotoStackMode::Stack`] and [`PhotoStackMode::Grid`].
    pub fn toggle_mode(&mut self) {
        if self.is_stackable() {
            self.mode.toggle();
        }
    }

    /// Formatted `1 / N` counter label for the dark frosted badge.
    pub fn badge_text(&self) -> String {
        if self.count == 0 {
            "0 / 0".to_string()
        } else {
            format!("{} / {}", self.active_index + 1, self.count)
        }
    }

    /// Ordered front-to-back indices capped at [`PHOTO_STACK_MAX_VISIBLE_LAYERS`].
    pub fn visible_layer_indices(&self) -> Vec<usize> {
        if self.count == 0 {
            return Vec::new();
        }
        let limit = self.count.min(PHOTO_STACK_MAX_VISIBLE_LAYERS);
        (0..limit)
            .map(|layer| (self.active_index + layer) % self.count)
            .collect()
    }

    /// Rotation angle in degrees for stack depth `layer` (`0°` under reduced motion).
    pub fn rotation_degrees(layer: usize, reduced_motion: bool) -> f64 {
        if reduced_motion {
            return 0.0;
        }
        let idx = layer.min(PHOTO_STACK_FAN_ANGLES_DEG.len() - 1);
        PHOTO_STACK_FAN_ANGLES_DEG[idx]
    }

    /// Offset `(dx, dy)` for stack depth `layer` (calm stacked step under reduced motion).
    pub fn layer_offset(layer: usize, reduced_motion: bool) -> (f64, f64) {
        let idx = layer.min(PHOTO_STACK_LAYER_OFFSETS.len() - 1);
        if reduced_motion {
            if idx == 0 {
                (0.0, 0.0)
            } else {
                (idx as f64 * 4.0, idx as f64 * 3.0)
            }
        } else {
            PHOTO_STACK_LAYER_OFFSETS[idx]
        }
    }

    /// Strictly decreasing scale factor for stack depth `layer`.
    pub fn layer_scale(layer: usize) -> f64 {
        let idx = layer.min(PHOTO_STACK_LAYER_SCALES.len() - 1);
        PHOTO_STACK_LAYER_SCALES[idx]
    }

    /// Accessible summary describing the Photo Stack.
    pub fn accessibility_summary(&self) -> String {
        match self.count {
            0 => "No images".to_string(),
            1 => "Image attachment".to_string(),
            n => format!(
                "Photo stack, {n} images, showing {} of {n}",
                self.active_index + 1
            ),
        }
    }
}

/// Action chosen by `Ctrl+V` clipboard inspection in the message composer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PasteDecision {
    /// Leave the event to `gtk::Entry` so normal plain-text paste runs untouched.
    PassThroughText,
    /// Attempt to decode an allowlisted raster image texture from the clipboard.
    ReadImageTexture,
    /// Read a clipboard file list (preserving plain-text fallback if no images match).
    ReadImageFiles,
}

/// Decides how `Ctrl+V` in the composer handles the current clipboard formats.
///
/// Guarantees plain text is never swallowed when neither raster image MIME types
/// nor file lists are present. When both file list and plain text are present,
/// returns [`PasteDecision::ReadImageFiles`] so the caller inspects filenames and
/// falls back to plain text if none are supported raster images.
pub fn decide_clipboard_paste(
    has_image_mime: bool,
    has_file_list: bool,
    _has_plain_text: bool,
) -> PasteDecision {
    if has_image_mime {
        PasteDecision::ReadImageTexture
    } else if has_file_list {
        PasteDecision::ReadImageFiles
    } else {
        PasteDecision::PassThroughText
    }
}

/// Returns `true` when `filename` carries an allowlisted raster image extension.
pub fn is_supported_image_filename(filename: &str) -> bool {
    infer_image_mime_from_filename(filename).is_some()
}

/// Partitions candidate filenames into `(supported_image_indices, skipped_count)`.
pub fn partition_image_filenames(filenames: &[&str]) -> (Vec<usize>, usize) {
    let mut keep = Vec::new();
    let mut skipped = 0usize;
    for (idx, name) in filenames.iter().enumerate() {
        if is_supported_image_filename(name) {
            keep.push(idx);
        } else {
            skipped += 1;
        }
    }
    (keep, skipped)
}

/// Validates whether the session can accept a pasted image right now, returning
/// a user-facing toast message on rejection (never containing secrets or tokens).
pub fn paste_rejection_message(
    is_connected: bool,
    has_join_token: bool,
    pending_count: usize,
    max_attachments: usize,
) -> Option<String> {
    if !is_connected || !has_join_token {
        return Some("Join a channel before pasting images.".to_string());
    }
    if pending_count >= max_attachments {
        return Some(format!(
            "Maximum of {max_attachments} image attachments per message reached."
        ));
    }
    None
}

/// Action resolved by Space / Escape / Arrow key arbitration for Quick Look.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum QuickLookKeyAction {
    None,
    Open,
    Close,
    Prev,
    Next,
}

/// Arbitrates Quick Look keyboard shortcuts so `Space` NEVER hijacks typing
/// while focused inside composer, search, or channel-name text inputs.
pub fn decide_quick_look_key_action(
    key_name: &str,
    has_text_focus: bool,
    is_gallery_open: bool,
    is_attachment_focused: bool,
    has_modifiers: bool,
) -> QuickLookKeyAction {
    if is_gallery_open {
        return match key_name {
            "Escape" => QuickLookKeyAction::Close,
            "space" if !has_modifiers => QuickLookKeyAction::Close,
            "Left" if !has_modifiers => QuickLookKeyAction::Prev,
            "Right" if !has_modifiers => QuickLookKeyAction::Next,
            _ => QuickLookKeyAction::None,
        };
    }
    if has_text_focus || has_modifiers {
        return QuickLookKeyAction::None;
    }
    if is_attachment_focused && key_name == "space" {
        QuickLookKeyAction::Open
    } else {
        QuickLookKeyAction::None
    }
}

/// Interpolated transform & opacity frame for Quick Look open/close transitions.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct GalleryTransitionFrame {
    pub scale_x: f64,
    pub scale_y: f64,
    pub offset_x: f64,
    pub offset_y: f64,
    pub opacity: f64,
}

/// Computes an eased Quick Look open/close animation frame from `origin_rect`.
/// Degrades strictly to opacity-only fade when `reduced_motion` is `true` or
/// `origin_rect` is unavailable.
pub fn gallery_transition_frame(
    origin_rect: Option<(i32, i32, i32, i32)>,
    target_w: i32,
    target_h: i32,
    raw_progress: f64,
    reduced_motion: bool,
) -> GalleryTransitionFrame {
    let t = raw_progress.clamp(0.0, 1.0);
    let eased = 1.0 - (1.0 - t).powi(3);
    if reduced_motion {
        return GalleryTransitionFrame {
            scale_x: 1.0,
            scale_y: 1.0,
            offset_x: 0.0,
            offset_y: 0.0,
            opacity: eased,
        };
    }
    let Some((ox, oy, ow, oh)) = origin_rect else {
        return GalleryTransitionFrame {
            scale_x: 0.94 + 0.06 * eased,
            scale_y: 0.94 + 0.06 * eased,
            offset_x: 0.0,
            offset_y: 0.0,
            opacity: eased,
        };
    };
    if ow <= 0 || oh <= 0 || target_w <= 0 || target_h <= 0 {
        return GalleryTransitionFrame {
            scale_x: 1.0,
            scale_y: 1.0,
            offset_x: 0.0,
            offset_y: 0.0,
            opacity: eased,
        };
    }
    let start_sx = (f64::from(ow) / f64::from(target_w)).clamp(0.16, 1.0);
    let start_sy = (f64::from(oh) / f64::from(target_h)).clamp(0.16, 1.0);
    let start_cx = f64::from(ox) + f64::from(ow) * 0.5;
    let start_cy = f64::from(oy) + f64::from(oh) * 0.5;
    let target_cx = f64::from(target_w) * 0.5;
    let target_cy = f64::from(target_h) * 0.5;
    let inv = 1.0 - eased;
    GalleryTransitionFrame {
        scale_x: start_sx + (1.0 - start_sx) * eased,
        scale_y: start_sy + (1.0 - start_sy) * eased,
        offset_x: (start_cx - target_cx) * inv,
        offset_y: (start_cy - target_cy) * inv,
        opacity: eased,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn msg(id: u64, sender: &str, body: &str, ts: &str, is_local: bool) -> ChannelMessage {
        ChannelMessage {
            id,
            server_id: None,
            client_msg_id: None,
            seq: None,
            channel_id: "ch-1".to_string(),
            sender_identity: sender.to_string(),
            sender_display_name: sender.to_string(),
            body: body.to_string(),
            timestamp_label: ts.to_string(),
            is_local,
            is_system: false,
            is_direct: false,
            direct_peer: None,
            attachment_ids: Vec::new(),
        }
    }

    fn sys_msg(id: u64, body: &str) -> ChannelMessage {
        ChannelMessage {
            id,
            server_id: None,
            client_msg_id: None,
            seq: None,
            channel_id: "ch-1".to_string(),
            sender_identity: "system".to_string(),
            sender_display_name: "System".to_string(),
            body: body.to_string(),
            timestamp_label: "01:52".to_string(),
            is_local: false,
            is_system: true,
            is_direct: false,
            direct_peer: None,
            attachment_ids: Vec::new(),
        }
    }

    #[test]
    fn grouped_bubble_positions_and_tail_suppression() {
        let msgs = vec![
            msg(1, "maya", "one", "01:52", false),
            msg(2, "maya", "two", "01:52", false),
            msg(3, "maya", "three", "01:52", false),
            msg(4, "alex", "reply", "01:52", true),
            sys_msg(5, "Sam joined"),
            msg(6, "sam", "first", "01:52", false),
            msg(7, "sam", "second", "01:52", false),
            msg(8, "sam", "later", "01:53", false),
        ];
        let pos = classify_message_positions(&msgs);
        assert_eq!(
            pos,
            vec![
                BubblePosition::First,
                BubblePosition::Middle,
                BubblePosition::Last,
                BubblePosition::Single,
                BubblePosition::Single,
                BubblePosition::First,
                BubblePosition::Last,
                BubblePosition::Single,
            ]
        );
        assert!(BubblePosition::Single.shows_tail());
        assert!(BubblePosition::Last.shows_tail());
        assert!(!BubblePosition::First.shows_tail());
        assert!(!BubblePosition::Middle.shows_tail());
        assert!(!BubblePosition::Last.effective_shows_tail(true));
        assert!(BubblePosition::Last.effective_shows_tail(false));
    }

    #[test]
    fn corner_radii_matrix_matches_apple_v2_uniform_spec_and_mirrors_rtl() {
        let expected = CornerRadii {
            top_left: 18,
            top_right: 18,
            bottom_right: 18,
            bottom_left: 18,
        };
        for pos in [
            BubblePosition::Single,
            BubblePosition::First,
            BubblePosition::Middle,
            BubblePosition::Last,
        ] {
            for side in [BubbleSide::Leading, BubbleSide::Trailing] {
                for rtl in [false, true] {
                    assert_eq!(CornerRadii::resolve(pos, side, rtl), expected);
                }
            }
        }
        assert!(!CornerRadii::tail_on_physical_right(
            BubbleSide::Trailing,
            true
        ));
        assert!(CornerRadii::tail_on_physical_right(
            BubbleSide::Leading,
            true
        ));
    }

    #[test]
    fn v2_read_receipt_captions_badges_send_visibility_and_gesture_lock() {
        let ch_msgs = vec![
            msg(1, "maya", "hi", "01:52", false),
            msg(2, "alex", "reply", "01:53", true),
        ];
        assert_eq!(
            resolve_delivery_caption_with_receipts(&ch_msgs, 1, false, 2).label(),
            Some("Read by 2".to_string())
        );
        assert_eq!(
            resolve_delivery_caption_with_receipts(&ch_msgs, 1, false, 0).label(),
            Some("Delivered".to_string())
        );
        let mut dm_msgs = ch_msgs;
        dm_msgs[1].is_direct = true;
        assert_eq!(
            resolve_delivery_caption_with_receipts(&dm_msgs, 1, true, 0).label(),
            Some("Read".to_string())
        );
        assert_eq!(format_unread_badge(0), None);
        assert_eq!(format_unread_badge(3), Some("3".to_string()));
        assert_eq!(format_unread_badge(99), Some("99".to_string()));
        assert_eq!(format_unread_badge(100), Some("99+".to_string()));

        assert!(!should_show_send_button("", 0));
        assert!(!should_show_send_button("   \n\t ", 0));
        assert!(should_show_send_button("hi", 0));
        assert!(should_show_send_button("", 1));

        assert!(should_allow_timeline_timestamp_swipe(false, false));
        assert!(!should_allow_timeline_timestamp_swipe(true, false));
        assert!(!should_allow_timeline_timestamp_swipe(false, true));
        assert_eq!(
            classify_photo_stack_drag(3.0, 2.0),
            PhotoStackDragLock::Undecided
        );
        assert_eq!(
            classify_photo_stack_drag(12.0, 4.0),
            PhotoStackDragLock::Horizontal
        );
        assert_eq!(
            classify_photo_stack_drag(2.0, 12.0),
            PhotoStackDragLock::Vertical
        );
    }

    #[test]
    fn time_separator_and_delivery_caption_rules() {
        let a = msg(1, "maya", "hi", "01:52", false);
        let b = msg(2, "maya", "quick", "01:55", false);
        let c = msg(3, "alex", "back", "02:13", true);
        let d = msg(4, "alex", "latest", "02:14", true);

        assert!(should_show_time_separator(None, &a));
        assert!(!should_show_time_separator(Some(&a), &b));
        assert!(should_show_time_separator(Some(&b), &c));
        assert_eq!(format_time_separator_label("01:52"), "Today 01:52");
        assert_eq!(
            format_time_separator_label("Yesterday 23:10"),
            "Yesterday 23:10"
        );

        let msgs = vec![a, b, c, d];
        assert_eq!(resolve_delivery_caption(&msgs, 0), DeliveryCaption::None);
        assert_eq!(resolve_delivery_caption(&msgs, 2), DeliveryCaption::None);
        assert_eq!(
            resolve_delivery_caption(&msgs, 3),
            DeliveryCaption::Delivered
        );
    }

    #[test]
    fn typing_indicator_and_reduced_motion_fallbacks() {
        assert_eq!(typing_dot_offset(1, 0.25, true), 0.0);
        assert!((typing_dot_opacity(1, 0.25, true) - 0.45).abs() < 1e-9);
        assert!(typing_dot_opacity(0, 0.24, false) > 0.36);
        assert_eq!(
            typing_accessibility_summary(&["Maya".to_string()]),
            "Maya typing"
        );
        assert_eq!(
            typing_accessibility_summary(&[
                "Maya".to_string(),
                "Sam".to_string(),
                "Alex".to_string()
            ]),
            "Maya, Sam, and 1 more typing"
        );
        assert_eq!(message_entrance_offset(true, true), (0.0, 0.0));
        assert_eq!(message_entrance_scale(false, true), 1.0);
        assert_eq!(message_entrance_offset(true, false), (14.0, 18.0));
        assert!(should_show_scroll_to_bottom(1000.0, 700.0, 200.0));
        assert!(!should_show_scroll_to_bottom(1000.0, 780.0, 200.0));
    }

    #[test]
    fn photo_stack_cycling_clamping_and_fan_angles() {
        let mut stack = PhotoStackState::new(4, 0, PhotoStackMode::Stack);
        assert_eq!(stack.badge_text(), "1 / 4");
        assert_eq!(stack.visible_layer_indices(), vec![0, 1, 2, 3]);
        assert!(stack.apply_swipe(-60.0, PHOTO_STACK_SWIPE_THRESHOLD_PX));
        assert_eq!(stack.badge_text(), "2 / 4");
        assert!(!stack.apply_swipe(-20.0, PHOTO_STACK_SWIPE_THRESHOLD_PX));
        assert!(stack.apply_swipe(50.0, PHOTO_STACK_SWIPE_THRESHOLD_PX));
        assert_eq!(stack.badge_text(), "1 / 4");
        stack.step_backward();
        assert_eq!(stack.active_index(), 3);
        assert_eq!(stack.badge_text(), "4 / 4");

        // Safe clamping on shrinking list (no OOB!).
        stack.toggle_mode();
        assert_eq!(stack.mode(), PhotoStackMode::Grid);
        let shrunk = stack.clamped(2);
        assert_eq!(shrunk.active_index(), 1);
        assert_eq!(shrunk.badge_text(), "2 / 2");
        let single = stack.clamped(1);
        assert_eq!(single.active_index(), 0);
        assert_eq!(single.mode(), PhotoStackMode::Stack);
        let empty = stack.clamped(0);
        assert_eq!(empty.badge_text(), "0 / 0");
        assert!(empty.visible_layer_indices().is_empty());

        // Fan angles strictly in ±3°...6° for background layers, 0° under reduced motion.
        assert_eq!(PhotoStackState::rotation_degrees(0, false), 0.0);
        for layer in 1..4 {
            let deg = PhotoStackState::rotation_degrees(layer, false).abs();
            assert!((3.0..=6.0).contains(&deg));
            assert_eq!(PhotoStackState::rotation_degrees(layer, true), 0.0);
        }
    }

    #[test]
    fn paste_routing_and_quick_look_key_arbitration() {
        assert_eq!(
            decide_clipboard_paste(false, false, true),
            PasteDecision::PassThroughText
        );
        assert_eq!(
            decide_clipboard_paste(true, false, true),
            PasteDecision::ReadImageTexture
        );
        assert_eq!(
            decide_clipboard_paste(false, true, true),
            PasteDecision::ReadImageFiles
        );

        let (keep, skipped) = partition_image_filenames(&["notes.txt", "snap.PNG", "clip.webp"]);
        assert_eq!(keep, vec![1, 2]);
        assert_eq!(skipped, 1);

        assert!(paste_rejection_message(false, false, 0, 10).is_some());
        assert!(paste_rejection_message(true, false, 0, 10).is_some());
        assert!(paste_rejection_message(true, true, 10, 10).is_some());
        assert!(paste_rejection_message(true, true, 2, 10).is_none());

        // Space NEVER hijacks text input.
        assert_eq!(
            decide_quick_look_key_action("space", true, false, true, false),
            QuickLookKeyAction::None
        );
        assert_eq!(
            decide_quick_look_key_action("space", false, false, true, false),
            QuickLookKeyAction::Open
        );
        assert_eq!(
            decide_quick_look_key_action("space", false, false, true, true),
            QuickLookKeyAction::None
        );
        assert_eq!(
            decide_quick_look_key_action("space", false, true, false, false),
            QuickLookKeyAction::Close
        );
        assert_eq!(
            decide_quick_look_key_action("Escape", false, true, false, false),
            QuickLookKeyAction::Close
        );
        assert_eq!(
            decide_quick_look_key_action("Left", false, true, false, false),
            QuickLookKeyAction::Prev
        );
        assert_eq!(
            decide_quick_look_key_action("Right", false, true, false, false),
            QuickLookKeyAction::Next
        );

        let rm = gallery_transition_frame(Some((10, 20, 100, 80)), 900, 640, 0.5, true);
        assert_eq!(rm.scale_x, 1.0);
        assert_eq!(rm.offset_x, 0.0);
        let anim = gallery_transition_frame(Some((10, 20, 100, 80)), 900, 640, 0.0, false);
        assert!(anim.scale_x < 0.5);
        assert_eq!(anim.opacity, 0.0);
        let end = gallery_transition_frame(Some((10, 20, 100, 80)), 900, 640, 1.0, false);
        assert!((end.scale_x - 1.0).abs() < 1e-9);
        assert!((end.offset_x - 0.0).abs() < 1e-9);
        assert!((end.opacity - 1.0).abs() < 1e-9);
    }

    #[test]
    fn sender_pill_concentric_metrics_match_v3_spec() {
        for height in [20.0, 24.0, 32.0, 40.0] {
            let m = sender_pill_metrics(height, SENDER_PILL_PADDING);
            assert!((m.height - height).abs() < 1e-9);
            assert!((m.outer_radius - height * 0.5).abs() < 1e-9);
            assert!((m.avatar_diameter - (height - 2.0 * SENDER_PILL_PADDING)).abs() < 1e-9);
            assert!((m.avatar_radius - (m.outer_radius - m.padding)).abs() < 1e-9);
            assert!((m.avatar_center_x - m.outer_radius).abs() < 1e-9);
            assert!((m.avatar_center_y - m.outer_radius).abs() < 1e-9);
            assert!((m.avatar_center_mirrored_x(140.0) - (140.0 - m.outer_radius)).abs() < 1e-9);
            assert!((m.trailing_padding - SENDER_PILL_TRAILING_PADDING).abs() < 1e-9);
        }

        let default = default_sender_pill_metrics();
        assert_eq!(default.height, 24.0);
        assert_eq!(default.avatar_diameter, 18.0);
        assert_eq!(default.avatar_center_x, 12.0);
        assert_eq!(default.avatar_center_y, 12.0);

        // Tiny / non-finite heights clamp safely to minimum concentric diameter.
        let clamped = sender_pill_metrics(6.0, 3.0);
        assert_eq!(clamped.height, 18.0);
        assert_eq!(clamped.avatar_diameter, 12.0);
        let nan_safe = sender_pill_metrics(f64::NAN, f64::INFINITY);
        assert_eq!(nan_safe.height, 24.0);
        assert_eq!(nan_safe.avatar_diameter, 18.0);
    }
}
