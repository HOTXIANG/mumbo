//! Headless pure-Rust presentation logic for the Apple-benchmark iMessage chat
//! experience (`docs/ui-reference/imessage-chat/README.md`).
//!
//! Contains zero GTK/GLib imports so every grouping rule, corner-radius matrix,
//! tail suppression rule, time-separator bucketing, typing wave calculation,
//! entrance-motion curve, Photo Stack cycling/bounds clamping, clipboard paste
//! routing decision, and Quick Look `Space` key arbitration is exhaustively
//! unit-tested under `cargo test -p mumbo-linux --no-default-features`.

use crate::attachments::infer_image_mime_from_filename;
use crate::read_receipts::ReaderLocale;
use crate::state::ChannelMessage;
use mumbo_core::channel_switch::parse_rfc3339_millis;
pub use mumbo_core::{
    extract_active_mention_query, filter_mention_candidates, is_message_mentioning_user,
    tokenize_message_mentions, ActiveMentionQuery, DirectConversation, MentionCandidate,
    MentionToken,
};
use std::cell::RefCell;
use std::collections::{HashMap, HashSet, VecDeque};
use std::rc::Rc;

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
/// Circular diameter (px) of overlapping typing-indicator mini-avatars.
pub const TYPING_MINI_AVATAR_SIZE: i32 = 18;
/// Horizontal overlap (px) between adjacent typing mini-avatars.
pub const TYPING_MINI_AVATAR_OVERLAP: i32 = -4;
/// Horizontal step (px) between consecutive typing mini-avatar origins (`18 - 4 = 14`).
pub const TYPING_MINI_AVATAR_STEP: i32 = TYPING_MINI_AVATAR_SIZE + TYPING_MINI_AVATAR_OVERLAP;
/// Width (px) of the separating canvas-colored ring around typing mini-avatars.
pub const TYPING_MINI_AVATAR_RING_WIDTH: f64 = 1.5;
/// Maximum visible mini-avatars inside the typing indicator capsule.
pub const TYPING_MAX_VISIBLE_MINI_AVATARS: usize = 3;
/// Maximum displayed typer names in the localized caption before overflowing.
pub const TYPING_MAX_VISIBLE_NAMES: usize = 2;
/// Interval (ms) between active typing heartbeats (`3.0s`).
pub const TYPING_HEARTBEAT_INTERVAL_MS: i64 = 3_000;
/// Idle timeout (ms) before automatically stopping an active typing indicator (`4.0s`).
pub const TYPING_IDLE_TIMEOUT_MS: i64 = 4_000;

/// Diameter (px) of the circular floating glass scroll-to-bottom button.
pub const SCROLL_TO_BOTTOM_BUTTON_SIZE: i32 = 36;
/// Distance (px) above the bottom before showing the scroll-to-bottom pill.
pub const SCROLL_TO_BOTTOM_THRESHOLD_PX: f64 = 152.0;
/// Hysteresis hide threshold (px): once shown, the jump button hides as soon as
/// the user scrolls back within this distance of the bottom (or content shrinks).
pub const SCROLL_TO_BOTTOM_HIDE_THRESHOLD_PX: f64 = 48.0;

/// Canonical motion durations (ms) replicating `docs/ui-reference/ui-motion-and-chat-polish/README.md`.
pub const MOTION_FLOATING_CONTROL_MS: u32 = 260;
pub const MOTION_BANNER_SLIDE_MS: u32 = 260;
pub const MOTION_BADGE_POP_MS: u32 = 240;
pub const MOTION_INTERACTIVE_PRESS_MS: u32 = 160;
pub const MOTION_SELECTION_HIGHLIGHT_MS: u32 = 220;
pub const MOTION_STATE_CROSSFADE_MS: u32 = 180;
/// Canonical spatial motion constants matching Apple `MumboMotionTokens`.
pub const MOTION_FLOATING_CONTROL_SCALE: f64 = 0.85;
pub const MOTION_FLOATING_CONTROL_OFFSET_Y_PX: f64 = 8.0;
pub const MOTION_INTERACTIVE_PRESS_SCALE: f64 = 0.94;
pub const MOTION_ATTACHMENT_TILE_SCALE: f64 = 0.88;
pub const MOTION_TYPING_INDICATOR_SCALE: f64 = 0.90;
pub const MOTION_TOOLBAR_CONTROL_SCALE: f64 = 0.82;

/// Returns `base_ms` when animations are enabled, or `0` (instant) under Reduced Motion.
pub const fn effective_motion_duration_ms(base_ms: u32, animations_enabled: bool) -> u32 {
    if animations_enabled {
        base_ms
    } else {
        0
    }
}

/// Canonical rotation angle (degrees) for channel & DM disclosure chevrons (`0°` collapsed, `90°` expanded).
pub const fn disclosure_chevron_degrees(is_expanded: bool) -> f64 {
    if is_expanded {
        90.0
    } else {
        0.0
    }
}

/// Target `(opacity, scale, translate_y_px)` for the jump-to-bottom floating control.
/// Under Reduced Motion, spatial scale/offset remain strictly neutral (`1.0`, `0.0`).
pub const fn scroll_to_bottom_motion_state(
    visible: bool,
    animations_enabled: bool,
) -> (f64, f64, f64) {
    if visible {
        (1.0, 1.0, 0.0)
    } else if animations_enabled {
        (
            0.0,
            MOTION_FLOATING_CONTROL_SCALE,
            MOTION_FLOATING_CONTROL_OFFSET_Y_PX,
        )
    } else {
        (0.0, 1.0, 0.0)
    }
}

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
/// Trailing horizontal padding (px) beside the sender label.
pub const SENDER_PILL_TRAILING_PADDING: f64 = 10.0;
/// Minimum circular avatar diameter (px) enforced inside sender pills.
pub const SENDER_PILL_MIN_AVATAR_DIAMETER: f64 = 12.0;
/// Borderless sticky & inline sender ID pill contract (`#1058` / `docs/ui-reference/sticky-sender-headers/README.md`).
pub const SENDER_PILL_SHOWS_BORDER_STROKE: bool = false;
/// Timestamp-free sender ID pill contract (`#1058` / `docs/ui-reference/sticky-sender-headers/README.md`).
pub const SENDER_PILL_SHOWS_TIMESTAMP: bool = false;

/// Formats a legacy inline PM sender pill label without any inline timestamp
/// (`docs/ui-reference/sticky-sender-headers/README.md` §5 & §7).
pub fn format_pm_sender_header_label(
    is_local: bool,
    peer: Option<&str>,
    sender_display_name: &str,
) -> String {
    if is_local {
        let peer_label = peer
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("User");
        format!("PM to {peer_label}")
    } else {
        let sender = sender_display_name.trim();
        let sender_label = if sender.is_empty() { "User" } else { sender };
        format!("PM from {sender_label}")
    }
}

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

    /// Tail rule for the text bubble. Attachments render above the text, so the
    /// bubble is always the visual endpoint of its message and owns the tail.
    pub const fn shows_text_tail(self) -> bool {
        self.shows_tail()
    }

    /// Tail rule for a single image: only when no text bubble follows below it.
    pub const fn shows_image_tail(self, body_is_empty: bool) -> bool {
        body_is_empty && self.shows_tail()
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
    if prev.is_system
        || prev.sender_identity != current.sender_identity
        || prev.is_local != current.is_local
        || prev.is_direct != current.is_direct
        || prev.direct_peer != current.direct_peer
    {
        return false;
    }
    if prev.timestamp_label.trim().is_empty() || current.timestamp_label.trim().is_empty() {
        prev.timestamp_label == current.timestamp_label
    } else {
        !should_show_time_separator(Some(prev), current)
    }
}

/// Returns `true` when `current` should display (and participate in sticky pinning of)
/// a sender ID header for the active conversation context.
///
/// Incoming peer groups (`!is_local`) and legacy inline PM cards in channel view
/// (`is_direct && !is_dm_view`) show headers; regular outgoing self bubbles (in both
/// channel view and dedicated 1:1 DM threads) and system pills omit redundant headers.
pub fn should_render_sender_header_for_context(
    previous: Option<&ChannelMessage>,
    current: &ChannelMessage,
    is_dm_view: bool,
) -> bool {
    !current.is_system
        && crate::state::should_show_message_header(previous, current)
        && (!current.is_local || (current.is_direct && !is_dm_view))
}

/// Viewport-coordinate span for a header-bearing consecutive sender group fed into
/// [`StickySenderHeaderCalculator`].
#[derive(Debug, Clone, PartialEq)]
pub struct StickySenderHeaderGroup {
    pub group_key: String,
    /// Top Y of the group's inline sender header (excluding any centered time
    /// separator above it) in scroll viewport coordinates.
    pub group_min_y: f64,
    /// Bottom Y of the group's last row widget in scroll viewport coordinates.
    pub group_max_y: f64,
    /// Measured height (px) of the group's inline sender header widget.
    pub header_height: f64,
}

/// Active pinned sender header state computed by [`StickySenderHeaderCalculator`].
#[derive(Debug, Clone, PartialEq)]
pub struct StickySenderHeaderState {
    pub active_group_key: String,
    /// Non-positive push-up offset (px) in `(-header_height, 0.0]`.
    pub offset_y: f64,
}

/// Pure-Rust sticky sender header pin and push-up collision calculator matching
/// `docs/ui-reference/sticky-sender-headers/README.md`.
pub struct StickySenderHeaderCalculator;

impl StickySenderHeaderCalculator {
    /// Selects the active pinned sender header for `top_inset` in scroll viewport coordinates.
    ///
    /// Spans with non-finite bounds or `header_height <= 0.0` are skipped. When multiple
    /// spans transiently overlap `top_inset`, the last eligible group in timeline order wins.
    pub fn compute(
        groups: &[StickySenderHeaderGroup],
        top_inset: f64,
    ) -> Option<StickySenderHeaderState> {
        if !top_inset.is_finite() {
            return None;
        }
        let selected = groups.iter().rev().find(|g| {
            g.group_min_y.is_finite()
                && g.group_max_y.is_finite()
                && g.header_height.is_finite()
                && g.header_height > 0.0
                && g.group_max_y > g.group_min_y
                && g.group_min_y <= top_inset
                && g.group_max_y > top_inset
        })?;
        let raw_offset = (selected.group_max_y - top_inset - selected.header_height).min(0.0);
        if raw_offset <= -selected.header_height {
            return None;
        }
        let offset_y = if raw_offset == 0.0 { 0.0 } else { raw_offset };
        Some(StickySenderHeaderState {
            active_group_key: selected.group_key.clone(),
            offset_y,
        })
    }

    /// Rounds `offset_y` to whole pixels so GTK skips transform updates when unchanged.
    pub fn rounded_offset_px(offset_y: f64) -> i32 {
        if !offset_y.is_finite() {
            return 0;
        }
        offset_y.round() as i32
    }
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

/// Formats a localized who-is-typing caption for pre-ordered active typers.
///
/// English directly delegates to `mumbo_core::format_typing_summary`.
/// Simplified Chinese matches `docs/ui-reference/typing-indicator/` conventions:
/// - 1 typer: `"Alice 正在输入…"`
/// - 2 typers: `"Alice、Bob 正在输入…"`
/// - 4 typers (`max_names = 2`): `"Alice、Bob 等 4 人正在输入…"`
pub fn format_typing_summary_localized(
    typers: &[mumbo_core::TypingUpdatedPayload],
    max_names: usize,
    locale: ReaderLocale,
) -> Option<String> {
    if typers.is_empty() {
        return None;
    }
    if locale == ReaderLocale::En {
        return mumbo_core::format_typing_summary(typers, max_names);
    }
    if max_names == 0 {
        return Some(format!("{} 人正在输入…", typers.len()));
    }
    let names: Vec<&str> = typers
        .iter()
        .map(|payload| {
            payload
                .display_name
                .as_deref()
                .map(str::trim)
                .filter(|name| !name.is_empty())
                .unwrap_or(payload.identity.as_str())
        })
        .collect();
    if names.len() > max_names {
        return Some(format!(
            "{} 等 {} 人正在输入…",
            names[..max_names].join("、"),
            names.len()
        ));
    }
    match names.as_slice() {
        [only] => Some(format!("{only} 正在输入…")),
        _ => Some(format!("{} 正在输入…", names.join("、"))),
    }
}

/// Computes the clamped expiry delay (ms) until the earliest active typer expires
/// relative to `now_ms`. Returns `None` when `typers` is empty.
pub fn next_typing_expiry_delay_ms(
    typers: &[mumbo_core::TypingUpdatedPayload],
    now_ms: i64,
) -> Option<u64> {
    if typers.is_empty() {
        return None;
    }
    let min_remaining = typers
        .iter()
        .map(|typer| {
            typer
                .expires_at
                .as_deref()
                .and_then(parse_rfc3339_millis)
                .map(|exp_ms| {
                    if exp_ms <= now_ms {
                        0
                    } else {
                        exp_ms
                            .saturating_sub(now_ms)
                            .clamp(mumbo_core::MIN_TYPING_TTL_MS, mumbo_core::MAX_TYPING_TTL_MS)
                    }
                })
                .unwrap_or(mumbo_core::DEFAULT_TYPING_TTL_MS)
        })
        .min()
        .unwrap_or(mumbo_core::DEFAULT_TYPING_TTL_MS);
    Some(min_remaining.max(50) as u64)
}

/// Conversation target for outgoing typing indicator emissions.
#[derive(Clone, PartialEq, Eq)]
pub enum TypingTarget {
    Channel(String),
    Direct(String),
}

impl std::fmt::Debug for TypingTarget {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Channel(ch) => f.debug_tuple("Channel").field(ch).finish(),
            Self::Direct(_) => f.debug_tuple("Direct").field(&"<redacted>").finish(),
        }
    }
}

/// Single typing indicator emission command produced by [`TypingComposerEmitter`].
#[derive(Clone, PartialEq, Eq)]
pub struct TypingEmitCommand {
    pub target: TypingTarget,
    pub is_typing: bool,
}

impl std::fmt::Debug for TypingEmitCommand {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match &self.target {
            TypingTarget::Channel(_) => f
                .debug_struct("TypingEmitCommand")
                .field("target", &self.target)
                .field("is_typing", &self.is_typing)
                .finish(),
            TypingTarget::Direct(_) => f
                .debug_struct("TypingEmitCommand")
                .field("target", &self.target)
                .field("is_typing", &"<redacted>")
                .finish(),
        }
    }
}

/// Pure, clock-injectable composer state machine for typing heartbeats and stops.
///
/// Guarantees:
/// - Immediate `true` on first non-empty edit.
/// - `3.0s` heartbeat while active and non-empty.
/// - Immediate `false` on send, clearing to empty, channel/DM switch, focus blur,
///   or `4.0s` idle — never emitting duplicate stop commands.
#[derive(Debug, Clone, Default)]
pub struct TypingComposerEmitter {
    active_target: Option<TypingTarget>,
    last_sent_ms: i64,
    last_edit_ms: i64,
}

impl TypingComposerEmitter {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn is_active(&self) -> bool {
        self.active_target.is_some()
    }

    pub fn active_target(&self) -> Option<&TypingTarget> {
        self.active_target.as_ref()
    }

    /// Processes a composer text change at `now_ms`.
    pub fn on_text_changed(
        &mut self,
        target: Option<TypingTarget>,
        has_non_empty_text: bool,
        now_ms: i64,
    ) -> Vec<TypingEmitCommand> {
        let mut cmds = Vec::new();
        if self.active_target.as_ref() != target.as_ref() {
            if let Some(prev) = self.active_target.take() {
                cmds.push(TypingEmitCommand {
                    target: prev,
                    is_typing: false,
                });
            }
        }
        let Some(target) = target else {
            return cmds;
        };
        if !has_non_empty_text {
            if let Some(prev) = self.active_target.take() {
                cmds.push(TypingEmitCommand {
                    target: prev,
                    is_typing: false,
                });
            }
            return cmds;
        }
        self.last_edit_ms = now_ms;
        if self.active_target.is_none() {
            self.active_target = Some(target.clone());
            self.last_sent_ms = now_ms;
            cmds.push(TypingEmitCommand {
                target,
                is_typing: true,
            });
        } else if now_ms.saturating_sub(self.last_sent_ms) >= TYPING_HEARTBEAT_INTERVAL_MS {
            self.last_sent_ms = now_ms;
            cmds.push(TypingEmitCommand {
                target,
                is_typing: true,
            });
        }
        cmds
    }

    /// Advances timers at `now_ms`, emitting a `3.0s` heartbeat or `4.0s` idle stop.
    pub fn on_tick(&mut self, now_ms: i64) -> Vec<TypingEmitCommand> {
        let Some(target) = self.active_target.clone() else {
            return Vec::new();
        };
        if now_ms.saturating_sub(self.last_edit_ms) >= TYPING_IDLE_TIMEOUT_MS {
            self.active_target = None;
            return vec![TypingEmitCommand {
                target,
                is_typing: false,
            }];
        }
        if now_ms.saturating_sub(self.last_sent_ms) >= TYPING_HEARTBEAT_INTERVAL_MS {
            self.last_sent_ms = now_ms;
            return vec![TypingEmitCommand {
                target,
                is_typing: true,
            }];
        }
        Vec::new()
    }

    /// Emits an immediate stop when the user submits a message (no-op if inactive).
    pub fn on_submit(&mut self) -> Vec<TypingEmitCommand> {
        self.stop_active()
    }

    /// Emits an immediate stop when the composer loses focus (no-op if inactive).
    pub fn on_blur(&mut self) -> Vec<TypingEmitCommand> {
        self.stop_active()
    }

    /// Emits an immediate stop if the active target differs from `new_target`.
    pub fn on_target_switch(&mut self, new_target: Option<TypingTarget>) -> Vec<TypingEmitCommand> {
        if self.active_target.as_ref() == new_target.as_ref() {
            return Vec::new();
        }
        self.stop_active()
    }

    /// Resets local composer typing state on disconnect/session change without sending HTTP.
    pub fn on_disconnect(&mut self) {
        self.active_target = None;
        self.last_sent_ms = 0;
        self.last_edit_ms = 0;
    }

    /// Returns milliseconds until the next heartbeat or idle-stop transition.
    pub fn next_tick_delay_ms(&self, now_ms: i64) -> Option<u64> {
        self.active_target.as_ref()?;
        let heartbeat_due = self
            .last_sent_ms
            .saturating_add(TYPING_HEARTBEAT_INTERVAL_MS)
            .saturating_sub(now_ms)
            .max(0);
        let idle_due = self
            .last_edit_ms
            .saturating_add(TYPING_IDLE_TIMEOUT_MS)
            .saturating_sub(now_ms)
            .max(0);
        Some(heartbeat_due.min(idle_due) as u64)
    }

    fn stop_active(&mut self) -> Vec<TypingEmitCommand> {
        match self.active_target.take() {
            Some(target) => vec![TypingEmitCommand {
                target,
                is_typing: false,
            }],
            None => Vec::new(),
        }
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

/// Distance (px) within which the timeline counts as settled at the bottom.
pub const BOTTOM_LOCK_THRESHOLD_PX: f64 = 24.0;
/// Newest messages kept mounted; `Show earlier messages` adds one more window.
pub const AUTO_FOLD_MESSAGE_WINDOW: usize = 50;
/// Idle delay (ms) at the bottom before older mounted messages fold away again.
pub const AUTO_FOLD_IDLE_DELAY_MS: u64 = 15_000;

fn distance_from_bottom(upper: f64, value: f64, page_size: f64) -> Option<f64> {
    let distance = upper - (value + page_size);
    distance.is_finite().then_some(distance)
}

fn scrollable_distance_from_bottom(upper: f64, value: f64, page_size: f64) -> Option<(f64, f64)> {
    if !upper.is_finite() || !value.is_finite() || !page_size.is_finite() {
        return None;
    }
    if upper <= 0.0 || page_size <= 0.0 {
        return None;
    }
    let max_scroll = upper - page_size;
    if max_scroll <= 1.0 {
        return None;
    }
    let clamped_value = value.clamp(0.0, max_scroll);
    let distance = (max_scroll - clamped_value).max(0.0);
    distance.is_finite().then_some((max_scroll, distance))
}

/// Returns `true` when the chat scroll viewport is far enough above the bottom
/// to reveal the floating glass scroll-to-bottom button.
///
/// Always returns `false` for non-finite metrics, unallocated viewports (`page_size <= 0`),
/// empty or short non-scrollable content (`upper <= page_size + 1`), or negative overscroll.
pub fn should_show_scroll_to_bottom(upper: f64, value: f64, page_size: f64) -> bool {
    scrollable_distance_from_bottom(upper, value, page_size)
        .is_some_and(|(_, distance)| distance >= SCROLL_TO_BOTTOM_THRESHOLD_PX)
}

/// Hardened hysteresis evaluator for the floating jump-to-bottom button.
///
/// - Empty timelines (`!has_messages`), unallocated adjustments (`page_size <= 0`),
///   or short non-scrollable timelines always hide the button immediately.
/// - Scrolling up past [`SCROLL_TO_BOTTOM_THRESHOLD_PX`] reveals the button.
/// - Once shown, it remains visible until the user scrolls back within
///   [`SCROLL_TO_BOTTOM_HIDE_THRESHOLD_PX`] of the bottom (or content shrinks),
///   preventing edge flutter while guaranteeing reliable auto-hide on return to bottom.
pub fn should_show_scroll_to_bottom_with_hysteresis(
    upper: f64,
    value: f64,
    page_size: f64,
    has_messages: bool,
    currently_visible: bool,
) -> bool {
    if !has_messages {
        return false;
    }
    let Some((max_scroll, distance)) = scrollable_distance_from_bottom(upper, value, page_size)
    else {
        return false;
    };
    if max_scroll <= SCROLL_TO_BOTTOM_HIDE_THRESHOLD_PX {
        return false;
    }
    if currently_visible {
        distance > SCROLL_TO_BOTTOM_HIDE_THRESHOLD_PX
    } else {
        distance >= SCROLL_TO_BOTTOM_THRESHOLD_PX
    }
}

/// Returns `true` when the timeline is settled at its newest message.
pub fn is_locked_to_bottom(upper: f64, value: f64, page_size: f64) -> bool {
    distance_from_bottom(upper, value, page_size)
        .is_some_and(|distance| distance <= BOTTOM_LOCK_THRESHOLD_PX)
}

/// Tracks which suffix of the timeline is mounted.
///
/// The window is anchored to its first visible message instead of a count, so
/// appended messages grow it and never unmount rows while the user is reading.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TimelineWindow {
    first_visible_id: Option<u64>,
}

impl TimelineWindow {
    /// Forgets the anchor so the next [`Self::start_index`] uses the newest window.
    pub fn reset(&mut self) {
        self.first_visible_id = None;
    }

    /// Resolves the first mounted index for the current message `ids`.
    pub fn start_index(&mut self, ids: &[u64]) -> usize {
        let folded = Self::folded_start(ids.len());
        let start = self
            .first_visible_id
            .and_then(|id| ids.iter().position(|candidate| *candidate == id))
            .map_or(folded, |index| index.min(folded));
        self.first_visible_id = ids.get(start).copied();
        start
    }

    /// Mounts one more window of earlier messages and returns the new start index.
    pub fn show_earlier(&mut self, ids: &[u64]) -> usize {
        let start = self
            .start_index(ids)
            .saturating_sub(AUTO_FOLD_MESSAGE_WINDOW);
        self.first_visible_id = ids.get(start).copied();
        start
    }

    /// Folds back to the newest window. Returns how many mounted rows to drop.
    pub fn fold(&mut self, ids: &[u64]) -> usize {
        let start = self.start_index(ids);
        let folded = Self::folded_start(ids.len());
        self.first_visible_id = ids.get(folded).copied();
        folded - start
    }

    /// Default start index when only the newest window is mounted.
    pub const fn folded_start(len: usize) -> usize {
        len.saturating_sub(AUTO_FOLD_MESSAGE_WINDOW)
    }
}

/// Capacity of [`ImageDimensionMemory`].
pub const REMEMBERED_IMAGE_DIMENSIONS_MAX: usize = 512;

/// Bounded LRU of decoded image pixel sizes keyed by attachment ID, so a rebuilt
/// row reserves its final height before the bitmap decodes again.
#[derive(Debug, Default)]
pub struct ImageDimensionMemory {
    sizes: HashMap<String, (u32, u32)>,
    order: VecDeque<String>,
}

impl ImageDimensionMemory {
    pub fn remember(&mut self, attachment_id: &str, width: u32, height: u32) {
        if width == 0 || height == 0 {
            return;
        }
        self.sizes
            .insert(attachment_id.to_string(), (width, height));
        self.touch(attachment_id);
        while self.order.len() > REMEMBERED_IMAGE_DIMENSIONS_MAX {
            if let Some(evicted) = self.order.pop_front() {
                self.sizes.remove(&evicted);
            }
        }
    }

    pub fn get(&mut self, attachment_id: &str) -> Option<(u32, u32)> {
        let size = self.sizes.get(attachment_id).copied()?;
        self.touch(attachment_id);
        Some(size)
    }

    pub fn clear(&mut self) {
        self.sizes.clear();
        self.order.clear();
    }

    fn touch(&mut self, attachment_id: &str) {
        self.order.retain(|id| id != attachment_id);
        self.order.push_back(attachment_id.to_string());
    }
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
    let start_sx = (f64::from(ow) / f64::from(target_w)).clamp(0.02, 1.0);
    let start_sy = (f64::from(oh) / f64::from(target_h)).clamp(0.02, 1.0);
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

// ---------------------------------------------------------------------------
// Mentions (`@user` / `@all`) & Direct Messages — Apple #570 / #572 Benchmark
// (`docs/ui-reference/mentions-and-direct-messages/README.md`)
// ---------------------------------------------------------------------------

/// Mention popover and badge layout metrics (matching `MumboMentionUIStyle`).
pub const MENTION_POPOVER_CORNER_RADIUS: i32 = 14;
pub const MENTION_POPOVER_ROW_HEIGHT: i32 = 40;
pub const MENTION_POPOVER_MAX_VISIBLE_ROWS: usize = 6;
pub const MENTION_POPOVER_MAX_HEIGHT: i32 = 252;
pub const MENTION_POPOVER_H_PADDING: i32 = 8;
pub const MENTION_POPOVER_V_PADDING: i32 = 6;
pub const MENTION_POPOVER_AVATAR_SIZE: i32 = 24;
pub const MENTION_POPOVER_BOTTOM_SPACING: i32 = 6;
pub const MENTION_PILL_CORNER_RADIUS: i32 = 6;
pub const MENTION_ACCENT_BAR_WIDTH: i32 = 3;
pub const MENTION_BADGE_MIN_WIDTH: i32 = 18;
pub const MENTION_BADGE_HEIGHT: i32 = 18;
pub const MAX_MENTION_IDENTITIES_PER_MESSAGE: usize = 50;
pub const MAX_MENTION_IDENTITY_LENGTH: usize = 128;

/// Direct Message inbox & thread layout metrics (matching `MumboDirectMessageUIStyle`).
pub const DM_SECTION_HEADER_HEIGHT: i32 = 28;
pub const DM_ROW_CORNER_RADIUS: i32 = 10;
pub const DM_ROW_H_PADDING: i32 = 8;
pub const DM_ROW_V_PADDING: i32 = 6;
pub const DM_ROW_AVATAR_SIZE: i32 = 32;
pub const DM_HEADER_AVATAR_SIZE: i32 = 30;
pub const DM_HEADER_HEIGHT: i32 = 52;
pub const DM_ONLINE_DOT_SIZE: i32 = 8;
pub const DM_BADGE_MIN_WIDTH: i32 = 18;
pub const DM_BADGE_HEIGHT: i32 = 18;
pub const DM_PICKER_WIDTH: i32 = 280;
pub const DM_PICKER_MAX_HEIGHT: i32 = 340;
pub const DM_PICKER_AVATAR_SIZE: i32 = 28;
pub const DM_PICKER_ROW_HEIGHT: i32 = 44;
pub const DM_BACK_BUTTON_HEIGHT: i32 = 28;
pub const DM_EMPTY_AVATAR_SIZE: i32 = 56;
pub const PROFILE_POPOVER_WIDTH: i32 = 300;

/// User metadata supplied to mention ranking and the `+ New DM` picker.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MentionUserInfo {
    pub identity: String,
    pub display_name: String,
    pub alias: Option<String>,
    pub is_in_active_channel: bool,
    pub is_online: bool,
    pub is_recent_sender: bool,
    pub is_ignored: bool,
}

impl MentionUserInfo {
    /// Effective display name honoring local alias, display name, then identity.
    pub fn effective_display_name(&self) -> &str {
        self.alias
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .or_else(|| {
                let d = self.display_name.trim();
                (!d.is_empty()).then_some(d)
            })
            .unwrap_or(self.identity.as_str())
    }
}

/// Ranked mention candidate entry rendered inside the GTK4 autocomplete popover.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RankedMentionCandidate {
    pub identity: String,
    pub display_name: String,
    pub is_all: bool,
    pub is_in_active_channel: bool,
    pub is_online: bool,
}

fn is_mention_prefix_boundary(ch: char) -> bool {
    ch.is_whitespace()
        || matches!(
            ch,
            '(' | '['
                | '{'
                | '"'
                | '\''
                | '，'
                | '（'
                | '。'
                | '！'
                | '？'
                | '：'
                | '、'
                | ','
                | ';'
                | ':'
        )
        || is_cjk_char(ch)
}

fn is_cjk_char(ch: char) -> bool {
    matches!(
        ch as u32,
        0x3400..=0x4DBF
            | 0x4E00..=0x9FFF
            | 0xF900..=0xFAFF
            | 0x3040..=0x30FF
            | 0xAC00..=0xD7AF
    )
}

fn is_mention_after_boundary(after: &str) -> bool {
    let mut chars = after.chars();
    let Some(next) = chars.next() else {
        return true;
    };
    if next.is_alphanumeric() || next == '_' || next == '-' {
        return false;
    }
    if next == '.' {
        return !matches!(chars.next(), Some(ch) if ch.is_alphanumeric() || ch == '_' || ch == '-');
    }
    true
}

/// Wrapper around `mumbo_core::extract_active_mention_query` that also supports
/// CJK-adjacent triggers like `"你好@小明"` while strictly excluding emails.
pub fn extract_composer_mention_query(
    text: &str,
    cursor_byte: usize,
) -> Option<ActiveMentionQuery> {
    if let Some(q) = extract_active_mention_query(text, cursor_byte) {
        return Some(q);
    }
    if cursor_byte > text.len() || !text.is_char_boundary(cursor_byte) {
        return None;
    }
    let before = &text[..cursor_byte];
    for (idx, ch) in before.char_indices().rev() {
        if ch.is_whitespace() {
            return None;
        }
        if ch == '@' {
            let valid_prefix = before[..idx]
                .chars()
                .next_back()
                .is_none_or(is_mention_prefix_boundary);
            if !valid_prefix {
                return None;
            }
            let query_start = idx + '@'.len_utf8();
            return Some(ActiveMentionQuery {
                start_byte: idx,
                end_byte: cursor_byte,
                query: before[query_start..].to_string(),
            });
        }
    }
    None
}

/// Ranks mention autocomplete candidates matching Apple `#570`:
/// 1. `@all` pinned first when `!is_direct_message` (hidden in DMs).
/// 2. Active channel participants (`is_in_active_channel == true`).
/// 3. Online server users (`is_online == true`).
/// 4. Recent channel history senders.
///
/// Prefix matches precede substring matches within each tier; self and ignored
/// users are excluded.
pub fn rank_mention_candidates(
    users: &[MentionUserInfo],
    query: &str,
    is_direct_message: bool,
    self_identity: Option<&str>,
    limit: usize,
) -> Vec<RankedMentionCandidate> {
    if limit == 0 {
        return Vec::new();
    }
    let norm_query = query.trim().to_lowercase();
    let self_id = self_identity.map(str::trim).filter(|s| !s.is_empty());

    let mut result = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();

    if !is_direct_message {
        let include_all = norm_query.is_empty()
            || "all".starts_with(&norm_query)
            || "everyone".starts_with(&norm_query)
            || "所有人".starts_with(&norm_query);
        if include_all {
            let core_all = filter_mention_candidates(&[], &norm_query, true, self_id, 1);
            if !core_all.is_empty() || "所有人".starts_with(&norm_query) {
                seen.insert("all".to_string());
                result.push(RankedMentionCandidate {
                    identity: "all".to_string(),
                    display_name: "all".to_string(),
                    is_all: true,
                    is_in_active_channel: true,
                    is_online: true,
                });
                if result.len() == limit {
                    return result;
                }
            }
        }
    }

    let mut scored: Vec<(u8, u8, String, RankedMentionCandidate)> = Vec::new();
    for user in users {
        let id = user.identity.trim();
        if id.is_empty() || self_id == Some(id) || user.is_ignored {
            continue;
        }
        if !seen.insert(id.to_string()) {
            continue;
        }
        let disp = user.effective_display_name();
        let disp_lower = disp.to_lowercase();
        let id_lower = id.to_lowercase();
        let raw_name_lower = user.display_name.trim().to_lowercase();
        let alias_lower = user
            .alias
            .as_deref()
            .map(|s| s.trim().to_lowercase())
            .unwrap_or_default();

        let match_rank = if norm_query.is_empty()
            || disp_lower.starts_with(&norm_query)
            || id_lower.starts_with(&norm_query)
            || raw_name_lower.starts_with(&norm_query)
            || (!alias_lower.is_empty() && alias_lower.starts_with(&norm_query))
        {
            0u8
        } else if disp_lower.contains(&norm_query)
            || id_lower.contains(&norm_query)
            || raw_name_lower.contains(&norm_query)
            || (!alias_lower.is_empty() && alias_lower.contains(&norm_query))
        {
            1u8
        } else {
            continue;
        };

        let presence_tier = if user.is_in_active_channel {
            0u8
        } else if user.is_online {
            1u8
        } else if user.is_recent_sender {
            2u8
        } else {
            3u8
        };

        scored.push((
            presence_tier,
            match_rank,
            disp_lower,
            RankedMentionCandidate {
                identity: id.to_string(),
                display_name: disp.to_string(),
                is_all: false,
                is_in_active_channel: user.is_in_active_channel,
                is_online: user.is_online,
            },
        ));
    }

    scored.sort_by(|a, b| {
        a.0.cmp(&b.0)
            .then_with(|| a.1.cmp(&b.1))
            .then_with(|| a.2.cmp(&b.2))
            .then_with(|| a.3.identity.cmp(&b.3.identity))
    });

    let remaining = limit - result.len();
    result.extend(scored.into_iter().take(remaining).map(|entry| entry.3));
    result
}

/// Filters users for the `+ New Direct Message` picker popover.
/// Strictly excludes `self_identity`, matches query against display name / alias / identity,
/// and preserves `is_ignored` so ignored users display an `"Ignored"` pill.
pub fn filter_dm_picker_users(
    users: &[MentionUserInfo],
    query: &str,
    self_identity: Option<&str>,
) -> Vec<MentionUserInfo> {
    let norm_query = query.trim().to_lowercase();
    let self_id = self_identity.map(str::trim).filter(|s| !s.is_empty());
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for user in users {
        let id = user.identity.trim();
        if id.is_empty() || self_id == Some(id) || !seen.insert(id.to_string()) {
            continue;
        }
        let disp_lower = user.effective_display_name().to_lowercase();
        let id_lower = id.to_lowercase();
        let matches = norm_query.is_empty()
            || disp_lower.contains(&norm_query)
            || id_lower.contains(&norm_query)
            || user.display_name.to_lowercase().contains(&norm_query);
        if matches {
            out.push(user.clone());
        }
    }
    out.sort_by(|a, b| {
        b.is_online
            .cmp(&a.is_online)
            .then_with(|| {
                a.effective_display_name()
                    .to_lowercase()
                    .cmp(&b.effective_display_name().to_lowercase())
            })
            .then_with(|| a.identity.cmp(&b.identity))
    });
    out
}

/// Replaces the active `@query` span with `@<insert_token> ` in a UTF-8 safe way.
/// Returns `(new_text, new_cursor_byte)`.
pub fn replace_active_mention_token(
    text: &str,
    query: &ActiveMentionQuery,
    insert_token: &str,
) -> (String, usize) {
    if query.start_byte > query.end_byte
        || query.end_byte > text.len()
        || !text.is_char_boundary(query.start_byte)
        || !text.is_char_boundary(query.end_byte)
    {
        return (text.to_string(), text.len());
    }
    let prefix = &text[..query.start_byte];
    let suffix = &text[query.end_byte..];
    let insertion = format!("@{insert_token} ");
    let mut next = String::with_capacity(prefix.len() + insertion.len() + suffix.len());
    next.push_str(prefix);
    next.push_str(&insertion);
    let new_cursor = next.len();
    next.push_str(suffix);
    (next, new_cursor)
}

fn body_contains_mention_token(body: &str, token: &str) -> bool {
    if token.is_empty() {
        return false;
    }
    let mut pos = 0;
    while pos < body.len() {
        let rest = &body[pos..];
        let Some(ch) = rest.chars().next() else {
            break;
        };
        if ch == '@' {
            let valid_prefix = body[..pos]
                .chars()
                .next_back()
                .is_none_or(is_mention_prefix_boundary);
            if valid_prefix {
                let after_at = &rest['@'.len_utf8()..];
                if let Some(after_tok) = after_at.strip_prefix(token) {
                    if is_mention_after_boundary(after_tok) {
                        return true;
                    }
                }
            }
        }
        pos += ch.len_utf8();
    }
    false
}

/// Validates submitted mention metadata, preventing phantom mentions and strictly
/// coercing `mention_all` to `false` in 1:1 DM mode.
pub fn extract_submitted_mentions(
    body: &str,
    selected_identities: &[String],
    mention_all_selected: bool,
    is_direct_message: bool,
) -> (Vec<String>, bool) {
    let mut seen = HashSet::new();
    let mut identities = Vec::new();
    for raw in selected_identities {
        let id = raw.trim();
        if id.is_empty()
            || id == "all"
            || id.len() > MAX_MENTION_IDENTITY_LENGTH
            || id.chars().any(char::is_control)
        {
            continue;
        }
        if !seen.insert(id.to_string()) {
            continue;
        }
        if body_contains_mention_token(body, id) {
            identities.push(id.to_string());
            if identities.len() >= MAX_MENTION_IDENTITIES_PER_MESSAGE {
                break;
            }
        }
    }
    let mention_all = !is_direct_message
        && mention_all_selected
        && (body_contains_mention_token(body, "all")
            || body_contains_mention_token(body, "所有人"));
    (identities, mention_all)
}

/// Keyboard precedence actions for the composer (IME > `@mention` > quick edit / cancel edit > caret).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ComposerKeyAction {
    PassThrough,
    MoveSelectionUp,
    MoveSelectionDown,
    AcceptCandidate,
    InsertNewline,
    DismissPopover,
    EditLastMessage,
    CancelEdit,
    CancelReply,
}

/// Scans `messages` newest-to-oldest and returns the latest own, non-system,
/// non-deleted server-persisted message with non-whitespace text body.
/// Works identically for channels and 1:1 DMs.
pub fn resolve_latest_editable_message<'a>(
    messages: &'a [ChannelMessage],
    local_identity: Option<&str>,
) -> Option<&'a ChannelMessage> {
    let local_id = local_identity.map(str::trim).filter(|s| !s.is_empty())?;
    messages.iter().rev().find(|m| {
        m.sender_identity.trim() == local_id
            && !m.is_system
            && m.server_id
                .as_deref()
                .is_some_and(|sid| !sid.trim().is_empty())
            && m.deleted_at.is_none()
            && !m.body.trim().is_empty()
    })
}

/// Returns `true` when submitting `draft_text` while editing `target` would be
/// a trimmed no-op (must exit edit mode without sending a `PATCH` request).
pub fn is_no_op_edit(target: &ChannelMessage, draft_text: &str) -> bool {
    target.body.trim() == draft_text.trim()
}

/// Arbitrates composer key events enforcing strict precedence:
/// `IME (preedit) > @mention popover > quick edit / cancel edit > caret movement`.
#[allow(clippy::too_many_arguments)]
pub fn decide_composer_key_with_quick_edit(
    key_name: &str,
    has_modifiers: bool,
    has_shift_or_alt: bool,
    is_ime_preedit_active: bool,
    is_mention_popover_open: bool,
    candidate_count: usize,
    is_composer_empty: bool,
    has_pending_attachments: bool,
    is_replying: bool,
    is_editing: bool,
    has_editable_message: bool,
) -> ComposerKeyAction {
    if is_ime_preedit_active {
        return ComposerKeyAction::PassThrough;
    }
    if is_mention_popover_open && candidate_count > 0 {
        return decide_composer_mention_key(key_name, has_shift_or_alt, true, candidate_count);
    }
    match key_name {
        "Up" | "KP_Up"
            if !has_modifiers
                && !has_shift_or_alt
                && is_composer_empty
                && !has_pending_attachments
                && !is_replying
                && !is_editing
                && has_editable_message =>
        {
            ComposerKeyAction::EditLastMessage
        }
        "Escape" if !has_modifiers && !has_shift_or_alt && is_editing => {
            ComposerKeyAction::CancelEdit
        }
        "Escape" if !has_modifiers && !has_shift_or_alt && is_replying => {
            ComposerKeyAction::CancelReply
        }
        _ => ComposerKeyAction::PassThrough,
    }
}

/// Localized `(edited)` indicator caption matching Apple `message-actions` spec.
pub fn edited_caption_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "(edited)",
        ReaderLocale::ZhHans => "(已编辑)",
    }
}

/// Localized Edit Banner title matching Apple `message-actions` spec.
pub fn edit_banner_title_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Editing message",
        ReaderLocale::ZhHans => "正在编辑消息",
    }
}

/// Localized Edit Banner cancel button accessibility label.
pub fn edit_banner_cancel_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Cancel edit",
        ReaderLocale::ZhHans => "取消编辑",
    }
}

/// Localized context menu item label for message editing.
pub fn menu_edit_message_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Edit",
        ReaderLocale::ZhHans => "编辑",
    }
}

/// Canonical 6 quick reaction emojis matching Apple `MumboReactionPolicy.quickEmojis`.
pub const QUICK_REACTION_EMOJIS: [&str; 6] = ["👍", "❤️", "😂", "🎉", "😮", "😢"];

/// Curated palette shown in the `More Emoji…` reaction picker alongside custom input.
pub const MORE_REACTION_EMOJIS: [&str; 24] = [
    "👍", "❤️", "😂", "🎉", "😮", "😢", "🔥", "👏", "🙏", "💯", "✨", "🚀", "👀", "🤔", "😍", "🥳",
    "😎", "🤯", "😅", "😭", "👌", "🙌", "💪", "✅",
];

/// Localized context menu label for opening the full reaction picker.
pub fn menu_more_emoji_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "More Emoji…",
        ReaderLocale::ZhHans => "更多表情…",
    }
}

/// Localized context menu label for replying to a message.
pub fn menu_reply_message_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Reply",
        ReaderLocale::ZhHans => "回复",
    }
}

/// Localized context menu label for deleting a message.
pub fn menu_delete_message_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Delete",
        ReaderLocale::ZhHans => "删除",
    }
}

/// Localized context menu label for copying an image to clipboard.
pub fn menu_copy_image_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Copy Image",
        ReaderLocale::ZhHans => "复制图片",
    }
}

/// Localized context menu label for copying a message's text caption in image menus.
pub fn menu_copy_text_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Copy Text",
        ReaderLocale::ZhHans => "复制文本",
    }
}

/// Localized context menu label for opening Quick Look.
pub fn menu_open_quick_look_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Open in Quick Look",
        ReaderLocale::ZhHans => "在快速查看中打开",
    }
}

/// Localized layout toggle label (`Show as Grid` vs `Show as Stack`).
pub fn menu_image_layout_toggle_label(
    action: ImageLayoutToggleAction,
    locale: ReaderLocale,
) -> &'static str {
    match (action, locale) {
        (ImageLayoutToggleAction::ShowAsGrid, ReaderLocale::En) => "Show as Grid",
        (ImageLayoutToggleAction::ShowAsGrid, ReaderLocale::ZhHans) => "以网格显示",
        (ImageLayoutToggleAction::ShowAsStack, ReaderLocale::En) => "Show as Stack",
        (ImageLayoutToggleAction::ShowAsStack, ReaderLocale::ZhHans) => "以堆叠显示",
    }
}

/// Localized composer Reply banner heading (`Replying to <sender>`).
pub fn reply_banner_title_label(sender_name: &str, locale: ReaderLocale) -> String {
    let trimmed = sender_name.trim();
    let display = if trimmed.is_empty() { "User" } else { trimmed };
    match locale {
        ReaderLocale::En => format!("Replying to {display}"),
        ReaderLocale::ZhHans => format!("回复 {display}"),
    }
}

/// Localized composer Reply banner cancel accessibility label.
pub fn reply_banner_cancel_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Cancel reply",
        ReaderLocale::ZhHans => "取消回复",
    }
}

/// Localized deleted-message tombstone text.
pub fn deleted_tombstone_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "This message was deleted",
        ReaderLocale::ZhHans => "此消息已删除",
    }
}

/// Localized quoted-reply text when the referenced message was deleted.
pub fn original_message_deleted_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Original message was deleted",
        ReaderLocale::ZhHans => "原消息已删除",
    }
}

/// Localized quoted-reply text when the referenced message is outside loaded history.
pub fn original_message_unavailable_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Original message unavailable",
        ReaderLocale::ZhHans => "原消息不可用",
    }
}

/// Localized confirmation dialog title for message deletion.
pub fn delete_message_confirm_title(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Delete Message?",
        ReaderLocale::ZhHans => "删除消息？",
    }
}

/// Localized confirmation dialog body for message deletion.
pub fn delete_message_confirm_body(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "This message will be removed for everyone in this conversation.",
        ReaderLocale::ZhHans => "此消息将在此对话中对所有人移除。",
    }
}

/// Localized accessibility label for a message reaction pill.
pub fn format_reaction_pill_a11y_label(
    emoji: &str,
    count: usize,
    reacted_by_me: bool,
    locale: ReaderLocale,
) -> String {
    match (locale, reacted_by_me) {
        (ReaderLocale::En, true) => format!("{emoji}, {count} reactions, reacted by you"),
        (ReaderLocale::En, false) => format!("{emoji}, {count} reactions"),
        (ReaderLocale::ZhHans, true) => format!("{emoji}，{count} 个回应，你已回应"),
        (ReaderLocale::ZhHans, false) => format!("{emoji}，{count} 个回应"),
    }
}

/// Returns `true` when `msg` may be edited by `local_identity` (author-only,
/// persisted, non-system, non-deleted).
pub fn can_edit_message(msg: &ChannelMessage, local_identity: Option<&str>) -> bool {
    let Some(local_id) = local_identity.map(str::trim).filter(|s| !s.is_empty()) else {
        return false;
    };
    msg.is_local
        && !msg.is_system
        && msg.deleted_at.is_none()
        && msg.sender_identity.trim() == local_id
        && msg
            .server_id
            .as_deref()
            .is_some_and(|sid| !sid.trim().is_empty())
}

/// Returns `true` when `msg` may be deleted by `local_identity`.
/// Authors may delete their own channel or DM messages; moderators may delete
/// others' channel messages but NEVER another user's direct message.
pub fn can_delete_message(
    msg: &ChannelMessage,
    local_identity: Option<&str>,
    can_moderate_channel: bool,
) -> bool {
    let Some(local_id) = local_identity.map(str::trim).filter(|s| !s.is_empty()) else {
        return false;
    };
    if msg.is_system
        || msg.deleted_at.is_some()
        || msg
            .server_id
            .as_deref()
            .is_none_or(|sid| sid.trim().is_empty())
    {
        return false;
    }
    let is_author = msg.sender_identity.trim() == local_id;
    if msg.is_direct {
        is_author
    } else {
        is_author || can_moderate_channel
    }
}

/// Layout toggle item shown in multi-image Photo Stack / Grid context menus.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ImageLayoutToggleAction {
    ShowAsGrid,
    ShowAsStack,
}

/// Pure, unit-testable inventory of unified image + message context menu items
/// mirroring Apple's `IMessagePhotoContextMenuItems` (`docs/ui-reference/ui-motion-and-chat-polish/README.md` §3).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct UnifiedImageContextMenuModel {
    pub quick_reaction_emojis: &'static [&'static str],
    pub shows_more_emoji: bool,
    pub copy_text_action: MessageCopyAction,
    pub shows_reply: bool,
    pub shows_edit: bool,
    pub shows_read_by: bool,
    pub shows_delete: bool,
    pub shows_copy_image: bool,
    pub copy_image_enabled: bool,
    pub shows_open_in_quick_look: bool,
    pub layout_toggle: Option<ImageLayoutToggleAction>,
}

impl UnifiedImageContextMenuModel {
    /// Returns `true` if any message-level action (reactions, reply, edit, read-by, delete, or copy text) is present.
    pub fn has_message_actions(&self) -> bool {
        !self.quick_reaction_emojis.is_empty()
            || self.shows_more_emoji
            || self.copy_text_action != MessageCopyAction::None
            || self.shows_reply
            || self.shows_edit
            || self.shows_read_by
            || self.shows_delete
    }

    /// Returns `true` if any image-level action (`Copy Image`, `Open in Quick Look`, or `Stack ↔ Grid`) is present.
    pub fn has_image_actions(&self) -> bool {
        self.shows_copy_image || self.shows_open_in_quick_look || self.layout_toggle.is_some()
    }
}

/// Resolves the exact unified context menu items for any single image, stacked
/// photo deck, grid tile, captioned image, or expired image message.
#[allow(clippy::too_many_arguments)]
pub fn resolve_unified_image_context_menu(
    is_expired: bool,
    can_copy_image: bool,
    can_open_quick_look: bool,
    layout_toggle: Option<ImageLayoutToggleAction>,
    raw_body: &str,
    is_deleted: bool,
    is_system: bool,
    has_server_id: bool,
    can_edit: bool,
    can_delete: bool,
    has_read_by: bool,
) -> UnifiedImageContextMenuModel {
    let shows_actions = !is_system && !is_deleted && has_server_id;
    let copy_text_action = if is_system || raw_body.trim().is_empty() {
        MessageCopyAction::None
    } else {
        resolve_message_copy_action(raw_body, is_deleted, None)
    };
    UnifiedImageContextMenuModel {
        quick_reaction_emojis: if shows_actions {
            &QUICK_REACTION_EMOJIS
        } else {
            &[]
        },
        shows_more_emoji: shows_actions,
        copy_text_action,
        shows_reply: shows_actions,
        shows_edit: shows_actions && can_edit,
        shows_read_by: shows_actions && has_read_by,
        shows_delete: shows_actions && can_delete,
        shows_copy_image: !is_expired && !is_deleted,
        copy_image_enabled: !is_expired && !is_deleted && can_copy_image,
        shows_open_in_quick_look: !is_expired && !is_deleted && can_open_quick_look,
        layout_toggle: if is_deleted { None } else { layout_toggle },
    }
}

/// Dynamic copy action displayed at the top of a unified message bubble menu.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MessageCopyAction {
    /// No copy item (deleted tombstone or empty raw body).
    None,
    /// Copy the full raw message body (`"Copy"` / `"复制"`).
    CopyMessage { text: String },
    /// Copy only the currently selected UTF-8 substring (`"Copy Selected Text"` / `"复制所选文本"`).
    CopySelectedText { text: String },
}

impl MessageCopyAction {
    /// Returns the localized menu label for this copy action, or `None` when omitted.
    pub fn menu_label(&self, locale: ReaderLocale) -> Option<&'static str> {
        match self {
            Self::None => None,
            Self::CopyMessage { .. } => Some(menu_copy_message_label(locale)),
            Self::CopySelectedText { .. } => Some(menu_copy_selected_text_label(locale)),
        }
    }

    /// Returns the exact text payload to place on the clipboard, or `None` when omitted.
    pub fn payload(&self) -> Option<&str> {
        match self {
            Self::None => None,
            Self::CopyMessage { text } | Self::CopySelectedText { text } => Some(text.as_str()),
        }
    }
}

/// Localized context menu item label for copying the full message body.
pub fn menu_copy_message_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Copy",
        ReaderLocale::ZhHans => "复制",
    }
}

/// Localized context menu item label for copying the active text selection.
pub fn menu_copy_selected_text_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Copy Selected Text",
        ReaderLocale::ZhHans => "复制所选文本",
    }
}

/// Extracts a UTF-8-safe substring using Unicode scalar (`.chars()`) bounds matching
/// GTK4's `Label::selection_bounds()` semantics.
///
/// Reversed bounds (`start_char > end_char`) are normalized, negative bounds clamp to `0`,
/// and oversized bounds clamp to the end of `label_text`. Returns `None` when empty or
/// collapsed; never slices raw UTF-8 byte offsets.
pub fn extract_label_selected_text(
    label_text: &str,
    start_char: i32,
    end_char: i32,
) -> Option<String> {
    if label_text.is_empty() || start_char == end_char {
        return None;
    }
    let lo = start_char.min(end_char).max(0) as usize;
    let hi = start_char.max(end_char).max(0) as usize;
    if lo == hi {
        return None;
    }
    let mut start_byte = label_text.len();
    let mut end_byte = label_text.len();
    for (idx, (byte_pos, _)) in label_text.char_indices().enumerate() {
        if idx == lo {
            start_byte = byte_pos;
        }
        if idx == hi {
            end_byte = byte_pos;
            break;
        }
    }
    if start_byte >= end_byte {
        return None;
    }
    Some(label_text[start_byte..end_byte].to_string())
}

/// Resolves whether a message bubble menu shows `Copy`, `Copy Selected Text`, or no copy item.
///
/// Always prefers `raw_body` (preserving exact whitespace and emoji spacing) for full-message
/// copy so structured-mention Pango markup never alters the copied payload.
pub fn resolve_message_copy_action(
    raw_body: &str,
    is_deleted: bool,
    selected_text: Option<&str>,
) -> MessageCopyAction {
    if is_deleted || raw_body.is_empty() {
        return MessageCopyAction::None;
    }
    if let Some(selected) = selected_text.filter(|s| !s.is_empty()) {
        return MessageCopyAction::CopySelectedText {
            text: selected.to_string(),
        };
    }
    MessageCopyAction::CopyMessage {
        text: raw_body.to_string(),
    }
}

/// Arbitrates composer key events according to `docs/ui-reference/mentions-and-direct-messages/README.md` §4.
pub fn decide_composer_mention_key(
    key_name: &str,
    has_shift_or_alt: bool,
    is_popover_open: bool,
    candidate_count: usize,
) -> ComposerKeyAction {
    if !is_popover_open || candidate_count == 0 {
        return ComposerKeyAction::PassThrough;
    }
    match key_name {
        "Up" | "KP_Up" => ComposerKeyAction::MoveSelectionUp,
        "Down" | "KP_Down" => ComposerKeyAction::MoveSelectionDown,
        "Tab" | "ISO_Left_Tab" => ComposerKeyAction::AcceptCandidate,
        "Return" | "KP_Enter" => {
            if has_shift_or_alt {
                ComposerKeyAction::InsertNewline
            } else {
                ComposerKeyAction::AcceptCandidate
            }
        }
        "Escape" => ComposerKeyAction::DismissPopover,
        _ => ComposerKeyAction::PassThrough,
    }
}

/// Pure state controller for the GTK4 `@` autocomplete popover.
#[derive(Debug, Clone, Default)]
pub struct MentionAutocompleteState {
    active_query: Option<ActiveMentionQuery>,
    candidates: Vec<RankedMentionCandidate>,
    selected_index: usize,
    selected_identities: Vec<String>,
    mention_all_selected: bool,
    dismissed: bool,
}

impl MentionAutocompleteState {
    pub fn is_open(&self) -> bool {
        !self.dismissed && self.active_query.is_some() && !self.candidates.is_empty()
    }

    pub fn candidates(&self) -> &[RankedMentionCandidate] {
        &self.candidates
    }

    pub fn selected_index(&self) -> usize {
        self.selected_index
    }

    pub fn selected_identities(&self) -> &[String] {
        &self.selected_identities
    }

    pub fn mention_all_selected(&self) -> bool {
        self.mention_all_selected
    }

    pub fn update_from_input(
        &mut self,
        text: &str,
        cursor_byte: usize,
        users: &[MentionUserInfo],
        is_direct_message: bool,
        self_identity: Option<&str>,
    ) {
        let Some(query) = extract_composer_mention_query(text, cursor_byte) else {
            self.active_query = None;
            self.candidates.clear();
            self.selected_index = 0;
            self.dismissed = false;
            return;
        };
        let query_changed = self
            .active_query
            .as_ref()
            .is_none_or(|prev| prev.start_byte != query.start_byte || prev.query != query.query);
        if query_changed {
            self.dismissed = false;
        }
        self.candidates = rank_mention_candidates(
            users,
            &query.query,
            is_direct_message,
            self_identity,
            MENTION_POPOVER_MAX_VISIBLE_ROWS.max(12),
        );
        self.active_query = Some(query);
        if self.candidates.is_empty() || self.selected_index >= self.candidates.len() {
            self.selected_index = 0;
        }
    }

    pub fn move_up(&mut self) {
        if self.candidates.is_empty() {
            return;
        }
        if self.selected_index == 0 {
            self.selected_index = self.candidates.len() - 1;
        } else {
            self.selected_index -= 1;
        }
    }

    pub fn move_down(&mut self) {
        if self.candidates.is_empty() {
            return;
        }
        self.selected_index = (self.selected_index + 1) % self.candidates.len();
    }

    pub fn set_selected_index(&mut self, idx: usize) {
        if idx < self.candidates.len() {
            self.selected_index = idx;
        }
    }

    pub fn dismiss(&mut self) {
        self.dismissed = true;
    }

    pub fn accept_selected(&mut self, text: &str) -> Option<(String, usize)> {
        self.accept_index(text, self.selected_index)
    }

    pub fn accept_index(&mut self, text: &str, index: usize) -> Option<(String, usize)> {
        let query = self.active_query.clone()?;
        let candidate = self.candidates.get(index)?.clone();
        let result = replace_active_mention_token(text, &query, &candidate.identity);
        if candidate.is_all {
            self.mention_all_selected = true;
        } else if !self
            .selected_identities
            .iter()
            .any(|id| id == &candidate.identity)
        {
            self.selected_identities.push(candidate.identity);
        }
        self.active_query = None;
        self.candidates.clear();
        self.selected_index = 0;
        self.dismissed = false;
        Some(result)
    }

    /// Extracts validated `(mention_identities, mention_all)` for submit and resets state.
    pub fn consume_for_submit(
        &mut self,
        body: &str,
        is_direct_message: bool,
    ) -> (Vec<String>, bool) {
        let out = extract_submitted_mentions(
            body,
            &self.selected_identities,
            self.mention_all_selected,
            is_direct_message,
        );
        self.reset();
        out
    }

    pub fn reset(&mut self) {
        self.active_query = None;
        self.candidates.clear();
        self.selected_index = 0;
        self.selected_identities.clear();
        self.mention_all_selected = false;
        self.dismissed = false;
    }
}

/// Sorts direct conversations by `last_message_at DESC, peer_identity ASC`.
pub fn sort_direct_conversations(conversations: &mut [DirectConversation]) {
    conversations.sort_by(|a, b| {
        let ta = parse_rfc3339_millis(&a.last_message_at);
        let tb = parse_rfc3339_millis(&b.last_message_at);
        let time_ord = match (ta, tb) {
            (Some(ms_a), Some(ms_b)) => ms_b
                .cmp(&ms_a)
                .then_with(|| b.last_message_at.cmp(&a.last_message_at)),
            (Some(_), None) => std::cmp::Ordering::Less,
            (None, Some(_)) => std::cmp::Ordering::Greater,
            (None, None) => b.last_message_at.cmp(&a.last_message_at),
        };
        time_ord.then_with(|| a.peer_identity.cmp(&b.peer_identity))
    });
}

/// Formats a compact DM inbox preview line matching Apple `#572`.
pub fn format_dm_preview(
    body: &str,
    has_attachments: bool,
    is_from_self: bool,
    locale: ReaderLocale,
) -> String {
    let trimmed = body.trim();
    let core = if !trimmed.is_empty() {
        trimmed.replace('\n', " ")
    } else if has_attachments {
        match locale {
            ReaderLocale::En => "[Image]".to_string(),
            ReaderLocale::ZhHans => "[图片]".to_string(),
        }
    } else {
        String::new()
    };
    if core.is_empty() {
        return core;
    }
    if is_from_self {
        match locale {
            ReaderLocale::En => format!("You: {core}"),
            ReaderLocale::ZhHans => format!("你：{core}"),
        }
    } else {
        core
    }
}

/// Formats a compact relative timestamp (`"now"`, `"2m"`, `"1h"`, `"1d"`) for DM rows.
pub fn format_dm_relative_time(iso: &str, now_ms: i64) -> String {
    let Some(ts_ms) = parse_rfc3339_millis(iso) else {
        return String::new();
    };
    let diff_secs = ((now_ms - ts_ms) / 1000).max(0);
    if diff_secs < 60 {
        "now".to_string()
    } else if diff_secs < 3600 {
        format!("{}m", diff_secs / 60)
    } else if diff_secs < 86_400 {
        format!("{}h", diff_secs / 3600)
    } else {
        format!("{}d", diff_secs / 86_400)
    }
}

// ---------------------------------------------------------------------------
// Localized Mention & DM Strings (`en` / `zh-Hans`)
// ---------------------------------------------------------------------------

pub fn dm_section_title(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "DIRECT MESSAGES",
        ReaderLocale::ZhHans => "私信",
    }
}

pub fn dm_new_title(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "New Direct Message",
        ReaderLocale::ZhHans => "发起私信",
    }
}

pub fn dm_search_placeholder(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Search people…",
        ReaderLocale::ZhHans => "搜索成员…",
    }
}

pub fn dm_empty_inbox_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "No direct messages yet",
        ReaderLocale::ZhHans => "暂无私信会话",
    }
}

pub fn dm_no_matching_people_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "No matching people",
        ReaderLocale::ZhHans => "未找到匹配的成员",
    }
}

pub fn dm_back_to_channel_label(channel_name: &str, locale: ReaderLocale) -> String {
    let clean = channel_name.trim().trim_start_matches('#');
    let display = if clean.is_empty() { "General" } else { clean };
    match locale {
        ReaderLocale::En => format!("Back to #{display}"),
        ReaderLocale::ZhHans => format!("返回 #{display}"),
    }
}

pub fn dm_action_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Message",
        ReaderLocale::ZhHans => "私聊",
    }
}

pub fn dm_ignored_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Ignored",
        ReaderLocale::ZhHans => "已忽略",
    }
}

pub fn dm_online_label(is_online: bool, locale: ReaderLocale) -> &'static str {
    match (locale, is_online) {
        (ReaderLocale::En, true) => "Online",
        (ReaderLocale::En, false) => "Offline",
        (ReaderLocale::ZhHans, true) => "在线",
        (ReaderLocale::ZhHans, false) => "离线",
    }
}

pub fn dm_privacy_footer_label(peer_name: &str, locale: ReaderLocale) -> String {
    match locale {
        ReaderLocale::En => {
            format!("Direct messages are private between you and {peer_name}. @all is disabled.")
        }
        ReaderLocale::ZhHans => format!("仅你与 {peer_name} 可见此私信会话，已禁用 @所有人。"),
    }
}

pub fn dm_empty_thread_title(peer_name: &str, locale: ReaderLocale) -> String {
    match locale {
        ReaderLocale::En => format!("Start a conversation with {peer_name}"),
        ReaderLocale::ZhHans => format!("开始与 {peer_name} 对话"),
    }
}

pub fn mention_all_subtitle(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Notify everyone in channel",
        ReaderLocale::ZhHans => "通知频道内所有人",
    }
}

pub fn chat_mention_pref_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Chat mention",
        ReaderLocale::ZhHans => "提及我",
    }
}

pub fn show_message_text_pref_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::En => "Show message text",
        ReaderLocale::ZhHans => "显示消息内容",
    }
}

pub fn mention_badge_a11y_label(count: u64, locale: ReaderLocale) -> String {
    match (locale, count) {
        (ReaderLocale::En, 1) => "1 unread mention".to_string(),
        (ReaderLocale::En, n) => format!("{n} unread mentions"),
        (ReaderLocale::ZhHans, n) => format!("{n} 条提及未读"),
    }
}

pub fn dm_unread_a11y_label(count: u64, locale: ReaderLocale) -> String {
    match (locale, count) {
        (ReaderLocale::En, 1) => "1 unread direct message".to_string(),
        (ReaderLocale::En, n) => format!("{n} unread direct messages"),
        (ReaderLocale::ZhHans, n) => format!("{n} 条未读私信"),
    }
}

// ---------------------------------------------------------------------------
// Apple #549 / #610 Liquid Glass Parity Helpers (Pure Headless)
// ---------------------------------------------------------------------------

/// Default vertical fade band height (px) for soft scroll-edge blur/fade overlays.
pub const SCROLL_EDGE_FADE_BAND_PX: f64 = 24.0;
/// Default horizontal fade band width (px) for horizontal attachment strips.
pub const SCROLL_EDGE_HORIZONTAL_FADE_BAND_PX: f64 = 20.0;

/// Opacities `(start, end)` for soft scroll-edge fade masks (strictly `0.0` at exact edges).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct ScrollEdgeFadeOpacities {
    pub start: f64,
    pub end: f64,
}

/// Computes a smoothstep fade opacity in `[0.0, 1.0]` for a single scroll edge.
/// Strictly `0.0` at exact edge (`distance_from_edge <= 0.0`), when empty, or non-scrollable.
pub fn scroll_edge_fade_opacity(
    distance_from_edge: f64,
    fade_band_px: f64,
    is_scrollable: bool,
    has_content: bool,
) -> f64 {
    if !has_content
        || !is_scrollable
        || !distance_from_edge.is_finite()
        || !fade_band_px.is_finite()
        || fade_band_px <= 0.0
        || distance_from_edge <= 0.0
    {
        return 0.0;
    }
    let t = (distance_from_edge / fade_band_px).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

/// Computes `(start, end)` soft scroll-edge opacities from a GTK adjustment tuple.
pub fn compute_scroll_edge_fade(
    value: f64,
    lower: f64,
    upper: f64,
    page_size: f64,
    fade_band_px: f64,
    has_content: bool,
) -> ScrollEdgeFadeOpacities {
    if !has_content
        || !value.is_finite()
        || !lower.is_finite()
        || !upper.is_finite()
        || !page_size.is_finite()
        || page_size <= 0.0
    {
        return ScrollEdgeFadeOpacities {
            start: 0.0,
            end: 0.0,
        };
    }
    let range = (upper - lower) - page_size;
    let is_scrollable = range > 0.5;
    if !is_scrollable {
        return ScrollEdgeFadeOpacities {
            start: 0.0,
            end: 0.0,
        };
    }
    let dist_start = (value - lower).max(0.0);
    let dist_end = ((upper - page_size) - value).max(0.0);
    ScrollEdgeFadeOpacities {
        start: scroll_edge_fade_opacity(dist_start, fade_band_px, true, true),
        end: scroll_edge_fade_opacity(dist_end, fade_band_px, true, true),
    }
}

/// Canonical Apple `#610` Quick Look window sizing bounds.
pub const QUICK_LOOK_MIN_WIDTH: i32 = 360;
pub const QUICK_LOOK_MIN_HEIGHT: i32 = 280;
pub const QUICK_LOOK_MAX_SCREEN_FRACTION: f64 = 0.78;
pub const QUICK_LOOK_FALLBACK_WIDTH: i32 = 640;
pub const QUICK_LOOK_FALLBACK_HEIGHT: i32 = 480;
pub const QUICK_LOOK_CHROME_HEIGHT: i32 = 110;
pub const QUICK_LOOK_STAGE_PAD_WIDTH: i32 = 48;

/// Computes proportional 100%-scale Quick Look window dimensions bounded by
/// `360×280` minimum and `78%` of the active monitor geometry.
pub fn compute_proportional_quick_look_size(
    img_w: Option<u32>,
    img_h: Option<u32>,
    monitor_w: i32,
    monitor_h: i32,
) -> (i32, i32) {
    let max_w = ((monitor_w.max(QUICK_LOOK_MIN_WIDTH) as f64) * QUICK_LOOK_MAX_SCREEN_FRACTION)
        .floor() as i32;
    let max_h = ((monitor_h.max(QUICK_LOOK_MIN_HEIGHT) as f64) * QUICK_LOOK_MAX_SCREEN_FRACTION)
        .floor() as i32;
    let clamped_max_w = max_w.max(QUICK_LOOK_MIN_WIDTH);
    let clamped_max_h = max_h.max(QUICK_LOOK_MIN_HEIGHT);
    let max_content_w = (clamped_max_w - QUICK_LOOK_STAGE_PAD_WIDTH).max(1) as f64;
    let max_content_h = (clamped_max_h - QUICK_LOOK_CHROME_HEIGHT).max(1) as f64;

    let (content_w, content_h) = match (img_w, img_h) {
        (Some(w), Some(h)) if w > 0 && h > 0 => {
            let wf = f64::from(w);
            let hf = f64::from(h);
            let fit_scale = 1.0_f64.min(max_content_w / wf).min(max_content_h / hf);
            (
                (wf * fit_scale).round() as i32,
                (hf * fit_scale).round() as i32,
            )
        }
        _ => (
            QUICK_LOOK_FALLBACK_WIDTH.min(max_content_w as i32),
            QUICK_LOOK_FALLBACK_HEIGHT.min(max_content_h as i32),
        ),
    };

    (
        (content_w + QUICK_LOOK_STAGE_PAD_WIDTH).clamp(QUICK_LOOK_MIN_WIDTH, clamped_max_w),
        (content_h + QUICK_LOOK_CHROME_HEIGHT).clamp(QUICK_LOOK_MIN_HEIGHT, clamped_max_h),
    )
}

/// Computes the aspect-fitted image rectangle centered inside a thumbnail container.
pub fn fitted_thumbnail_rect(
    origin_rect: (i32, i32, i32, i32),
    img_w: Option<u32>,
    img_h: Option<u32>,
) -> (f64, f64, f64, f64) {
    let (ox, oy, ow, oh) = origin_rect;
    let cw = f64::from(ow.max(1));
    let ch = f64::from(oh.max(1));
    let (Some(iw), Some(ih)) = (img_w, img_h) else {
        return (f64::from(ox), f64::from(oy), cw, ch);
    };
    if iw == 0 || ih == 0 {
        return (f64::from(ox), f64::from(oy), cw, ch);
    }
    let scale = (cw / f64::from(iw)).min(ch / f64::from(ih));
    let rw = f64::from(iw) * scale;
    let rh = f64::from(ih) * scale;
    let rx = f64::from(ox) + (cw - rw) * 0.5;
    let ry = f64::from(oy) + (ch - rh) * 0.5;
    (rx, ry, rw, rh)
}

/// Converts image pixels to logical units (100% scale) on a HiDPI display.
pub fn logical_image_dimension(pixels: u32, scale_factor: i32) -> u32 {
    let scale = scale_factor.max(1) as u32;
    pixels.div_ceil(scale)
}

/// Geometry of the gallery window relative to the window it was opened from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct GalleryStageGeometry {
    pub parent_size: (i32, i32),
    pub window_size: (i32, i32),
    /// Stage rectangle inside the gallery window.
    pub stage_rect: (i32, i32, i32, i32),
}

/// Rectangle, in stage coordinates, that the whole stage has to shrink to so the
/// fitted image inside it lands exactly on the clicked thumbnail.
///
/// `thumbnail` is the visible image rect in parent-window coordinates. The
/// gallery is modal and transient, which window managers center on the parent.
pub fn gallery_stage_origin_rect(
    thumbnail: (f64, f64, f64, f64),
    image_size: Option<(u32, u32)>,
    geometry: GalleryStageGeometry,
) -> Option<(i32, i32, i32, i32)> {
    let (tx, ty, tw, th) = thumbnail;
    let (sx, sy, sw, sh) = geometry.stage_rect;
    if tw <= 0.0 || th <= 0.0 || sw <= 0 || sh <= 0 {
        return None;
    }
    let (stage_w, stage_h) = (f64::from(sw), f64::from(sh));
    let fitted_w = match image_size {
        Some((iw, ih)) if iw > 0 && ih > 0 => {
            let (iw, ih) = (f64::from(iw), f64::from(ih));
            iw * 1.0_f64.min(stage_w / iw).min(stage_h / ih)
        }
        _ => stage_w,
    };
    let scale = tw / fitted_w;
    let window_x = f64::from(geometry.parent_size.0 - geometry.window_size.0) * 0.5;
    let window_y = f64::from(geometry.parent_size.1 - geometry.window_size.1) * 0.5;
    let center_x = tx + tw * 0.5 - window_x - f64::from(sx);
    let center_y = ty + th * 0.5 - window_y - f64::from(sy);
    let (w, h) = (stage_w * scale, stage_h * scale);
    Some((
        (center_x - w * 0.5).round() as i32,
        (center_y - h * 0.5).round() as i32,
        w.round().max(1.0) as i32,
        h.round().max(1.0) as i32,
    ))
}

/// Live thumbnail bounds returned alongside its fit mode (`Cover` vs `Contain`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ThumbnailBoundsEntry {
    pub rect: (i32, i32, i32, i32),
    /// `true` for aspect-fill (`ContentFit::Cover`) stack cards & grid tiles;
    /// `false` for aspect-fit (`ContentFit::Contain`) single-image cards.
    pub fills_bounds: bool,
}

/// Result of invoking a live thumbnail bounds resolver for a specific widget owner.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResolvedBounds {
    /// Widget is mounted, mapped, and intersects the visible scroll viewport.
    Rect((i32, i32, i32, i32)),
    /// Widget is still alive, but hidden/unmapped or scrolled outside the viewport.
    OffScreen,
    /// Widget has been dropped or detached from the tree.
    Detached,
}

/// Pure resolver closure queried lazily during Quick Look open/close animations.
pub type BoundsResolverFn = Rc<dyn Fn() -> ResolvedBounds>;

/// Shared reference-counted registry of owner-scoped Quick Look thumbnail resolvers.
pub type SharedQuickLookBoundsRegistry = Rc<RefCell<QuickLookBoundsRegistry>>;

struct BoundsResolverEntry {
    owner_id: u64,
    fills_bounds: bool,
    resolver: BoundsResolverFn,
}

/// Snapshot of cloned resolver handles for re-entrancy-safe lookup outside any `RefCell` borrow.
pub struct BoundsResolverSnapshot {
    pub primaries: Vec<(bool, BoundsResolverFn)>,
    pub fallbacks: Vec<(bool, BoundsResolverFn)>,
    pub cached: Option<ThumbnailBoundsEntry>,
}

/// Owner-scoped registry mapping attachment IDs to live thumbnail bounds resolvers.
///
/// Mirrors Apple's `MumboQuickLookFrameStore` (`#707` / PR `#712`): individual widget
/// owners register and unregister themselves on teardown so channel switches never
/// bulk-wipe newly mounted widgets belonging to the target channel.
#[derive(Default)]
pub struct QuickLookBoundsRegistry {
    next_owner_id: u64,
    primary: HashMap<String, Vec<BoundsResolverEntry>>,
    fallback: HashMap<String, Vec<BoundsResolverEntry>>,
    cached_bounds: HashMap<String, ThumbnailBoundsEntry>,
}

impl QuickLookBoundsRegistry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn new_shared() -> SharedQuickLookBoundsRegistry {
        Rc::new(RefCell::new(Self::new()))
    }

    pub fn allocate_owner_id(&mut self) -> u64 {
        self.next_owner_id = self.next_owner_id.wrapping_add(1).max(1);
        self.next_owner_id
    }

    pub fn set_primary_resolver(
        &mut self,
        attachment_id: impl Into<String>,
        owner_id: u64,
        fills_bounds: bool,
        resolver: BoundsResolverFn,
    ) {
        let key = attachment_id.into();
        let entries = self.primary.entry(key).or_default();
        entries.retain(|e| e.owner_id != owner_id);
        entries.push(BoundsResolverEntry {
            owner_id,
            fills_bounds,
            resolver,
        });
    }

    pub fn set_fallback_resolver(
        &mut self,
        attachment_id: impl Into<String>,
        owner_id: u64,
        fills_bounds: bool,
        resolver: BoundsResolverFn,
    ) {
        let key = attachment_id.into();
        let entries = self.fallback.entry(key).or_default();
        entries.retain(|e| e.owner_id != owner_id);
        entries.push(BoundsResolverEntry {
            owner_id,
            fills_bounds,
            resolver,
        });
    }

    pub fn set_cached_bounds(
        &mut self,
        attachment_id: impl Into<String>,
        rect: (i32, i32, i32, i32),
        fills_bounds: bool,
    ) {
        let key = attachment_id.into();
        if rect.2 > 0 && rect.3 > 0 {
            self.cached_bounds
                .insert(key, ThumbnailBoundsEntry { rect, fills_bounds });
        } else {
            self.cached_bounds.remove(&key);
        }
    }

    /// Removes all primary and fallback resolvers owned by `owner_id`.
    /// Cached bounds for an attachment are dropped only when the last primary owner
    /// for that attachment is removed and `owner_id` was registered on it.
    pub fn unregister_owner(&mut self, owner_id: u64) {
        let mut empty_primary_keys = Vec::new();
        for (key, entries) in &mut self.primary {
            let before = entries.len();
            entries.retain(|e| e.owner_id != owner_id);
            if entries.is_empty() {
                empty_primary_keys.push((key.clone(), entries.len() < before));
            }
        }
        for (key, had_owner) in empty_primary_keys {
            self.primary.remove(&key);
            if had_owner {
                self.cached_bounds.remove(&key);
            }
        }

        self.fallback.retain(|_, entries| {
            entries.retain(|e| e.owner_id != owner_id);
            !entries.is_empty()
        });
    }

    /// Clones resolver handles for `attachment_id` so callers can drop any `RefCell`
    /// borrow before invoking closures that query GTK layout state.
    pub fn snapshot_resolvers(&self, attachment_id: &str) -> BoundsResolverSnapshot {
        let primaries = self
            .primary
            .get(attachment_id)
            .map(|list| {
                list.iter()
                    .rev()
                    .map(|e| (e.fills_bounds, Rc::clone(&e.resolver)))
                    .collect()
            })
            .unwrap_or_default();
        let fallbacks = self
            .fallback
            .get(attachment_id)
            .map(|list| {
                list.iter()
                    .rev()
                    .map(|e| (e.fills_bounds, Rc::clone(&e.resolver)))
                    .collect()
            })
            .unwrap_or_default();
        let cached = self.cached_bounds.get(attachment_id).copied();
        BoundsResolverSnapshot {
            primaries,
            fallbacks,
            cached,
        }
    }

    #[cfg(test)]
    pub fn owner_count_for(&self, attachment_id: &str) -> (usize, usize) {
        (
            self.primary.get(attachment_id).map_or(0, Vec::len),
            self.fallback.get(attachment_id).map_or(0, Vec::len),
        )
    }
}

/// Resolves live thumbnail bounds without holding the registry's `RefCell` borrow
/// across resolver invocations (re-entrancy safe for GTK signals).
pub fn resolve_quick_look_bounds(
    registry: &SharedQuickLookBoundsRegistry,
    attachment_id: &str,
) -> Option<ThumbnailBoundsEntry> {
    let BoundsResolverSnapshot {
        primaries,
        fallbacks,
        cached,
    } = registry.borrow().snapshot_resolvers(attachment_id);
    let mut saw_alive_primary = false;

    for (fills_bounds, resolver) in primaries {
        match resolver() {
            ResolvedBounds::Detached => continue,
            ResolvedBounds::OffScreen => {
                saw_alive_primary = true;
            }
            ResolvedBounds::Rect(rect) if rect.2 > 0 && rect.3 > 0 => {
                return Some(ThumbnailBoundsEntry { rect, fills_bounds });
            }
            ResolvedBounds::Rect(_) => {
                saw_alive_primary = true;
            }
        }
    }

    for (fills_bounds, resolver) in fallbacks {
        if let ResolvedBounds::Rect(rect) = resolver() {
            if rect.2 > 0 && rect.3 > 0 {
                return Some(ThumbnailBoundsEntry { rect, fills_bounds });
            }
        }
    }

    if saw_alive_primary {
        return None;
    }

    cached.filter(|entry| entry.rect.2 > 0 && entry.rect.3 > 0)
}

/// Clips `rect` `(x, y, w, h)` to the visible `viewport` rectangle.
/// Returns `None` if the intersection is empty or either rect has non-positive size.
pub fn clip_rect_to_viewport(
    rect: (i32, i32, i32, i32),
    viewport: (i32, i32, i32, i32),
) -> Option<(i32, i32, i32, i32)> {
    let (rx, ry, rw, rh) = rect;
    let (vx, vy, vw, vh) = viewport;
    if rw <= 0 || rh <= 0 || vw <= 0 || vh <= 0 {
        return None;
    }
    let left = rx.max(vx);
    let top = ry.max(vy);
    let right = rx.saturating_add(rw).min(vx.saturating_add(vw));
    let bottom = ry.saturating_add(rh).min(vy.saturating_add(vh));
    let w = right - left;
    let h = bottom - top;
    if w <= 0 || h <= 0 {
        None
    } else {
        Some((left, top, w, h))
    }
}

/// Computes the exact Quick Look transition source rect for a resolved thumbnail.
/// Aspect-fill stack cards / grid tiles (`fills_bounds = true`) zoom to/from their
/// full bounds; aspect-fit single images (`fills_bounds = false`) use the fitted rect.
pub fn transition_source_rect(
    entry: ThumbnailBoundsEntry,
    img_w: Option<u32>,
    img_h: Option<u32>,
) -> (i32, i32, i32, i32) {
    if entry.fills_bounds {
        return entry.rect;
    }
    let (rx, ry, rw, rh) = fitted_thumbnail_rect(entry.rect, img_w, img_h);
    (
        rx.round() as i32,
        ry.round() as i32,
        rw.round().max(1.0) as i32,
        rh.round().max(1.0) as i32,
    )
}

/// Rounds a floating-point slider value to `0.01` increments before magnetic snapping.
pub fn round_to_centi(raw: f64) -> f64 {
    if !raw.is_finite() {
        return 1.0;
    }
    (raw * 100.0).round() / 100.0
}

/// Smooth wheel/trackpad scroll accumulator with debounce for Photo Stack flipping.
pub const PHOTO_STACK_WHEEL_THRESHOLD: f64 = 0.8;
pub const PHOTO_STACK_WHEEL_COOLDOWN_MS: u64 = 180;

#[derive(Debug, Default)]
pub struct PhotoStackWheelAccumulator {
    accum: f64,
    last_event_ms: Option<u64>,
    last_flip_ms: Option<u64>,
}

impl PhotoStackWheelAccumulator {
    pub fn reset(&mut self) {
        self.accum = 0.0;
        self.last_event_ms = None;
    }

    /// Feeds a horizontal/vertical scroll event and returns `Some(±1)` to flip one card.
    pub fn feed(&mut self, dx: f64, dy: f64, is_discrete: bool, now_ms: u64) -> Option<isize> {
        if !dx.is_finite() || !dy.is_finite() {
            return None;
        }
        let dominant = if dx.abs() >= dy.abs() { dx } else { dy };
        if dominant.abs() < 1e-4 {
            return None;
        }
        if let Some(last_flip) = self.last_flip_ms {
            if now_ms.saturating_sub(last_flip) < PHOTO_STACK_WHEEL_COOLDOWN_MS {
                return None;
            }
        }
        if is_discrete {
            self.accum = 0.0;
            self.last_event_ms = Some(now_ms);
            self.last_flip_ms = Some(now_ms);
            return Some(if dominant > 0.0 { 1 } else { -1 });
        }
        if let Some(prev) = self.last_event_ms {
            if now_ms.saturating_sub(prev) > PHOTO_STACK_WHEEL_COOLDOWN_MS {
                self.accum = 0.0;
            }
        }
        if self.accum != 0.0 && self.accum.signum() != dominant.signum() {
            self.accum = 0.0;
        }
        self.last_event_ms = Some(now_ms);
        self.accum += dominant;
        if self.accum.abs() >= PHOTO_STACK_WHEEL_THRESHOLD {
            let step = if self.accum > 0.0 { 1 } else { -1 };
            self.accum = 0.0;
            self.last_flip_ms = Some(now_ms);
            Some(step)
        } else {
            None
        }
    }
}

/// RGBA color in `[0.0, 1.0]` used for sampled single-image bubble tails.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TailColorRgba {
    pub r: f64,
    pub g: f64,
    pub b: f64,
    pub a: f64,
}

/// Top/bottom vertical gradient fill sampled from the `min(16, w) × min(16, h)` corner patch.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CornerTailGradient {
    pub top: TailColorRgba,
    pub bottom: TailColorRgba,
}

impl CornerTailGradient {
    pub const fn fallback() -> Self {
        Self {
            top: TailColorRgba {
                r: 0.50,
                g: 0.50,
                b: 0.52,
                a: 0.28,
            },
            bottom: TailColorRgba {
                r: 0.45,
                g: 0.45,
                b: 0.48,
                a: 0.38,
            },
        }
    }
}

/// Samples the bottom `min(16, w) × min(16, h)` corner patch of host-endian ARGB32
/// pixels (matching `gdk::Texture::download`) and splits it into top/bottom halves.
pub fn sample_bottom_corner_gradient_argb32(
    pixels: &[u8],
    width: usize,
    height: usize,
    rowstride: usize,
    physical_right: bool,
) -> CornerTailGradient {
    if width == 0 || height == 0 || rowstride < width.saturating_mul(4) {
        return CornerTailGradient::fallback();
    }
    let patch_w = width.min(16);
    let patch_h = height.min(16);
    let x0 = if physical_right { width - patch_w } else { 0 };
    let y0 = height - patch_h;
    let split_y = y0 + (patch_h / 2).max(1);

    let mut sum_top = [0.0_f64; 4];
    let mut sum_bot = [0.0_f64; 4];
    let mut cnt_top = 0.0_f64;
    let mut cnt_bot = 0.0_f64;

    for y in y0..height {
        let row_base = y.saturating_mul(rowstride);
        for x in x0..x0 + patch_w {
            let idx = row_base + x.saturating_mul(4);
            if idx + 4 > pixels.len() {
                continue;
            }
            let word = u32::from_ne_bytes([
                pixels[idx],
                pixels[idx + 1],
                pixels[idx + 2],
                pixels[idx + 3],
            ]);
            let a = f64::from((word >> 24) & 0xff) / 255.0;
            if a < 0.05 {
                continue;
            }
            // Cairo ARGB32 is premultiplied; un-premultiply safely.
            let r = (f64::from((word >> 16) & 0xff) / 255.0 / a).clamp(0.0, 1.0);
            let g = (f64::from((word >> 8) & 0xff) / 255.0 / a).clamp(0.0, 1.0);
            let b = (f64::from(word & 0xff) / 255.0 / a).clamp(0.0, 1.0);
            let target = if y < split_y {
                cnt_top += 1.0;
                &mut sum_top
            } else {
                cnt_bot += 1.0;
                &mut sum_bot
            };
            target[0] += r;
            target[1] += g;
            target[2] += b;
            target[3] += a;
        }
    }

    let avg = |s: [f64; 4], c: f64, fb: TailColorRgba| {
        if c > 0.0 {
            TailColorRgba {
                r: s[0] / c,
                g: s[1] / c,
                b: s[2] / c,
                a: (s[3] / c).clamp(0.85, 1.0),
            }
        } else {
            fb
        }
    };
    let fb = CornerTailGradient::fallback();
    let bottom = avg(sum_bot, cnt_bot, fb.bottom);
    let top = avg(sum_top, cnt_top, bottom);
    CornerTailGradient { top, bottom }
}

/// Start-point-latched swipe state preventing mid-drag hijacking from Photo Stacks
/// or active text-selection drags on selectable `gtk::Label` bubbles.
#[derive(Debug, Default)]
pub struct TimelineSwipeLatch {
    allowed: Option<bool>,
}

impl TimelineSwipeLatch {
    pub fn latch_start(
        &mut self,
        start_inside_photo_stack: bool,
        photo_stack_dragging: bool,
        active_text_selection: bool,
    ) -> bool {
        if let Some(existing) = self.allowed {
            return existing;
        }
        let ok = should_allow_latched_timeline_swipe(
            start_inside_photo_stack,
            photo_stack_dragging,
            active_text_selection,
        );
        self.allowed = Some(ok);
        ok
    }

    pub fn current(&self) -> Option<bool> {
        self.allowed
    }

    pub fn reset(&mut self) {
        self.allowed = None;
    }
}

/// Returns `true` when timeline left-swipe may start (outside Photo Stack and not selecting text).
pub const fn should_allow_latched_timeline_swipe(
    start_inside_photo_stack: bool,
    photo_stack_dragging: bool,
    active_text_selection: bool,
) -> bool {
    !start_inside_photo_stack && !photo_stack_dragging && !active_text_selection
}

/// Hover timestamp dwell delay (ms) and max bubble width cap when hover timestamp is shown.
pub const HOVER_TIMESTAMP_DWELL_MS: u64 = 80;
pub const HOVER_TIMESTAMP_MAX_BUBBLE_WIDTH_FRACTION: f64 = 0.90;
/// Horizontal timeline padding and minimum gap opposite a bubble.
pub const TIMELINE_H_PADDING: i32 = 16;
pub const OPPOSITE_BUBBLE_MIN_SPACER: i32 = 48;

/// Resting bubble width cap for a timeline viewport.
pub fn max_bubble_width(viewport_width: i32) -> i32 {
    (viewport_width - TIMELINE_H_PADDING * 2 - OPPOSITE_BUBBLE_MIN_SPACER - TAIL_WIDTH - 16)
        .max(180)
}

/// Narrower wrap width (in characters) applied while the hover timestamp shows.
/// Derived from the resting value so leaving the row restores it exactly.
pub fn hover_max_width_chars(resting_chars: i32) -> i32 {
    ((f64::from(resting_chars.max(1)) * HOVER_TIMESTAMP_MAX_BUBBLE_WIDTH_FRACTION).floor() as i32)
        .max(1)
}

/// Concentric 3-button toolbar pill metrics & semantic palette tokens (`#610` / `#614`).
pub const TOOLBAR_PILL_HEIGHT: i32 = 36;
pub const TOOLBAR_PILL_RADIUS: i32 = 18;
pub const TOOLBAR_SLOT_WIDTH: i32 = 36;
pub const COMPOSER_CAPSULE_CORNER_RADIUS_PX: i32 = 18;
pub const UNREAD_BADGE_RED_HEX: &str = "#d70015";
pub const SELF_ACCENT_LIGHT_HEX: &str = "#0070b8";
pub const SELF_ACCENT_DARK_HEX: &str = "#00e5ff";
pub const DARK_CANVAS_BG_HEX: &str = "#1e1e1e";
pub const CHANNEL_ACTIVE_LIGHT_BG_HEX: &str = "#aed3f4";
pub const CHANNEL_ACTIVE_DARK_BG_HEX: &str = "#246ba1";
pub const CHANNEL_ACTIVE_BACKDROP_LIGHT_BG_HEX: &str = "#a7b6c3";
pub const CHANNEL_ACTIVE_BACKDROP_DARK_BG_HEX: &str = "#1e3a4f";
pub const CHANNEL_ACTIVE_TEXT_LIGHT_HEX: &str = "#054d1f";
pub const CHANNEL_ACTIVE_TEXT_DARK_HEX: &str = "#7fffb8";
pub const EDIT_BANNER_LIGHT_BG_HEX: &str = "#efefef";
pub const EDIT_BANNER_DARK_BG_HEX: &str = "#333333";
pub const EDIT_BANNER_TITLE_LIGHT_HEX: &str = "#9a4b00";
pub const EDIT_BANNER_TITLE_DARK_HEX: &str = "#ff9f0a";
pub const HANGUP_ICON_LIGHT_HEX: &str = "#f32e31";
pub const HANGUP_ICON_DARK_HEX: &str = "#ff7272";

pub const fn toolbar_pill_order() -> [&'static str; 3] {
    ["deafen", "mute", "leave"]
}

/// Deterministic FNV-1a 64-bit hash for compact structural diff keys (zero external deps).
pub fn stable_text_hash(text: &str) -> u64 {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in text.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0100_0000_01b3);
    }
    hash
}

/// Structural identity of a rendered timeline message row.
/// Any change here triggers a full timeline reset so edits, deletes, or reorders render cleanly.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TimelineRowStructuralKey {
    pub id: u64,
    pub server_id: Option<String>,
    pub is_system: bool,
    pub is_local: bool,
    pub is_direct: bool,
    pub sender_identity: String,
    pub sender_display_name_hash: u64,
    pub body_hash: u64,
    pub attachment_ids: Vec<String>,
    pub timestamp_label: String,
    pub show_header: bool,
    pub show_time_separator: bool,
    pub reply_to_id: Option<String>,
    pub edited_at: Option<String>,
    pub deleted_at: Option<String>,
}

/// Leaf-patchable state of a rendered timeline message row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TimelineRenderKey {
    pub structural: TimelineRowStructuralKey,
    pub position: BubblePosition,
    pub shows_tail: bool,
    pub reactions_sig: String,
    pub delivery_caption: Option<String>,
    pub watermark_sig: String,
    pub show_inline_watermark_summary: bool,
    pub is_dm_read: bool,
    pub dm_receipt_sig: String,
}

/// Deterministic incremental update plan returned by [`plan_timeline_diff`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TimelineDiffOp {
    NoOp,
    Incremental {
        /// Existing indices whose bubble tail/group position changed (e.g. previous tail neighbor).
        updated_tail_indices: Vec<usize>,
        /// Existing indices whose reaction pill bar changed (patched in place without recreating Photo Stacks).
        updated_reaction_indices: Vec<usize>,
        /// Existing indices whose receipt/watermark/delivery footer changed.
        updated_receipt_indices: Vec<usize>,
        /// Start index (`..next.len()`) of newly appended rows.
        appended_start: usize,
    },
    Reset,
}

/// Plans the minimal DOM/widget update from `prev` to `next` timeline render keys.
///
/// Guarantees:
/// - Identical slices return [`TimelineDiffOp::NoOp`].
/// - Empty-to-non-empty, non-empty-to-empty, shrinks, or structural edits return [`TimelineDiffOp::Reset`].
/// - Single appends, tail-neighbor grouping updates, reaction toggles, and read-receipt/watermark
///   advances return [`TimelineDiffOp::Incremental`] so existing Photo Stack widgets remain alive.
pub fn plan_timeline_diff(
    prev: &[TimelineRenderKey],
    next: &[TimelineRenderKey],
) -> TimelineDiffOp {
    if prev == next {
        return TimelineDiffOp::NoOp;
    }
    if prev.is_empty() || next.is_empty() || next.len() < prev.len() {
        return TimelineDiffOp::Reset;
    }
    let mut updated_tail_indices = Vec::new();
    let mut updated_reaction_indices = Vec::new();
    let mut updated_receipt_indices = Vec::new();
    for (idx, (old_k, new_k)) in prev.iter().zip(next.iter()).enumerate() {
        if old_k.structural != new_k.structural {
            return TimelineDiffOp::Reset;
        }
        if old_k.position != new_k.position || old_k.shows_tail != new_k.shows_tail {
            updated_tail_indices.push(idx);
        }
        if old_k.reactions_sig != new_k.reactions_sig {
            updated_reaction_indices.push(idx);
        }
        if old_k.delivery_caption != new_k.delivery_caption
            || old_k.watermark_sig != new_k.watermark_sig
            || old_k.show_inline_watermark_summary != new_k.show_inline_watermark_summary
            || old_k.is_dm_read != new_k.is_dm_read
            || old_k.dm_receipt_sig != new_k.dm_receipt_sig
        {
            updated_receipt_indices.push(idx);
        }
    }
    TimelineDiffOp::Incremental {
        updated_tail_indices,
        updated_reaction_indices,
        updated_receipt_indices,
        appended_start: prev.len(),
    }
}

/// Structural properties of a channel row; changes require rebuilding the channel tree.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChannelRowStructuralKey {
    pub channel_id: String,
    pub name: String,
    pub depth: usize,
    pub max_users: Option<u32>,
    pub is_root: bool,
    pub is_active: bool,
    pub is_selected: bool,
    pub is_switching: bool,
    pub badges_sig: String,
    pub first_stream_sid: Option<String>,
    pub anim_on: bool,
}

/// Leaf-patchable properties of a channel row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ChannelRowLeafKey {
    pub unread_count: u64,
    pub mention_count: u64,
    pub live_count: usize,
    pub participant_count: usize,
    pub switch_progress_pct: u32,
}

/// Structural properties of a participant row; changes require rebuilding the channel tree.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParticipantRowStructuralKey {
    pub channel_id: String,
    pub identity: String,
    pub display_name: String,
    pub has_avatar: bool,
    pub can_move_anywhere: bool,
    pub is_self: bool,
}

/// Leaf-patchable properties of a participant row.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParticipantRowLeafKey {
    pub is_speaking: bool,
    pub is_muted: bool,
    pub is_deafened: bool,
    pub user_volume_pct: u32,
    pub user_muted: bool,
}

pub type ParticipantTreeEntryKey = (ParticipantRowStructuralKey, ParticipantRowLeafKey);
pub type ChannelTreeEntryKey = (
    ChannelRowStructuralKey,
    ChannelRowLeafKey,
    Vec<ParticipantTreeEntryKey>,
);

/// Combined channel-tree snapshot key for structural vs. leaf-only patch classification.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct ChannelTreeSnapshotKey {
    pub channels: Vec<ChannelTreeEntryKey>,
}

/// Deterministic channel-tree patch plan returned by [`plan_channel_tree_patch`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ChannelTreePatchOp {
    NoOp,
    PatchLeaves {
        channel_ids: Vec<String>,
        participants: Vec<(String, String)>,
    },
    StructuralRebuild,
}

/// Classifies whether a channel tree update can patch retained leaf widgets in place
/// or requires a structural rebuild.
pub fn plan_channel_tree_patch(
    prev: &ChannelTreeSnapshotKey,
    next: &ChannelTreeSnapshotKey,
) -> ChannelTreePatchOp {
    if prev == next {
        return ChannelTreePatchOp::NoOp;
    }
    if prev.channels.len() != next.channels.len() {
        return ChannelTreePatchOp::StructuralRebuild;
    }
    let mut channel_ids = Vec::new();
    let mut participants = Vec::new();
    for ((p_ch_s, p_ch_l, p_parts), (n_ch_s, n_ch_l, n_parts)) in
        prev.channels.iter().zip(next.channels.iter())
    {
        if p_ch_s != n_ch_s || p_parts.len() != n_parts.len() {
            return ChannelTreePatchOp::StructuralRebuild;
        }
        if p_ch_l != n_ch_l {
            channel_ids.push(n_ch_s.channel_id.clone());
        }
        for ((p_s, p_l), (n_s, n_l)) in p_parts.iter().zip(n_parts.iter()) {
            if p_s != n_s {
                return ChannelTreePatchOp::StructuralRebuild;
            }
            if p_l != n_l {
                participants.push((n_s.channel_id.clone(), n_s.identity.clone()));
            }
        }
    }
    if channel_ids.is_empty() && participants.is_empty() {
        ChannelTreePatchOp::NoOp
    } else {
        ChannelTreePatchOp::PatchLeaves {
            channel_ids,
            participants,
        }
    }
}

/// Bitmask of dirty UI subsystems for frame-coalesced main-loop updates.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub struct UiDirtyFlags(u8);

impl UiDirtyFlags {
    pub const NONE: Self = Self(0);
    pub const AUDIO_METER: Self = Self(1 << 0);
    pub const SPEAKING: Self = Self(1 << 1);
    pub const CHANNEL_TREE_LEAVES: Self = Self(1 << 2);
    pub const CHANNEL_TREE_STRUCTURAL: Self = Self(1 << 3);
    pub const MESSAGES: Self = Self(1 << 4);
    pub const PENDING_ATTACHMENTS: Self = Self(1 << 5);
    pub const DM_INBOX: Self = Self(1 << 6);
    pub const FULL: Self = Self(1 << 7);

    pub const fn is_empty(self) -> bool {
        self.0 == 0
    }

    pub const fn contains(self, other: Self) -> bool {
        (self.0 & other.0) == other.0
    }

    pub const fn union(self, other: Self) -> Self {
        Self(self.0 | other.0)
    }

    pub fn insert(&mut self, other: Self) {
        self.0 |= other.0;
    }

    /// Returns `true` when only meter and/or speaking leaf updates are pending.
    pub const fn is_leaf_voice_only(self) -> bool {
        let leaf_mask = Self::AUDIO_METER.0 | Self::SPEAKING.0;
        self.0 != 0 && (self.0 & !leaf_mask) == 0
    }

    /// Returns `true` when a full structural channel tree rebuild is needed.
    pub const fn needs_channel_tree_rebuild(self) -> bool {
        (self.0 & (Self::CHANNEL_TREE_STRUCTURAL.0 | Self::FULL.0)) != 0
    }

    /// Returns `true` when the message timeline must be diffed/patched.
    pub const fn needs_messages_patch(self) -> bool {
        (self.0 & (Self::MESSAGES.0 | Self::FULL.0)) != 0
    }
}

/// Coalesces bursty dirty-flag updates so at most one main-loop idle callback is queued.
#[derive(Debug, Default)]
pub struct UiCoalescer {
    dirty: UiDirtyFlags,
    scheduled: bool,
}

impl UiCoalescer {
    pub fn new() -> Self {
        Self::default()
    }

    /// Marks `flags` dirty. Returns `true` iff the caller must schedule a single
    /// main-loop flush callback (`glib::idle_add_local_once`).
    pub fn mark(&mut self, flags: UiDirtyFlags) -> bool {
        if flags.is_empty() {
            return false;
        }
        self.dirty.insert(flags);
        if self.scheduled {
            false
        } else {
            self.scheduled = true;
            true
        }
    }

    /// Drains pending dirty flags and resets the scheduled latch.
    pub fn take_pending(&mut self) -> UiDirtyFlags {
        let pending = self.dirty;
        self.dirty = UiDirtyFlags::NONE;
        self.scheduled = false;
        pending
    }

    pub fn pending(&self) -> UiDirtyFlags {
        self.dirty
    }

    pub fn is_scheduled(&self) -> bool {
        self.scheduled
    }
}

/// Maps fine-grained snapshot change booleans into minimal [`UiDirtyFlags`].
#[allow(clippy::too_many_arguments)]
pub fn classify_snapshot_delta_flags(
    meter_changed: bool,
    speaking_changed: bool,
    unread_or_badge_changed: bool,
    tree_structural_changed: bool,
    messages_changed: bool,
    pending_changed: bool,
    dm_changed: bool,
    chrome_changed: bool,
) -> UiDirtyFlags {
    let mut flags = UiDirtyFlags::NONE;
    if meter_changed {
        flags.insert(UiDirtyFlags::AUDIO_METER);
    }
    if speaking_changed {
        flags.insert(UiDirtyFlags::SPEAKING);
    }
    if unread_or_badge_changed {
        flags.insert(UiDirtyFlags::CHANNEL_TREE_LEAVES);
    }
    if tree_structural_changed {
        flags.insert(UiDirtyFlags::CHANNEL_TREE_STRUCTURAL);
    }
    if messages_changed {
        flags.insert(UiDirtyFlags::MESSAGES);
    }
    if pending_changed {
        flags.insert(UiDirtyFlags::PENDING_ATTACHMENTS);
    }
    if dm_changed {
        flags.insert(UiDirtyFlags::DM_INBOX);
    }
    if chrome_changed {
        flags.insert(UiDirtyFlags::FULL);
    }
    flags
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
            mention_identities: Vec::new(),
            mention_all: false,
            reply_to_id: None,
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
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
            mention_identities: Vec::new(),
            mention_all: false,
            reply_to_id: None,
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        }
    }

    #[test]
    fn grouped_bubble_positions_and_tail_suppression() {
        let mut dm_alice = msg(11, "maya", "dm-alice", "02:25", false);
        dm_alice.is_direct = true;
        dm_alice.direct_peer = Some("alice".to_string());
        let mut dm_bob = dm_alice.clone();
        dm_bob.id = 12;
        dm_bob.direct_peer = Some("bob".to_string());
        let mut local_same_id = msg(13, "maya", "local-flip", "02:25", true);
        local_same_id.is_direct = false;

        let msgs = vec![
            msg(1, "maya", "one", "01:52", false),
            msg(2, "maya", "two", "01:52", false),
            msg(3, "maya", "three", "01:53", false),
            msg(4, "maya", "four-within-15m", "02:06", false),
            msg(5, "maya", "five-at-15m-gap", "02:21", false),
            msg(6, "alex", "reply", "02:21", true),
            sys_msg(7, "Sam joined"),
            msg(8, "sam", "first", "02:21", false),
            msg(9, "sam", "second", "02:22", false),
            msg(10, "sam", "next-day", "Yesterday 23:55", false),
            msg(14, "sam", "after-midnight", "Today 00:02", false),
            dm_alice,
            dm_bob,
            local_same_id,
        ];
        let pos = classify_message_positions(&msgs);
        assert_eq!(
            pos,
            vec![
                BubblePosition::First,
                BubblePosition::Middle,
                BubblePosition::Middle,
                BubblePosition::Last,
                BubblePosition::Single,
                BubblePosition::Single,
                BubblePosition::Single,
                BubblePosition::First,
                BubblePosition::Last,
                BubblePosition::Single,
                BubblePosition::Single,
                BubblePosition::Single,
                BubblePosition::Single,
                BubblePosition::Single,
            ]
        );
        // Empty timestamp does not silently merge with a timestamped message.
        let ts_msg = msg(20, "maya", "has-ts", "01:52", false);
        let empty_ts_msg = msg(21, "maya", "no-ts", "", false);
        let empty_ts_msg_2 = msg(22, "maya", "no-ts-2", "", false);
        assert!(!is_same_bubble_group(Some(&ts_msg), &empty_ts_msg));
        assert!(!is_same_bubble_group(Some(&empty_ts_msg), &ts_msg));
        assert!(is_same_bubble_group(Some(&empty_ts_msg), &empty_ts_msg_2));
        assert!(BubblePosition::Single.shows_tail());
        assert!(BubblePosition::Last.shows_tail());
        assert!(!BubblePosition::First.shows_tail());
        assert!(!BubblePosition::Middle.shows_tail());
        assert!(BubblePosition::Last.shows_text_tail());
        assert!(!BubblePosition::Middle.shows_text_tail());
        assert!(BubblePosition::Last.shows_image_tail(true));
        assert!(!BubblePosition::Last.shows_image_tail(false));
        assert!(!BubblePosition::First.shows_image_tail(true));
    }

    #[test]
    fn sender_header_visibility_matrix_matches_context() {
        let incoming = msg(1, "maya", "hi", "10:00", false);
        let incoming_followup = msg(2, "maya", "still here", "10:14", false);
        let incoming_after_gap = msg(3, "maya", "later", "10:29", false);
        let outgoing = msg(4, "me", "yo", "10:29", true);
        let sys = sys_msg(5, "Joined");

        let mut dm_in = msg(6, "maya", "dm hi", "10:30", false);
        dm_in.is_direct = true;
        dm_in.direct_peer = Some("maya".to_string());
        let mut dm_out = msg(7, "me", "dm reply", "10:30", true);
        dm_out.is_direct = true;
        dm_out.direct_peer = Some("maya".to_string());

        // Channel view.
        assert!(should_render_sender_header_for_context(
            None, &incoming, false
        ));
        assert!(!should_render_sender_header_for_context(
            Some(&incoming),
            &incoming_followup,
            false
        ));
        assert!(should_render_sender_header_for_context(
            Some(&incoming_followup),
            &incoming_after_gap,
            false
        ));
        assert!(!should_render_sender_header_for_context(
            Some(&incoming_after_gap),
            &outgoing,
            false
        ));
        assert!(!should_render_sender_header_for_context(
            Some(&outgoing),
            &sys,
            false
        ));
        assert!(should_render_sender_header_for_context(
            Some(&sys),
            &dm_in,
            false
        ));
        assert!(should_render_sender_header_for_context(
            Some(&dm_in),
            &dm_out,
            false
        ));

        // Dedicated 1:1 DM view suppresses redundant self outgoing headers.
        assert!(should_render_sender_header_for_context(None, &dm_in, true));
        assert!(!should_render_sender_header_for_context(
            Some(&dm_in),
            &dm_out,
            true
        ));
        assert!(!should_render_sender_header_for_context(
            None, &dm_out, true
        ));
        assert!(!should_render_sender_header_for_context(None, &sys, true));
    }

    #[test]
    fn sticky_sender_header_calculator_handles_pin_pushup_handoff_and_guards() {
        assert_eq!(StickySenderHeaderCalculator::compute(&[], 6.0), None);

        // Above pin threshold (e.g., centered time separator already scrolled out above pill).
        let above = vec![StickySenderHeaderGroup {
            group_key: "grp-1".to_string(),
            group_min_y: 12.0,
            group_max_y: 140.0,
            header_height: 26.0,
        }];
        assert_eq!(StickySenderHeaderCalculator::compute(&above, 6.0), None);

        // Pinned flush at top_inset (`offset_y == 0.0`, no `-0.0`).
        let pinned = vec![StickySenderHeaderGroup {
            group_key: "grp-1".to_string(),
            group_min_y: 6.0,
            group_max_y: 140.0,
            header_height: 26.0,
        }];
        let state = StickySenderHeaderCalculator::compute(&pinned, 6.0).expect("pinned");
        assert_eq!(state.active_group_key, "grp-1");
        assert_eq!(state.offset_y, 0.0);
        assert!(state.offset_y.is_sign_positive());
        assert_eq!(StickySenderHeaderCalculator::rounded_offset_px(0.0), 0);
        assert_eq!(StickySenderHeaderCalculator::rounded_offset_px(-0.0), 0);

        // Push-up collision as trailing edge enters `(top_inset, top_inset + header_height)`.
        let pushing = vec![StickySenderHeaderGroup {
            group_key: "grp-1".to_string(),
            group_min_y: -120.0,
            group_max_y: 20.6,
            header_height: 26.0,
        }];
        let push_state = StickySenderHeaderCalculator::compute(&pushing, 6.0).expect("pushing");
        assert!((push_state.offset_y - (-11.4)).abs() < 1e-9);
        assert_eq!(
            StickySenderHeaderCalculator::rounded_offset_px(push_state.offset_y),
            -11
        );

        // Scrolled completely past top_inset.
        let past = vec![StickySenderHeaderGroup {
            group_key: "grp-1".to_string(),
            group_min_y: -120.0,
            group_max_y: 6.0,
            header_height: 26.0,
        }];
        assert_eq!(StickySenderHeaderCalculator::compute(&past, 6.0), None);

        // Transient overlap selects last eligible group in timeline order.
        let overlap = vec![
            StickySenderHeaderGroup {
                group_key: "grp-1".to_string(),
                group_min_y: -90.0,
                group_max_y: 30.0,
                header_height: 26.0,
            },
            StickySenderHeaderGroup {
                group_key: "grp-2".to_string(),
                group_min_y: 4.0,
                group_max_y: 180.0,
                header_height: 26.0,
            },
        ];
        assert_eq!(
            StickySenderHeaderCalculator::compute(&overlap, 6.0)
                .expect("overlap")
                .active_group_key,
            "grp-2"
        );

        // Guards for NaN, Infinity, zero/negative header height, and inverted span.
        let invalid = vec![
            StickySenderHeaderGroup {
                group_key: "nan".to_string(),
                group_min_y: f64::NAN,
                group_max_y: 100.0,
                header_height: 26.0,
            },
            StickySenderHeaderGroup {
                group_key: "inf".to_string(),
                group_min_y: -10.0,
                group_max_y: f64::INFINITY,
                header_height: 26.0,
            },
            StickySenderHeaderGroup {
                group_key: "zero-h".to_string(),
                group_min_y: -10.0,
                group_max_y: 100.0,
                header_height: 0.0,
            },
            StickySenderHeaderGroup {
                group_key: "inverted".to_string(),
                group_min_y: 10.0,
                group_max_y: 5.0,
                header_height: 26.0,
            },
        ];
        assert_eq!(StickySenderHeaderCalculator::compute(&invalid, 6.0), None);
        assert_eq!(
            StickySenderHeaderCalculator::compute(&pinned, f64::NAN),
            None
        );
        assert_eq!(StickySenderHeaderCalculator::rounded_offset_px(f64::NAN), 0);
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
        assert!(should_show_scroll_to_bottom(1000.0, 600.0, 200.0));
        assert!(!should_show_scroll_to_bottom(1000.0, 780.0, 200.0));
        assert!(should_show_scroll_to_bottom(1000.0, 648.0, 200.0));
        assert!(!should_show_scroll_to_bottom(1000.0, 649.0, 200.0));
        assert!(!should_show_scroll_to_bottom(f64::NAN, 0.0, 200.0));
        assert!(is_locked_to_bottom(1000.0, 776.0, 200.0));
        assert!(!is_locked_to_bottom(1000.0, 775.0, 200.0));
    }

    #[test]
    fn timeline_window_grows_with_appends_and_folds_on_request() {
        let ids: Vec<u64> = (0..120).collect();
        let mut window = TimelineWindow::default();
        assert_eq!(window.start_index(&ids[..30]), 0);
        window.reset();
        assert_eq!(window.start_index(&ids[..100]), 50);
        // Appends keep the first mounted row instead of sliding the window.
        assert_eq!(window.start_index(&ids), 50);
        assert_eq!(window.show_earlier(&ids), 0);
        assert_eq!(window.start_index(&ids), 0);
        assert_eq!(window.fold(&ids), 70);
        assert_eq!(window.start_index(&ids), 70);
        assert_eq!(window.fold(&ids), 0);
    }

    #[test]
    fn timeline_window_never_hides_history_that_arrives_after_live_messages() {
        let mut window = TimelineWindow::default();
        assert_eq!(window.start_index(&[900, 901]), 0);
        let merged: Vec<u64> = (0..60).chain([900, 901]).collect();
        assert_eq!(window.start_index(&merged), 12);
        assert_eq!(window.start_index(&[]), 0);
        assert_eq!(window.start_index(&merged), 12);
    }

    #[test]
    fn image_dimension_memory_is_bounded_and_evicts_least_recently_used() {
        let mut memory = ImageDimensionMemory::default();
        memory.remember("bad", 0, 10);
        assert_eq!(memory.get("bad"), None);
        for index in 0..REMEMBERED_IMAGE_DIMENSIONS_MAX {
            memory.remember(&format!("att-{index}"), 40, 30);
        }
        assert_eq!(memory.get("att-0"), Some((40, 30)));
        memory.remember("newest", 8, 6);
        assert_eq!(memory.get("att-0"), Some((40, 30)));
        assert_eq!(memory.get("att-1"), None);
        memory.clear();
        assert_eq!(memory.get("newest"), None);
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

    #[test]
    fn mention_ranking_phantom_prevention_and_dm_hiding() {
        let mut users = vec![
            MentionUserInfo {
                identity: "noah".to_string(),
                display_name: "Noah Chen".to_string(),
                alias: None,
                is_in_active_channel: false,
                is_online: false,
                is_recent_sender: true,
                is_ignored: false,
            },
            MentionUserInfo {
                identity: "sam".to_string(),
                display_name: "Sam Patel".to_string(),
                alias: None,
                is_in_active_channel: false,
                is_online: true,
                is_recent_sender: false,
                is_ignored: false,
            },
            MentionUserInfo {
                identity: "maya".to_string(),
                display_name: "Maya Lin".to_string(),
                alias: Some("Producer".to_string()),
                is_in_active_channel: true,
                is_online: true,
                is_recent_sender: false,
                is_ignored: false,
            },
            MentionUserInfo {
                identity: "you".to_string(),
                display_name: "Jordan".to_string(),
                alias: None,
                is_in_active_channel: true,
                is_online: true,
                is_recent_sender: false,
                is_ignored: false,
            },
        ];
        let ranked = rank_mention_candidates(&users, "", false, Some("you"), 6);
        let ids: Vec<&str> = ranked.iter().map(|c| c.identity.as_str()).collect();
        assert_eq!(ids, vec!["all", "maya", "sam", "noah"]);
        assert!(ranked[0].is_all);
        assert!(ranked[1].is_in_active_channel);

        // DM mode strictly hides @all.
        let dm_ranked = rank_mention_candidates(&users, "", true, Some("you"), 6);
        assert!(dm_ranked.iter().all(|c| !c.is_all && c.identity != "all"));

        // Alias match finds Maya.
        let alias_ranked = rank_mention_candidates(&users, "prod", false, Some("you"), 6);
        assert_eq!(alias_ranked.len(), 1);
        assert_eq!(alias_ranked[0].identity, "maya");

        // Ignored user flagged in picker and excluded from ranking if ignored.
        users.push(MentionUserInfo {
            identity: "bad".to_string(),
            display_name: "Muted".to_string(),
            alias: None,
            is_in_active_channel: true,
            is_online: true,
            is_recent_sender: false,
            is_ignored: true,
        });
        let picker = filter_dm_picker_users(&users, "mut", Some("you"));
        assert_eq!(picker.len(), 1);
        assert!(picker[0].is_ignored);

        // Phantom-mention prevention & DM mention_all coercion.
        let selected = vec!["maya".to_string(), "sam".to_string(), "maya".to_string()];
        let (ids_ch, all_ch) =
            extract_submitted_mentions("Hi @all and @maya!", &selected, true, false);
        assert_eq!(ids_ch, vec!["maya"]);
        assert!(all_ch);
        let (ids_dm, all_dm) =
            extract_submitted_mentions("Hi @all and @maya!", &selected, true, true);
        assert_eq!(ids_dm, vec!["maya"]);
        assert!(!all_dm);

        // Email address does not trigger phantom mention.
        let (ids_email, all_email) =
            extract_submitted_mentions("email maya@example.com", &selected, false, false);
        assert!(ids_email.is_empty());
        assert!(!all_email);
    }

    #[test]
    fn mention_autocomplete_keyboard_and_token_replacement() {
        let mut ac = MentionAutocompleteState::default();
        let users = vec![
            MentionUserInfo {
                identity: "maya".to_string(),
                display_name: "Maya Lin".to_string(),
                alias: None,
                is_in_active_channel: true,
                is_online: true,
                is_recent_sender: false,
                is_ignored: false,
            },
            MentionUserInfo {
                identity: "alex".to_string(),
                display_name: "Alex Rivera".to_string(),
                alias: None,
                is_in_active_channel: true,
                is_online: true,
                is_recent_sender: false,
                is_ignored: false,
            },
        ];
        ac.update_from_input("你好（@ma", "你好（@ma".len(), &users, false, Some("you"));
        assert!(ac.is_open());
        assert_eq!(ac.candidates().len(), 1);
        assert_eq!(ac.candidates()[0].identity, "maya");

        assert_eq!(
            decide_composer_mention_key("Up", false, true, 2),
            ComposerKeyAction::MoveSelectionUp
        );
        assert_eq!(
            decide_composer_mention_key("Down", false, true, 2),
            ComposerKeyAction::MoveSelectionDown
        );
        assert_eq!(
            decide_composer_mention_key("Tab", false, true, 2),
            ComposerKeyAction::AcceptCandidate
        );
        assert_eq!(
            decide_composer_mention_key("Return", false, true, 2),
            ComposerKeyAction::AcceptCandidate
        );
        assert_eq!(
            decide_composer_mention_key("Return", true, true, 2),
            ComposerKeyAction::InsertNewline
        );
        assert_eq!(
            decide_composer_mention_key("Escape", false, true, 2),
            ComposerKeyAction::DismissPopover
        );

        let (next_text, next_cursor) = ac.accept_selected("你好（@ma").expect("accept");
        assert_eq!(next_text, "你好（@maya ");
        assert_eq!(next_cursor, next_text.len());
        assert!(!ac.is_open());
        assert_eq!(ac.selected_identities(), &["maya".to_string()]);
    }

    #[test]
    fn dm_conversation_sorting_preview_and_wcag_tokens() {
        let mut convs = vec![
            DirectConversation {
                peer_identity: "zoe".to_string(),
                peer_display_name: None,
                peer_has_avatar: None,
                peer_avatar_etag: None,
                last_message_id: "1".to_string(),
                last_message_seq: 1,
                last_message_preview: "old".to_string(),
                last_message_sender_identity: "zoe".to_string(),
                last_message_at: "2026-12-26T09:00:00Z".to_string(),
                unread_count: 0,
            },
            DirectConversation {
                peer_identity: "bob".to_string(),
                peer_display_name: None,
                peer_has_avatar: None,
                peer_avatar_etag: None,
                last_message_id: "2".to_string(),
                last_message_seq: 2,
                last_message_preview: "tie".to_string(),
                last_message_sender_identity: "bob".to_string(),
                last_message_at: "2026-12-26T10:00:00Z".to_string(),
                unread_count: 1,
            },
            DirectConversation {
                peer_identity: "alice".to_string(),
                peer_display_name: None,
                peer_has_avatar: None,
                peer_avatar_etag: None,
                last_message_id: "3".to_string(),
                last_message_seq: 3,
                last_message_preview: "tie".to_string(),
                last_message_sender_identity: "alice".to_string(),
                last_message_at: "2026-12-26T10:00:00Z".to_string(),
                unread_count: 3,
            },
        ];
        sort_direct_conversations(&mut convs);
        let order: Vec<&str> = convs.iter().map(|c| c.peer_identity.as_str()).collect();
        assert_eq!(order, vec!["alice", "bob", "zoe"]);

        assert_eq!(
            format_dm_preview("", true, false, ReaderLocale::En),
            "[Image]"
        );
        assert_eq!(
            format_dm_preview("", true, true, ReaderLocale::ZhHans),
            "你：[图片]"
        );
        assert_eq!(
            format_dm_preview("Ready!", false, true, ReaderLocale::En),
            "You: Ready!"
        );
        assert_eq!(
            format_dm_relative_time("2026-12-26T10:00:00Z", 1_798_279_200_000 + 120_000),
            "2m"
        );
        assert_eq!(
            mention_badge_a11y_label(1, ReaderLocale::En),
            "1 unread mention"
        );
        assert_eq!(
            mention_badge_a11y_label(5, ReaderLocale::ZhHans),
            "5 条提及未读"
        );
        assert_eq!(
            dm_unread_a11y_label(1, ReaderLocale::En),
            "1 unread direct message"
        );
        assert_eq!(
            dm_unread_a11y_label(3, ReaderLocale::ZhHans),
            "3 条未读私信"
        );

        // WCAG AA verification for mention/DM benchmark colors.
        use crate::read_receipts::wcag_contrast_ratio_hex;
        assert!(wcag_contrast_ratio_hex("#FFFFFF", "#B45309").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#FFFFFF", "#D70015").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#92400E", "#FEF3C7").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#1D4ED8", "#DDEAF7").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#93C5FD", "#1F354D").unwrap() >= 4.5);
    }

    #[test]
    fn dm_unread_badge_css_uses_accessible_apple_red_and_single_digit_circle() {
        let views_src = include_str!("views.rs");
        let start = views_src
            .find(".mumbo-dm-unread-badge {")
            .expect(".mumbo-dm-unread-badge CSS rule must exist in views.rs");
        let rest = &views_src[start..];
        let end = rest
            .find('}')
            .expect(".mumbo-dm-unread-badge CSS rule must be closed");
        let rule = &rest[..=end];
        assert!(
            rule.contains("background-color: #d70015;"),
            "expected accessible Apple red #d70015 in DM unread badge rule, got:\n{rule}"
        );
        assert!(
            !rule.to_ascii_lowercase().contains("#1d4ed8"),
            "DM unread badge rule must not contain #1d4ed8, got:\n{rule}"
        );
        assert!(rule.contains("color: #ffffff;"));
        assert!(rule.contains("border-radius: 999px;"));
        assert!(rule.contains("min-width: 18px;"));
        assert!(rule.contains("min-height: 18px;"));
        assert!(rule.contains("padding: 0 5px;"));
        assert!(rule.contains("font-size: 10px;"));
        assert!(rule.contains("font-weight: 700;"));
        assert!(rule.contains("font-variant-numeric: tabular-nums;"));

        let single_start = views_src
            .find(".mumbo-dm-unread-badge-single {")
            .expect(".mumbo-dm-unread-badge-single CSS rule must exist in views.rs");
        let single_rest = &views_src[single_start..];
        let single_end = single_rest
            .find('}')
            .expect(".mumbo-dm-unread-badge-single CSS rule must be closed");
        let single_rule = &single_rest[..=single_end];
        assert!(
            single_rule.contains("padding: 0;"),
            "expected padding: 0; in single-digit modifier rule, got:\n{single_rule}"
        );
        assert!(
            single_start > start,
            ".mumbo-dm-unread-badge-single must follow .mumbo-dm-unread-badge for CSS cascade"
        );
        assert!(
            views_src
                .matches("add_css_class(\"mumbo-dm-unread-badge-single\")")
                .count()
                >= 2,
            "expected both dm_header_unread_badge and DM row badges to toggle single-digit modifier"
        );
        assert!(
            views_src.contains("remove_css_class(\"mumbo-dm-unread-badge-single\")"),
            "expected reused dm_header_unread_badge to remove single-digit modifier for >= 10"
        );
    }

    #[test]
    fn scroll_edge_fade_is_strictly_zero_at_edges_and_when_empty() {
        // Empty or non-scrollable containers always yield strictly 0.0.
        assert_eq!(
            compute_scroll_edge_fade(0.0, 0.0, 200.0, 400.0, SCROLL_EDGE_FADE_BAND_PX, true),
            ScrollEdgeFadeOpacities {
                start: 0.0,
                end: 0.0
            }
        );
        assert_eq!(
            compute_scroll_edge_fade(100.0, 0.0, 1000.0, 400.0, SCROLL_EDGE_FADE_BAND_PX, false),
            ScrollEdgeFadeOpacities {
                start: 0.0,
                end: 0.0
            }
        );
        assert_eq!(
            compute_scroll_edge_fade(f64::NAN, 0.0, 1000.0, 400.0, SCROLL_EDGE_FADE_BAND_PX, true),
            ScrollEdgeFadeOpacities {
                start: 0.0,
                end: 0.0
            }
        );

        // At exact top: start = 0.0, end = 1.0.
        let top = compute_scroll_edge_fade(0.0, 0.0, 1000.0, 400.0, SCROLL_EDGE_FADE_BAND_PX, true);
        assert_eq!(top.start, 0.0);
        assert!((top.end - 1.0).abs() < 1e-9);

        // At exact bottom: start = 1.0, end = 0.0.
        let bottom =
            compute_scroll_edge_fade(600.0, 0.0, 1000.0, 400.0, SCROLL_EDGE_FADE_BAND_PX, true);
        assert!((bottom.start - 1.0).abs() < 1e-9);
        assert_eq!(bottom.end, 0.0);

        // Mid-band smoothstep ramps monotonically in (0, 1).
        let mid =
            compute_scroll_edge_fade(12.0, 0.0, 1000.0, 400.0, SCROLL_EDGE_FADE_BAND_PX, true);
        assert!(mid.start > 0.0 && mid.start < 1.0);
        assert!((mid.start - 0.5).abs() < 1e-9);
        assert!((mid.end - 1.0).abs() < 1e-9);
    }

    #[test]
    fn proportional_quick_look_sizing_caps_at_100_percent_and_78_percent_monitor() {
        // Small image stays at 100% scale clamped to min 360x280.
        assert_eq!(
            compute_proportional_quick_look_size(Some(120), Some(90), 1920, 1080),
            (QUICK_LOOK_MIN_WIDTH, QUICK_LOOK_MIN_HEIGHT)
        );
        // Medium image fits 1:1 without upscaling.
        assert_eq!(
            compute_proportional_quick_look_size(Some(600), Some(400), 1920, 1080),
            (
                600 + QUICK_LOOK_STAGE_PAD_WIDTH,
                400 + QUICK_LOOK_CHROME_HEIGHT
            )
        );
        // Huge 4K image clamps within 78% of 1920x1080 monitor.
        let (w, h) = compute_proportional_quick_look_size(Some(3840), Some(2160), 1920, 1080);
        let max_w = (1920.0_f64 * QUICK_LOOK_MAX_SCREEN_FRACTION).floor() as i32;
        let max_h = (1080.0_f64 * QUICK_LOOK_MAX_SCREEN_FRACTION).floor() as i32;
        assert!(w >= QUICK_LOOK_MIN_WIDTH && w <= max_w);
        assert!(h >= QUICK_LOOK_MIN_HEIGHT && h <= max_h);

        // Unknown dimensions fall back safely within bounds.
        let (fw, fh) = compute_proportional_quick_look_size(None, None, 1280, 720);
        assert!(fw >= QUICK_LOOK_MIN_WIDTH && fw <= (1280.0 * 0.78_f64).floor() as i32);
        assert!(fh >= QUICK_LOOK_MIN_HEIGHT && fh <= (720.0 * 0.78_f64).floor() as i32);

        // Fitted thumbnail rect preserves aspect ratio centered inside container.
        let (rx, ry, rw, rh) = fitted_thumbnail_rect((100, 50, 200, 200), Some(400), Some(200));
        assert!((rw - 200.0).abs() < 1e-6);
        assert!((rh - 100.0).abs() < 1e-6);
        assert!((rx - 100.0).abs() < 1e-6);
        assert!((ry - 100.0).abs() < 1e-6);
    }

    #[test]
    fn photo_stack_wheel_accumulator_handles_horizontal_vertical_and_debounce() {
        let mut acc = PhotoStackWheelAccumulator::default();
        // Smooth sub-threshold trackpad delta accumulates until threshold.
        assert_eq!(acc.feed(0.3, 0.0, false, 100), None);
        assert_eq!(acc.feed(0.3, 0.0, false, 120), None);
        assert_eq!(acc.feed(0.3, 0.0, false, 140), Some(1));
        // Cooldown suppresses rapid momentum overskip.
        assert_eq!(acc.feed(1.0, 0.0, false, 200), None);
        // After cooldown, vertical wheel flips one card too.
        assert_eq!(acc.feed(0.0, -1.0, true, 400), Some(-1));
        // Direction reversal clears accumulator cleanly.
        assert_eq!(acc.feed(0.4, 0.0, false, 700), None);
        assert_eq!(acc.feed(-0.4, 0.0, false, 720), None);
        assert_eq!(acc.feed(-0.5, 0.0, false, 740), Some(-1));
    }

    #[test]
    fn sample_bottom_corner_gradient_picks_physical_side_and_falls_back() {
        // 4x4 ARGB32 little-endian image: left half red, right half blue.
        let mut pixels = vec![0u8; 4 * 4 * 4];
        for y in 0..4usize {
            for x in 0..4usize {
                let idx = (y * 4 + x) * 4;
                let (r, g, b): (u8, u8, u8) = if x < 2 { (255, 0, 0) } else { (0, 0, 255) };
                let word =
                    (255u32 << 24) | (u32::from(r) << 16) | (u32::from(g) << 8) | u32::from(b);
                pixels[idx..idx + 4].copy_from_slice(&word.to_ne_bytes());
            }
        }
        let right = sample_bottom_corner_gradient_argb32(&pixels, 4, 4, 16, true);
        assert!(right.top.b > 0.4 && right.bottom.b > 0.4);
        let left = sample_bottom_corner_gradient_argb32(&pixels, 4, 4, 16, false);
        assert!(left.top.r > 0.4 && left.bottom.r > 0.4);

        // Empty buffer yields calm neutral fallback.
        let empty = sample_bottom_corner_gradient_argb32(&[], 0, 0, 0, true);
        assert!(empty.top.r >= 0.0 && empty.bottom.a > 0.0);
    }

    #[test]
    fn swipe_latch_hover_dwell_and_palette_tokens_match_apple_610() {
        let mut latch = TimelineSwipeLatch::default();
        assert_eq!(latch.current(), None);
        assert!(!latch.latch_start(true, false, false));
        assert!(!latch.latch_start(false, false, false)); // stays latched for drag
        latch.reset();
        assert!(!latch.latch_start(false, true, false));
        latch.reset();
        assert!(!latch.latch_start(false, false, true));
        latch.reset();
        assert!(latch.latch_start(false, false, false));

        assert_eq!(HOVER_TIMESTAMP_DWELL_MS, 80);
        assert_eq!(max_bubble_width(1000), 897);
        assert_eq!(max_bubble_width(100), 180);
        assert_eq!(hover_max_width_chars(100), 90);
        assert_eq!(hover_max_width_chars(0), 1);
        assert_eq!(toolbar_pill_order(), ["deafen", "mute", "leave"]);
        assert_eq!(TOOLBAR_PILL_HEIGHT, 36);
        assert_eq!(TOOLBAR_PILL_RADIUS, 18);
        assert_eq!(TOOLBAR_SLOT_WIDTH, 36);

        use crate::read_receipts::wcag_contrast_ratio_hex;
        assert!(wcag_contrast_ratio_hex(SELF_ACCENT_LIGHT_HEX, "#FFFFFF").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex(SELF_ACCENT_DARK_HEX, "#1C1C1E").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex(UNREAD_BADGE_RED_HEX, "#FFFFFF").unwrap() >= 4.5);
    }

    #[test]
    fn focused_macos_benchmark_css_backdrop_tokens_and_wcag_aa() {
        use crate::read_receipts::wcag_contrast_ratio_hex;

        assert_eq!(COMPOSER_CAPSULE_CORNER_RADIUS_PX, 18);
        assert_eq!(OUTER_CORNER_RADIUS, 18);

        // WCAG AA text contrast (>= 4.5:1) across active, `:backdrop`, and semantic states.
        assert!(wcag_contrast_ratio_hex("#f5f5f7", DARK_CANVAS_BG_HEX).unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#a8a8ad", DARK_CANVAS_BG_HEX).unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex(SELF_ACCENT_DARK_HEX, DARK_CANVAS_BG_HEX).unwrap() >= 4.5);
        assert!(
            wcag_contrast_ratio_hex(CHANNEL_ACTIVE_TEXT_DARK_HEX, CHANNEL_ACTIVE_DARK_BG_HEX)
                .unwrap()
                >= 4.5
        );
        assert!(
            wcag_contrast_ratio_hex(
                CHANNEL_ACTIVE_TEXT_DARK_HEX,
                CHANNEL_ACTIVE_BACKDROP_DARK_BG_HEX
            )
            .unwrap()
                >= 4.5
        );
        assert!(
            wcag_contrast_ratio_hex(CHANNEL_ACTIVE_TEXT_LIGHT_HEX, CHANNEL_ACTIVE_LIGHT_BG_HEX)
                .unwrap()
                >= 4.5
        );
        assert!(
            wcag_contrast_ratio_hex(
                CHANNEL_ACTIVE_TEXT_LIGHT_HEX,
                CHANNEL_ACTIVE_BACKDROP_LIGHT_BG_HEX
            )
            .unwrap()
                >= 4.5
        );
        assert!(wcag_contrast_ratio_hex("#1c1c1e", CHANNEL_ACTIVE_LIGHT_BG_HEX).unwrap() >= 4.5);
        assert!(
            wcag_contrast_ratio_hex("#1c1c1e", CHANNEL_ACTIVE_BACKDROP_LIGHT_BG_HEX).unwrap()
                >= 4.5
        );
        assert!(wcag_contrast_ratio_hex("#f5f5f7", CHANNEL_ACTIVE_DARK_BG_HEX).unwrap() >= 4.5);
        assert!(
            wcag_contrast_ratio_hex("#f5f5f7", CHANNEL_ACTIVE_BACKDROP_DARK_BG_HEX).unwrap() >= 4.5
        );
        assert!(
            wcag_contrast_ratio_hex(EDIT_BANNER_TITLE_LIGHT_HEX, EDIT_BANNER_LIGHT_BG_HEX).unwrap()
                >= 4.5
        );
        assert!(
            wcag_contrast_ratio_hex(EDIT_BANNER_TITLE_DARK_HEX, EDIT_BANNER_DARK_BG_HEX).unwrap()
                >= 4.5
        );
        assert!(wcag_contrast_ratio_hex("#f5f5f7", "#494949").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#1c1c1e", "#f3f2f2").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#f5f5f7", "#3a3a3a").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#1c1c1e", "#fbfbfb").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#166534", "#eaf7ee").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#30d158", "#26362b").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#b91c1c", "#fce9eb").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#ff6975", "#3b2427").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#9a4b00", "#f0f0f0").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#ff9f0a", "#2e2f2f").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#0059b3", "#ddebf9").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#64b5ff", "#1d2e42").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#9a4b00", "#fcf0de").unwrap() >= 4.5);
        assert!(wcag_contrast_ratio_hex("#ff9f0a", "#3b2f1f").unwrap() >= 4.5);
        // Non-text UI icon contrast (>= 3.0:1) for icon-only red hangup inside toolbar pill.
        assert!(wcag_contrast_ratio_hex(HANGUP_ICON_LIGHT_HEX, "#f2f7ff").unwrap() >= 3.0);
        assert!(wcag_contrast_ratio_hex(HANGUP_ICON_DARK_HEX, "#4a4e54").unwrap() >= 3.0);

        let views_src = include_str!("views.rs");
        let live_src = include_str!("live_stage_view.rs");
        let stack_src = include_str!("photo_stack.rs");

        for selector in [
            ".mumbo-dark .mumbo-glass-card:backdrop",
            ".mumbo-light .mumbo-glass-card:backdrop",
            ".mumbo-dark .mumbo-fav-row:backdrop",
            ".mumbo-light .mumbo-fav-row:backdrop",
            ".mumbo-dark .mumbo-channel-row-active:backdrop",
            ".mumbo-light .mumbo-channel-row-active:backdrop",
            ".mumbo-dark .mumbo-search-capsule:backdrop",
            ".mumbo-light .mumbo-search-capsule:backdrop",
            ".mumbo-dark .mumbo-audio-pill:backdrop",
            ".mumbo-light .mumbo-audio-pill:backdrop",
            ".mumbo-leave-icon-btn:backdrop",
            ".mumbo-dark .mumbo-sidebar:backdrop",
            ".mumbo-light .mumbo-sidebar:backdrop",
            ".mumbo-dark .mumbo-sender-pill:backdrop",
            ".mumbo-light .mumbo-sender-pill:backdrop",
            ".mumbo-dark .mumbo-scroll-bottom-btn:backdrop",
            ".mumbo-light .mumbo-scroll-bottom-btn:backdrop",
            ".mumbo-dark .mumbo-composer-capsule:backdrop",
            ".mumbo-light .mumbo-composer-capsule:backdrop",
            ".mumbo-dark .mumbo-composer-capsule:focus-within:backdrop",
            ".mumbo-dark .mumbo-composer-icon-btn:backdrop",
            ".mumbo-light .mumbo-composer-icon-btn:backdrop",
            ".mumbo-composer-send-btn:backdrop",
            ".mumbo-dark .mumbo-mixer-sidebar-row-selected:backdrop",
            ".mumbo-light .mumbo-mixer-sidebar-row-selected:backdrop",
            ".mumbo-dark .mumbo-mention-popover:backdrop",
            ".mumbo-light .mumbo-mention-popover:backdrop",
        ] {
            assert!(
                views_src.contains(selector),
                "missing selector {selector} in views.rs"
            );
        }

        // Key `#942` token alignments in views.rs.
        for expected in [
            "background-color: #1e1e1e;",
            "background-color: #246ba1;",
            "background-color: #1e3a4f;",
            "background-color: #aed3f4;",
            "background-color: #a7b6c3;",
            "color: #7fffb8;",
            "color: #054d1f;",
            "color: #f32e31;",
            "color: #ff7272;",
            "background-color: rgba(0, 0, 0, 0.42);",
            "background-color: rgba(0, 0, 0, 0.44);",
            "background-color: rgba(58, 58, 58, 0.74);",
            "background-color: rgba(251, 251, 251, 0.80);",
            "min-width: 36px;",
            "min-height: 36px;",
            "background-color: #efefef;",
            "background-color: #333333;",
            "border-left-color: #eb9641;",
            "border-left-color: #ec9a46;",
            "color: #9a4b00;",
            "state.handle_window_focus_lost();",
            "plus_menu_box.add_css_class(\"mumbo-liquid-glass-popover\");",
            "sync_static_glass_surfaces(&ctx_focus, animations_enabled());",
        ] {
            assert!(
                views_src.contains(expected),
                "missing expected token/invariant {expected:?} in views.rs"
            );
        }

        // Dark neutral static chrome uses zero outer drop shadow (inset specular only).
        for rule_head in [
            ".mumbo-dark .mumbo-glass-card {",
            ".mumbo-dark .mumbo-audio-pill {",
            ".mumbo-dark .mumbo-composer-capsule {",
            ".mumbo-dark .mumbo-mention-popover {",
            ".mumbo-dark .mumbo-scroll-bottom-btn {",
        ] {
            let start = views_src.find(rule_head).unwrap();
            let end = views_src[start..].find('}').unwrap();
            let rule = &views_src[start..=start + end];
            assert!(
                rule.contains("box-shadow: inset 0 0.75px 0"),
                "expected inset 0.75px specular rim in {rule_head}, got:\n{rule}"
            );
            assert!(
                !rule.contains("), 0 "),
                "unexpected outer drop shadow on dark neutral chrome {rule_head}:\n{rule}"
            );
        }

        for selector in [
            ".mumbo-dark .mumbo-live-shelf:backdrop",
            ".mumbo-light .mumbo-live-shelf:backdrop",
            ".mumbo-dark .mumbo-live-card:backdrop",
            ".mumbo-light .mumbo-live-card:backdrop",
            ".mumbo-live-stage-frame:backdrop",
            ".mumbo-live-overlay-pill:backdrop",
            ".mumbo-live-stats-hud:backdrop",
            ".mumbo-dark .mumbo-golive-segmented:backdrop",
            ".mumbo-light .mumbo-golive-segmented:backdrop",
            ".mumbo-dark .mumbo-golive-card:backdrop",
            ".mumbo-light .mumbo-golive-card:backdrop",
            ".mumbo-light .mumbo-golive-e2ee-ok",
            ".mumbo-light .mumbo-golive-error",
            ".mumbo-light .mumbo-golive-orange-note",
            ".mumbo-light .mumbo-split-badge",
            ".mumbo-light .mumbo-split-badge-error",
            "sync_go_live_appearance(&window, parent);",
        ] {
            assert!(
                live_src.contains(selector),
                "missing selector {selector} in live_stage_view.rs"
            );
        }

        // Photo Stack stays strictly pure CSS with zero `gsk::BlurNode` in executable code.
        let stack_code: String = stack_src
            .lines()
            .filter(|l| !l.trim_start().starts_with("//"))
            .collect::<Vec<_>>()
            .join("\n");
        assert!(!stack_code.contains("gsk::BlurNode"));
        assert!(!stack_code.contains("BlurNode::new"));

        let extract_css_slice = |src: &str, marker: &str| -> String {
            let start = src
                .find(marker)
                .unwrap_or_else(|| panic!("missing {marker}"));
            let rest = &src[start..];
            let body_start = rest.find("r#\"").expect("raw string start") + 3;
            let body = &rest[body_start..];
            let body_end = body.find("\"#;").expect("raw string end");
            // Strip CSS block comments so explanatory comments do not trip API checks.
            let mut out = String::with_capacity(body_end);
            let mut rem = &body[..body_end];
            while let Some(cs) = rem.find("/*") {
                out.push_str(&rem[..cs]);
                if let Some(ce) = rem[cs + 2..].find("*/") {
                    rem = &rem[cs + 2 + ce + 2..];
                } else {
                    rem = "";
                }
            }
            out.push_str(rem);
            out
        };
        let views_css = extract_css_slice(views_src, "const NEOMUMBLE_CSS: &str =");
        let live_css = extract_css_slice(live_src, "pub(crate) const LIVE_STAGE_CSS: &str =");
        for forbidden in [
            "GskGLShader",
            "GLShaderNode",
            "backdrop-filter",
            "wgpu",
            "tiny-skia",
            "femtovg",
        ] {
            assert!(
                !views_css.contains(forbidden),
                "forbidden token {forbidden} found in NEOMUMBLE_CSS"
            );
            assert!(
                !live_css.contains(forbidden),
                "forbidden token {forbidden} found in LIVE_STAGE_CSS"
            );
            assert!(
                !stack_code.contains(forbidden),
                "forbidden token {forbidden} found in photo_stack.rs"
            );
        }
    }

    #[test]
    fn gallery_stage_origin_places_the_fitted_image_on_the_thumbnail() {
        let geometry = GalleryStageGeometry {
            parent_size: (1100, 820),
            window_size: (848, 610),
            stage_rect: (0, 56, 848, 500),
        };
        let thumb = (300.0, 200.0, 200.0, 125.0);
        let (x, y, w, h) =
            gallery_stage_origin_rect(thumb, Some((800, 500)), geometry).expect("origin");
        // 800×500 image fits the stage at 100%, so the stage scales by 200 / 800.
        assert_eq!((w, h), (212, 125));
        // Thumbnail center (400, 262.5) minus window offset (126, 105) and stage y 56.
        assert_eq!(x + w / 2, 274);
        assert!((f64::from(y) + f64::from(h) * 0.5 - 101.5).abs() <= 1.0);
        assert!(gallery_stage_origin_rect((0.0, 0.0, 0.0, 9.0), Some((8, 5)), geometry).is_none());
    }

    #[test]
    fn quick_look_uses_logical_pixels_on_hidpi_displays() {
        assert_eq!(logical_image_dimension(1600, 2), 800);
        assert_eq!(logical_image_dimension(1601, 2), 801);
        assert_eq!(logical_image_dimension(1600, 0), 1600);
    }

    #[test]
    fn typing_composer_emitter_transitions_and_no_duplicate_stops() {
        let mut emitter = TypingComposerEmitter::new();
        let ch = TypingTarget::Channel("root".to_string());
        let dm = TypingTarget::Direct("bob".to_string());

        // Empty input emits nothing.
        assert!(emitter
            .on_text_changed(Some(ch.clone()), false, 0)
            .is_empty());
        assert!(emitter.next_tick_delay_ms(0).is_none());

        // First non-empty edit emits immediate true.
        let c1 = emitter.on_text_changed(Some(ch.clone()), true, 1_000);
        assert_eq!(
            c1,
            vec![TypingEmitCommand {
                target: ch.clone(),
                is_typing: true
            }]
        );
        // Heartbeat due at 3.0s, idle due at 4.0s.
        assert_eq!(emitter.next_tick_delay_ms(1_000), Some(3_000));

        // Typing again before 3.0s refreshes idle timer without re-emitting.
        assert!(emitter
            .on_text_changed(Some(ch.clone()), true, 2_500)
            .is_empty());
        assert_eq!(emitter.next_tick_delay_ms(2_500), Some(1_500));

        // At 4_000 (3.0s after last_sent), heartbeat fires true.
        assert_eq!(
            emitter.on_tick(4_000),
            vec![TypingEmitCommand {
                target: ch.clone(),
                is_typing: true
            }]
        );
        assert_eq!(emitter.next_tick_delay_ms(4_000), Some(2_500));

        // At 6_500 (4.0s after last_edit=2_500), idle fires false once.
        assert_eq!(
            emitter.on_tick(6_500),
            vec![TypingEmitCommand {
                target: ch.clone(),
                is_typing: false
            }]
        );
        assert!(emitter.on_tick(10_000).is_empty());
        assert!(emitter.on_blur().is_empty());
        assert!(emitter.on_submit().is_empty());

        // Clearing to empty emits immediate false once.
        assert_eq!(
            emitter
                .on_text_changed(Some(ch.clone()), true, 10_000)
                .len(),
            1
        );
        assert_eq!(
            emitter.on_text_changed(Some(ch.clone()), false, 10_200),
            vec![TypingEmitCommand {
                target: ch.clone(),
                is_typing: false
            }]
        );
        assert!(emitter
            .on_text_changed(Some(ch.clone()), false, 10_300)
            .is_empty());

        // Switching channel -> DM emits stop for old channel.
        assert_eq!(
            emitter
                .on_text_changed(Some(ch.clone()), true, 11_000)
                .len(),
            1
        );
        assert_eq!(
            emitter.on_target_switch(Some(dm.clone())),
            vec![TypingEmitCommand {
                target: ch,
                is_typing: false
            }]
        );
        assert!(emitter.on_target_switch(Some(dm.clone())).is_empty());

        // Submit and blur emit stop once each; Debug redacts DM targets.
        let dm_start = emitter.on_text_changed(Some(dm.clone()), true, 12_000);
        assert!(!format!("{dm_start:?}").contains("bob"));
        assert_eq!(
            emitter.on_submit(),
            vec![TypingEmitCommand {
                target: dm.clone(),
                is_typing: false
            }]
        );
        assert!(emitter.on_submit().is_empty());

        assert_eq!(
            emitter
                .on_text_changed(Some(dm.clone()), true, 13_000)
                .len(),
            1
        );
        assert_eq!(
            emitter.on_blur(),
            vec![TypingEmitCommand {
                target: dm,
                is_typing: false
            }]
        );
        assert!(emitter.on_blur().is_empty());
    }

    #[test]
    fn localized_typing_summary_matches_en_and_zh_hans_conventions() {
        let make = |id: &str, name: &str| mumbo_core::TypingUpdatedPayload {
            scope: "channel".to_string(),
            identity: id.to_string(),
            channel_id: Some("root".to_string()),
            peer_identity: None,
            is_typing: true,
            expires_at: None,
            updated_at: "2026-12-26T09:00:00Z".to_string(),
            display_name: Some(name.to_string()),
            has_avatar: Some(false),
            avatar_etag: None,
        };
        let one = [make("alice", "Alice")];
        let two = [make("alice", "Alice"), make("bob", "Bob")];
        let four = [
            make("alice", "Alice"),
            make("bob", "Bob"),
            make("carol", "Carol"),
            make("dave", "Dave"),
        ];

        assert_eq!(
            format_typing_summary_localized(&[], 2, ReaderLocale::En),
            None
        );
        assert_eq!(
            format_typing_summary_localized(&one, 2, ReaderLocale::En).as_deref(),
            Some("Alice is typing…")
        );
        assert_eq!(
            format_typing_summary_localized(&two, 2, ReaderLocale::En).as_deref(),
            Some("Alice and Bob are typing…")
        );
        assert_eq!(
            format_typing_summary_localized(&four, 2, ReaderLocale::En).as_deref(),
            Some("Alice, Bob, and 2 more are typing…")
        );

        assert_eq!(
            format_typing_summary_localized(&one, 2, ReaderLocale::ZhHans).as_deref(),
            Some("Alice 正在输入…")
        );
        assert_eq!(
            format_typing_summary_localized(&two, 2, ReaderLocale::ZhHans).as_deref(),
            Some("Alice、Bob 正在输入…")
        );
        assert_eq!(
            format_typing_summary_localized(&four, 2, ReaderLocale::ZhHans).as_deref(),
            Some("Alice、Bob 等 4 人正在输入…")
        );

        assert_eq!(TYPING_MINI_AVATAR_SIZE, 18);
        assert_eq!(TYPING_MINI_AVATAR_OVERLAP, -4);
        assert_eq!(TYPING_MAX_VISIBLE_MINI_AVATARS, 3);

        // Clamped expiry delays match TypingTracker's [2s, 10s] bounds.
        let now_ms = parse_rfc3339_millis("2026-12-26T09:00:00Z").unwrap();
        assert_eq!(next_typing_expiry_delay_ms(&[], now_ms), None);
        let mut short_ttl = make("alice", "Alice");
        short_ttl.expires_at = Some("2026-12-26T09:00:00.500Z".to_string());
        assert_eq!(
            next_typing_expiry_delay_ms(&[short_ttl], now_ms),
            Some(2_000)
        );
        let mut long_ttl = make("bob", "Bob");
        long_ttl.expires_at = Some("2026-12-26T09:01:00Z".to_string());
        assert_eq!(
            next_typing_expiry_delay_ms(&[long_ttl], now_ms),
            Some(10_000)
        );
        let mut past_ttl = make("carol", "Carol");
        past_ttl.expires_at = Some("2026-12-26T08:59:59Z".to_string());
        assert_eq!(next_typing_expiry_delay_ms(&[past_ttl], now_ms), Some(50));
    }

    fn render_key(id: u64, body: &str, pos: BubblePosition, wm: &str) -> TimelineRenderKey {
        TimelineRenderKey {
            structural: TimelineRowStructuralKey {
                id,
                server_id: Some(format!("srv-{id}")),
                is_system: false,
                is_local: true,
                is_direct: false,
                sender_identity: "me".to_string(),
                sender_display_name_hash: stable_text_hash("Me"),
                body_hash: stable_text_hash(body),
                attachment_ids: Vec::new(),
                timestamp_label: "10:00".to_string(),
                show_header: false,
                show_time_separator: false,
                reply_to_id: None,
                edited_at: None,
                deleted_at: None,
            },
            position: pos,
            shows_tail: pos.shows_tail(),
            reactions_sig: String::new(),
            delivery_caption: None,
            watermark_sig: wm.to_string(),
            show_inline_watermark_summary: !wm.is_empty(),
            is_dm_read: false,
            dm_receipt_sig: String::new(),
        }
    }

    #[test]
    fn plan_timeline_diff_handles_noop_append_receipt_and_reset() {
        let a = render_key(1, "hello", BubblePosition::Single, "");
        let b = render_key(2, "world", BubblePosition::Last, "alice");
        assert_eq!(plan_timeline_diff(&[], &[]), TimelineDiffOp::NoOp);
        assert_eq!(
            plan_timeline_diff(&[], std::slice::from_ref(&a)),
            TimelineDiffOp::Reset
        );
        assert_eq!(
            plan_timeline_diff(std::slice::from_ref(&a), &[]),
            TimelineDiffOp::Reset
        );
        assert_eq!(
            plan_timeline_diff(std::slice::from_ref(&a), std::slice::from_ref(&a)),
            TimelineDiffOp::NoOp
        );

        // Append updates previous tail neighbor position and appends only index 1.
        let a_top = render_key(1, "hello", BubblePosition::First, "");
        assert_eq!(
            plan_timeline_diff(std::slice::from_ref(&a), &[a_top.clone(), b.clone()]),
            TimelineDiffOp::Incremental {
                updated_tail_indices: vec![0],
                updated_reaction_indices: vec![],
                updated_receipt_indices: vec![],
                appended_start: 1,
            }
        );

        // Read-receipt watermark advance patches strictly receipt index without rebuilding rows.
        let mut b_read = b.clone();
        b_read.watermark_sig = "alice,bob".to_string();
        assert_eq!(
            plan_timeline_diff(&[a_top.clone(), b.clone()], &[a_top.clone(), b_read]),
            TimelineDiffOp::Incremental {
                updated_tail_indices: vec![],
                updated_reaction_indices: vec![],
                updated_receipt_indices: vec![1],
                appended_start: 2,
            }
        );

        // Editing body text or shrinking timeline triggers Reset.
        let a_edited = render_key(1, "hello edited", BubblePosition::Single, "");
        assert_eq!(
            plan_timeline_diff(std::slice::from_ref(&a), &[a_edited]),
            TimelineDiffOp::Reset
        );
        assert_eq!(
            plan_timeline_diff(&[a_top, b], std::slice::from_ref(&a)),
            TimelineDiffOp::Reset
        );
    }

    #[test]
    fn plan_channel_tree_patch_distinguishes_leaf_from_structural() {
        let base = ChannelTreeSnapshotKey {
            channels: vec![(
                ChannelRowStructuralKey {
                    channel_id: "ch1".to_string(),
                    name: "General".to_string(),
                    depth: 0,
                    max_users: Some(10),
                    is_root: true,
                    is_active: true,
                    is_selected: true,
                    is_switching: false,
                    badges_sig: String::new(),
                    first_stream_sid: None,
                    anim_on: true,
                },
                ChannelRowLeafKey {
                    unread_count: 0,
                    mention_count: 0,
                    live_count: 0,
                    participant_count: 1,
                    switch_progress_pct: 0,
                },
                vec![(
                    ParticipantRowStructuralKey {
                        channel_id: "ch1".to_string(),
                        identity: "alice".to_string(),
                        display_name: "Alice".to_string(),
                        has_avatar: true,
                        can_move_anywhere: false,
                        is_self: true,
                    },
                    ParticipantRowLeafKey {
                        is_speaking: false,
                        is_muted: false,
                        is_deafened: false,
                        user_volume_pct: 100,
                        user_muted: false,
                    },
                )],
            )],
        };
        assert_eq!(
            plan_channel_tree_patch(&base, &base),
            ChannelTreePatchOp::NoOp
        );

        // Speaking & unread change -> PatchLeaves only.
        let mut leaf = base.clone();
        leaf.channels[0].1.unread_count = 3;
        leaf.channels[0].2[0].1.is_speaking = true;
        assert_eq!(
            plan_channel_tree_patch(&base, &leaf),
            ChannelTreePatchOp::PatchLeaves {
                channel_ids: vec!["ch1".to_string()],
                participants: vec![("ch1".to_string(), "alice".to_string())],
            }
        );

        // Participant membership change -> StructuralRebuild.
        let mut added = base.clone();
        added.channels[0].2.push((
            ParticipantRowStructuralKey {
                channel_id: "ch1".to_string(),
                identity: "bob".to_string(),
                display_name: "Bob".to_string(),
                has_avatar: false,
                can_move_anywhere: false,
                is_self: false,
            },
            ParticipantRowLeafKey {
                is_speaking: false,
                is_muted: false,
                is_deafened: false,
                user_volume_pct: 100,
                user_muted: false,
            },
        ));
        assert_eq!(
            plan_channel_tree_patch(&base, &added),
            ChannelTreePatchOp::StructuralRebuild
        );

        // Channel rename -> StructuralRebuild.
        let mut renamed = base.clone();
        renamed.channels[0].0.name = "Lounge".to_string();
        assert_eq!(
            plan_channel_tree_patch(&base, &renamed),
            ChannelTreePatchOp::StructuralRebuild
        );
    }

    #[test]
    fn ui_coalescer_coalesces_bursty_marks_and_separates_voice_leaves() {
        let mut c = UiCoalescer::new();
        assert!(!c.mark(UiDirtyFlags::NONE));
        assert!(!c.is_scheduled());
        assert!(c.mark(UiDirtyFlags::AUDIO_METER));
        assert!(c.is_scheduled());
        // Subsequent marks before flush coalesce onto the same scheduled callback.
        assert!(!c.mark(UiDirtyFlags::SPEAKING));
        assert!(c.pending().is_leaf_voice_only());
        assert!(!c.pending().needs_channel_tree_rebuild());
        assert!(!c.pending().needs_messages_patch());

        let drained = c.take_pending();
        assert!(drained.contains(UiDirtyFlags::AUDIO_METER));
        assert!(drained.contains(UiDirtyFlags::SPEAKING));
        assert!(!c.is_scheduled());
        assert!(c.pending().is_empty());

        let msg_flags =
            classify_snapshot_delta_flags(false, false, false, false, true, false, false, false);
        assert!(msg_flags.needs_messages_patch());
        assert!(!msg_flags.needs_channel_tree_rebuild());
        assert!(!msg_flags.is_leaf_voice_only());
    }

    #[test]
    fn quick_look_bounds_registry_owner_scoped_unregister_survives_channel_switch() {
        let reg = QuickLookBoundsRegistry::new_shared();
        let old_owner = reg.borrow_mut().allocate_owner_id();
        let new_owner = reg.borrow_mut().allocate_owner_id();

        reg.borrow_mut().set_primary_resolver(
            "att-1",
            old_owner,
            false,
            Rc::new(|| ResolvedBounds::Rect((10, 20, 100, 80))),
        );
        reg.borrow_mut()
            .set_cached_bounds("att-1", (1, 2, 30, 40), false);

        // New channel widget mounts before old channel widget is destroyed.
        reg.borrow_mut().set_primary_resolver(
            "att-1",
            new_owner,
            true,
            Rc::new(|| ResolvedBounds::Rect((200, 120, 160, 160))),
        );
        assert_eq!(reg.borrow().owner_count_for("att-1"), (2, 0));

        // Most recently registered owner wins.
        assert_eq!(
            resolve_quick_look_bounds(&reg, "att-1"),
            Some(ThumbnailBoundsEntry {
                rect: (200, 120, 160, 160),
                fills_bounds: true,
            })
        );

        // Old owner tears down; new owner MUST remain intact.
        reg.borrow_mut().unregister_owner(old_owner);
        assert_eq!(reg.borrow().owner_count_for("att-1"), (1, 0));
        assert_eq!(
            resolve_quick_look_bounds(&reg, "att-1"),
            Some(ThumbnailBoundsEntry {
                rect: (200, 120, 160, 160),
                fills_bounds: true,
            })
        );

        // Removing the last primary owner clears the attachment's cached bounds too.
        reg.borrow_mut().unregister_owner(new_owner);
        assert_eq!(reg.borrow().owner_count_for("att-1"), (0, 0));
        assert_eq!(resolve_quick_look_bounds(&reg, "att-1"), None);
    }

    #[test]
    fn quick_look_bounds_registry_distinguishes_offscreen_and_detached_with_fallback() {
        let reg = QuickLookBoundsRegistry::new_shared();
        let owner_primary = reg.borrow_mut().allocate_owner_id();
        let owner_stack = reg.borrow_mut().allocate_owner_id();

        reg.borrow_mut()
            .set_cached_bounds("att-2", (5, 5, 50, 50), false);
        reg.borrow_mut().set_primary_resolver(
            "att-2",
            owner_primary,
            false,
            Rc::new(|| ResolvedBounds::OffScreen),
        );
        // Live off-screen primary must suppress stale cached bounds.
        assert_eq!(resolve_quick_look_bounds(&reg, "att-2"), None);

        // Stack fallback still resolves if active.
        reg.borrow_mut().set_fallback_resolver(
            "att-2",
            owner_stack,
            true,
            Rc::new(|| ResolvedBounds::Rect((40, 60, 180, 180))),
        );
        assert_eq!(
            resolve_quick_look_bounds(&reg, "att-2"),
            Some(ThumbnailBoundsEntry {
                rect: (40, 60, 180, 180),
                fills_bounds: true,
            })
        );

        // Detached primary falls back to cached bounds once no fallback is active.
        reg.borrow_mut().unregister_owner(owner_stack);
        reg.borrow_mut().set_primary_resolver(
            "att-2",
            owner_primary,
            false,
            Rc::new(|| ResolvedBounds::Detached),
        );
        assert_eq!(
            resolve_quick_look_bounds(&reg, "att-2"),
            Some(ThumbnailBoundsEntry {
                rect: (5, 5, 50, 50),
                fills_bounds: false,
            })
        );
    }

    #[test]
    fn clip_rect_and_transition_source_rect_handle_cover_vs_contain() {
        // Partial clip against scrolled viewport top edge.
        assert_eq!(
            clip_rect_to_viewport((50, 40, 120, 100), (0, 80, 400, 300)),
            Some((50, 80, 120, 60))
        );
        // Completely scrolled off-screen.
        assert_eq!(
            clip_rect_to_viewport((50, 0, 120, 60), (0, 80, 400, 300)),
            None
        );
        // Non-positive dimensions.
        assert_eq!(
            clip_rect_to_viewport((10, 10, 0, 50), (0, 0, 400, 300)),
            None
        );

        // Aspect-fill (`Cover`) keeps exact card/tile bounds.
        assert_eq!(
            transition_source_rect(
                ThumbnailBoundsEntry {
                    rect: (100, 50, 200, 200),
                    fills_bounds: true,
                },
                Some(400),
                Some(200),
            ),
            (100, 50, 200, 200)
        );
        // Aspect-fit (`Contain`) shrinks to fitted content rect centered in container.
        assert_eq!(
            transition_source_rect(
                ThumbnailBoundsEntry {
                    rect: (100, 50, 200, 200),
                    fills_bounds: false,
                },
                Some(400),
                Some(200),
            ),
            (100, 100, 200, 100)
        );
    }

    #[test]
    fn round_to_centi_rounds_before_snap_volume() {
        assert!((round_to_centi(1.234) - 1.23).abs() < 1e-9);
        assert!((round_to_centi(1.236) - 1.24).abs() < 1e-9);
        assert!((round_to_centi(f64::NAN) - 1.0).abs() < 1e-9);
        // Rounds to 1.02 before magnetic snap around 100% (±0.025).
        let snapped = crate::state::snap_user_volume(round_to_centi(1.024));
        assert!((snapped - 1.0).abs() < 1e-9);
        let unsnapped = crate::state::snap_user_volume(round_to_centi(1.026));
        assert!((unsnapped - 1.03).abs() < 1e-9);
    }

    #[test]
    fn resolve_latest_editable_message_filters_channels_and_dms() {
        let mut own_img_only = msg(1, "alice", "   ", "10:00", true);
        own_img_only.server_id = Some("srv-1".to_string());
        own_img_only.attachment_ids = vec!["att-1".to_string()];

        let mut own_unsent = msg(2, "alice", "pending echo", "10:01", true);
        own_unsent.server_id = None;

        let mut own_valid = msg(3, "alice", "editable text", "10:02", true);
        own_valid.server_id = Some("srv-3".to_string());

        let mut own_deleted = msg(4, "alice", "gone", "10:03", true);
        own_deleted.server_id = Some("srv-4".to_string());
        own_deleted.deleted_at = Some("2026-12-27T10:03:30Z".to_string());

        let mut other_msg = msg(5, "bob", "hi", "10:04", false);
        other_msg.server_id = Some("srv-5".to_string());

        let sys = sys_msg(6, "Alice joined");
        let timeline = vec![
            own_img_only,
            own_unsent,
            own_valid.clone(),
            own_deleted,
            other_msg,
            sys,
        ];
        let found = resolve_latest_editable_message(&timeline, Some("alice"));
        assert_eq!(found.map(|m| m.id), Some(3));
        assert_eq!(resolve_latest_editable_message(&timeline, None), None);
        assert_eq!(resolve_latest_editable_message(&timeline, Some("  ")), None);

        let mut dm_own = own_valid;
        dm_own.id = 7;
        dm_own.is_direct = true;
        dm_own.direct_peer = Some("bob".to_string());
        dm_own.channel_id = String::new();
        dm_own.server_id = Some("dm-7".to_string());
        assert_eq!(
            resolve_latest_editable_message(&[dm_own], Some("alice")).map(|m| m.id),
            Some(7)
        );
    }

    #[test]
    fn is_no_op_edit_compares_trimmed_body() {
        let mut target = msg(1, "alice", "hello world", "10:00", true);
        target.server_id = Some("srv-1".to_string());
        assert!(is_no_op_edit(&target, "hello world"));
        assert!(is_no_op_edit(&target, "  hello world \n"));
        assert!(!is_no_op_edit(&target, "hello mumbo"));
    }

    #[test]
    fn decide_composer_key_with_quick_edit_precedence_matrix() {
        // 1. IME preedit always wins over mention popover, quick edit, and Escape cancel.
        assert_eq!(
            decide_composer_key_with_quick_edit(
                "Up", false, false, true, true, 3, true, false, false, true, true
            ),
            ComposerKeyAction::PassThrough
        );
        assert_eq!(
            decide_composer_key_with_quick_edit(
                "Escape", false, false, true, false, 0, true, false, false, true, true
            ),
            ComposerKeyAction::PassThrough
        );
        // 2. @mention popover beats quick edit and Escape cancel.
        assert_eq!(
            decide_composer_key_with_quick_edit(
                "Up", false, false, false, true, 2, true, false, false, false, true
            ),
            ComposerKeyAction::MoveSelectionUp
        );
        assert_eq!(
            decide_composer_key_with_quick_edit(
                "Escape", false, false, false, true, 2, true, false, false, true, true
            ),
            ComposerKeyAction::DismissPopover
        );
        // 3. Up-Arrow triggers quick edit only when all guards hold.
        assert_eq!(
            decide_composer_key_with_quick_edit(
                "Up", false, false, false, false, 0, true, false, false, false, true
            ),
            ComposerKeyAction::EditLastMessage
        );
        assert_eq!(
            decide_composer_key_with_quick_edit(
                "KP_Up", false, false, false, false, 0, true, false, false, false, true
            ),
            ComposerKeyAction::EditLastMessage
        );
        // Down arrow never triggers quick edit.
        assert_eq!(
            decide_composer_key_with_quick_edit(
                "Down", false, false, false, false, 0, true, false, false, false, true
            ),
            ComposerKeyAction::PassThrough
        );
        // Modifiers, non-empty draft, attachments, replying, already editing, or no message -> PassThrough.
        for (mods, shift_alt, empty, att, reply, edit, has_msg) in [
            (true, false, true, false, false, false, true),
            (false, true, true, false, false, false, true),
            (false, false, false, false, false, false, true),
            (false, false, true, true, false, false, true),
            (false, false, true, false, true, false, true),
            (false, false, true, false, false, true, true),
            (false, false, true, false, false, false, false),
        ] {
            assert_eq!(
                decide_composer_key_with_quick_edit(
                    "Up", mods, shift_alt, false, false, 0, empty, att, reply, edit, has_msg
                ),
                ComposerKeyAction::PassThrough
            );
        }
        // 4. Escape cancels active edit (without modifiers) and passes through when not editing.
        assert_eq!(
            decide_composer_key_with_quick_edit(
                "Escape", false, false, false, false, 0, false, false, false, true, true
            ),
            ComposerKeyAction::CancelEdit
        );
        assert_eq!(
            decide_composer_key_with_quick_edit(
                "Escape", false, false, false, false, 0, true, false, false, false, true
            ),
            ComposerKeyAction::PassThrough
        );
    }

    #[test]
    fn timeline_structural_key_invalidates_on_edited_at_and_deleted_at() {
        let base = render_key(1, "same body", BubblePosition::Single, "");
        let mut edited = base.clone();
        edited.structural.edited_at = Some("2026-12-27T10:05:00Z".to_string());
        assert_eq!(
            plan_timeline_diff(std::slice::from_ref(&base), &[edited]),
            TimelineDiffOp::Reset
        );
        let mut deleted = base.clone();
        deleted.structural.deleted_at = Some("2026-12-27T10:06:00Z".to_string());
        assert_eq!(
            plan_timeline_diff(&[base], &[deleted]),
            TimelineDiffOp::Reset
        );
    }

    #[test]
    fn extract_label_selected_text_handles_utf8_bounds_safely() {
        assert_eq!(extract_label_selected_text("", 0, 4), None);
        assert_eq!(extract_label_selected_text("hello", 2, 2), None);
        assert_eq!(
            extract_label_selected_text("hello world", 0, 5).as_deref(),
            Some("hello")
        );
        assert_eq!(
            extract_label_selected_text("hello world", 5, 0).as_deref(),
            Some("hello")
        );
        assert_eq!(
            extract_label_selected_text("hello", 0, 99).as_deref(),
            Some("hello")
        );
        assert_eq!(extract_label_selected_text("hello", 20, 30), None);
        assert_eq!(extract_label_selected_text("hello", -3, -1), None);
        assert_eq!(
            extract_label_selected_text("hello", -2, 3).as_deref(),
            Some("hel")
        );
        assert_eq!(
            extract_label_selected_text("hello", i32::MIN, i32::MAX).as_deref(),
            Some("hello")
        );
        assert_eq!(
            extract_label_selected_text("你好世界", 1, 3).as_deref(),
            Some("好世")
        );
        assert_eq!(
            extract_label_selected_text("你好🔥世界", 2, 3).as_deref(),
            Some("🔥")
        );
        assert_eq!(
            extract_label_selected_text("你好🔥世界", 3, 2).as_deref(),
            Some("🔥")
        );
        assert_eq!(
            extract_label_selected_text(" 😀  🔥 ", 1, 2).as_deref(),
            Some("😀")
        );
        assert_eq!(
            extract_label_selected_text(" 😀  🔥 ", 4, 5).as_deref(),
            Some("🔥")
        );
        assert_eq!(
            extract_label_selected_text("A👨‍👩‍👧‍👦B", 1, 8).as_deref(),
            Some("👨‍👩‍👧‍👦")
        );
        assert_eq!(
            extract_label_selected_text("🔥", 0, 1).as_deref(),
            Some("🔥")
        );
        assert_eq!(
            extract_label_selected_text("Hey  @alice  check", 5, 11).as_deref(),
            Some("@alice")
        );
    }

    #[test]
    fn resolve_message_copy_action_and_bilingual_labels() {
        assert_eq!(menu_copy_message_label(ReaderLocale::En), "Copy");
        assert_eq!(menu_copy_message_label(ReaderLocale::ZhHans), "复制");
        assert_eq!(
            menu_copy_selected_text_label(ReaderLocale::En),
            "Copy Selected Text"
        );
        assert_eq!(
            menu_copy_selected_text_label(ReaderLocale::ZhHans),
            "复制所选文本"
        );

        let full = resolve_message_copy_action(" 😀  🔥 ", false, None);
        assert_eq!(
            full,
            MessageCopyAction::CopyMessage {
                text: " 😀  🔥 ".to_string()
            }
        );
        assert_eq!(full.menu_label(ReaderLocale::En), Some("Copy"));
        assert_eq!(full.menu_label(ReaderLocale::ZhHans), Some("复制"));
        assert_eq!(full.payload(), Some(" 😀  🔥 "));

        let full_empty_sel = resolve_message_copy_action("  hi @alice  \n", false, Some(""));
        assert_eq!(
            full_empty_sel,
            MessageCopyAction::CopyMessage {
                text: "  hi @alice  \n".to_string()
            }
        );

        let selected = resolve_message_copy_action("Hey @alice check", false, Some("@alice"));
        assert_eq!(
            selected,
            MessageCopyAction::CopySelectedText {
                text: "@alice".to_string()
            }
        );
        assert_eq!(
            selected.menu_label(ReaderLocale::En),
            Some("Copy Selected Text")
        );
        assert_eq!(
            selected.menu_label(ReaderLocale::ZhHans),
            Some("复制所选文本")
        );
        assert_eq!(selected.payload(), Some("@alice"));

        let deleted_no_sel = resolve_message_copy_action("gone", true, None);
        let deleted_with_sel = resolve_message_copy_action("gone", true, Some("go"));
        let empty_body = resolve_message_copy_action("", false, None);
        let empty_body_with_sel = resolve_message_copy_action("", false, Some("stale"));
        for none_action in [
            deleted_no_sel,
            deleted_with_sel,
            empty_body,
            empty_body_with_sel,
        ] {
            assert_eq!(none_action, MessageCopyAction::None);
            assert_eq!(none_action.menu_label(ReaderLocale::En), None);
            assert_eq!(none_action.menu_label(ReaderLocale::ZhHans), None);
            assert_eq!(none_action.payload(), None);
        }
    }

    #[test]
    fn issue_1061_borderless_timestamp_free_sender_pill_invariants() {
        const _: () = assert!(!SENDER_PILL_SHOWS_BORDER_STROKE);
        const _: () = assert!(!SENDER_PILL_SHOWS_TIMESTAMP);
        assert_eq!(
            format_pm_sender_header_label(true, Some("alice"), "Me"),
            "PM to alice"
        );
        assert_eq!(
            format_pm_sender_header_label(false, Some("alice"), "Alice"),
            "PM from Alice"
        );
        assert_eq!(
            format_pm_sender_header_label(true, Some("   "), "Me"),
            "PM to User"
        );
        assert_eq!(
            format_pm_sender_header_label(false, None, ""),
            "PM from User"
        );

        let views_src = include_str!("views.rs");

        // All inline & sticky sender pill CSS rules (dark/light/:backdrop) must use `border: none;`.
        for selector in [
            ".mumbo-sender-pill {",
            ".mumbo-dark .mumbo-sender-pill {",
            ".mumbo-dark .mumbo-sender-pill:backdrop {",
            ".mumbo-light .mumbo-sender-pill {",
            ".mumbo-light .mumbo-sender-pill:backdrop {",
            ".mumbo-dark .mumbo-sticky-sender-pill {",
            ".mumbo-dark .mumbo-sticky-sender-pill:backdrop {",
            ".mumbo-light .mumbo-sticky-sender-pill {",
            ".mumbo-light .mumbo-sticky-sender-pill:backdrop {",
        ] {
            let start = views_src
                .find(selector)
                .unwrap_or_else(|| panic!("missing CSS selector {selector}"));
            let rest = &views_src[start..];
            let end = rest.find('}').expect("CSS block closed");
            let block = &rest[..=end];
            assert!(
                block.contains("border: none;"),
                "selector {selector} must use `border: none;`, got:\n{block}"
            );
            assert!(
                !block.contains("1px solid"),
                "selector {selector} must not carry a 1px border stroke, got:\n{block}"
            );
            if selector.contains(".mumbo-dark .mumbo-sticky-sender-pill") {
                assert!(
                    block.contains("box-shadow: none;"),
                    "dark sticky sender pill must have zero drop shadow, got:\n{block}"
                );
            }
            if selector == ".mumbo-light .mumbo-sticky-sender-pill {" {
                assert!(
                    block.contains("box-shadow: 0 2px 6px rgba(0, 0, 0, 0.12);"),
                    "light sticky sender pill must retain subtle elevation shadow, got:\n{block}"
                );
            }
        }

        // Verify `build_sender_header_widget` omits inline timestamps & PM timestamp suffix.
        let fn_start = views_src
            .find("fn build_sender_header_widget(")
            .expect("build_sender_header_widget must exist");
        let fn_body = &views_src[fn_start..fn_start + 3500];
        assert!(
            !fn_body.contains("time_lbl"),
            "build_sender_header_widget must not create an inline time_lbl"
        );
        assert!(
            !fn_body.contains("mumbo-sender-time"),
            "build_sender_header_widget must not attach mumbo-sender-time"
        );
        assert!(
            !fn_body.contains("timestamp_label"),
            "build_sender_header_widget must not format msg.timestamp_label into sender pill"
        );
        assert!(
            fn_body.contains("format_pm_sender_header_label("),
            "PM sender header must use format_pm_sender_header_label"
        );

        // Centered 15-minute time separators and left-swipe/hover per-message timestamps remain intact.
        assert!(views_src.contains(".mumbo-time-separator {"));
        assert!(views_src.contains(".mumbo-msg-hover-time {"));
    }

    #[test]
    fn issue_1061_scroll_to_bottom_hysteresis_and_auto_hide() {
        // Basic threshold checks.
        assert!(!should_show_scroll_to_bottom(1000.0, 600.0, 400.0)); // distance 0
        assert!(!should_show_scroll_to_bottom(1000.0, 450.0, 400.0)); // distance 150 < 152
        assert!(should_show_scroll_to_bottom(1000.0, 448.0, 400.0)); // distance 152 == threshold
        assert!(should_show_scroll_to_bottom(1000.0, 200.0, 400.0)); // distance 400

        // Short / non-scrollable / unallocated / invalid adjustments MUST hide.
        assert!(!should_show_scroll_to_bottom(300.0, 0.0, 400.0));
        assert!(!should_show_scroll_to_bottom(400.0, 0.0, 400.0));
        assert!(!should_show_scroll_to_bottom(401.0, 0.0, 400.0));
        assert!(!should_show_scroll_to_bottom(1000.0, 0.0, 0.0));
        assert!(!should_show_scroll_to_bottom(0.0, 0.0, 400.0));
        assert!(!should_show_scroll_to_bottom(f64::NAN, 0.0, 400.0));
        assert!(!should_show_scroll_to_bottom(1000.0, f64::INFINITY, 400.0));
        assert!(!should_show_scroll_to_bottom(1000.0, 700.0, 400.0)); // overscroll past bottom

        // Hysteresis state machine:
        // 1. Empty timeline always hides even if stale adjustment looks scrolled up.
        assert!(!should_show_scroll_to_bottom_with_hysteresis(
            1200.0, 100.0, 400.0, false, true
        ));
        // 2. Hidden -> stays hidden until distance >= 152px.
        assert!(!should_show_scroll_to_bottom_with_hysteresis(
            1200.0, 650.0, 400.0, true, false
        )); // distance 150
        assert!(should_show_scroll_to_bottom_with_hysteresis(
            1200.0, 648.0, 400.0, true, false
        )); // distance 152 -> reveals
            // 3. Visible -> remains visible inside hysteresis band (48 < distance < 152).
        assert!(should_show_scroll_to_bottom_with_hysteresis(
            1200.0, 700.0, 400.0, true, true
        )); // distance 100 -> stays shown
        assert!(should_show_scroll_to_bottom_with_hysteresis(
            1200.0, 751.0, 400.0, true, true
        )); // distance 49 -> stays shown
            // 4. Visible -> hides reliably once back within 48px of bottom.
        assert!(!should_show_scroll_to_bottom_with_hysteresis(
            1200.0, 752.0, 400.0, true, true
        )); // distance 48 -> hides
        assert!(!should_show_scroll_to_bottom_with_hysteresis(
            1200.0, 776.0, 400.0, true, true
        )); // distance 24 -> hides
        assert!(!should_show_scroll_to_bottom_with_hysteresis(
            1200.0, 800.0, 400.0, true, true
        )); // distance 0 -> hides
            // 5. Window resize grows page_size so content becomes short -> auto-hides even when previously visible.
        assert!(!should_show_scroll_to_bottom_with_hysteresis(
            440.0, 0.0, 400.0, true, true
        )); // max_scroll 40 <= 48 -> hides

        // Verify views.rs uses gtk::Revealer + CSS transitions (never bare `scroll_to_bottom_wrap.set_visible`)
        // and hooks `value_changed`, `changed`, `notify::upper`, `notify::page-size`, and `scroll-end`.
        let views_src = include_str!("views.rs");
        assert!(!views_src.contains("scroll_to_bottom_wrap.set_visible("));
        assert!(views_src.contains("scroll_to_bottom_revealer"));
        assert!(views_src.contains("scroll_to_bottom_badge_revealer"));
        assert!(views_src.contains("should_show_scroll_to_bottom_with_hysteresis("));
        assert!(views_src.contains("connect_notify_local(Some(\"upper\")"));
        assert!(views_src.contains("connect_notify_local(Some(\"page-size\")"));
        assert!(views_src.contains("connect_scroll_end"));
        assert!(views_src.contains(".mumbo-scroll-bottom-wrap {"));
        assert!(views_src.contains(".mumbo-scroll-bottom-visible {"));
    }

    #[test]
    fn issue_1061_unified_image_context_menu_action_model() {
        // 1. Single image-only message (author): Quick Reactions + More Emoji + Reply/Edit/Read By/Delete
        //    + Copy Image + Quick Look; omits Copy Text because raw body is empty!
        let mut own_img = msg(1, "alice", "", "10:00", true);
        own_img.server_id = Some("m-img-1".to_string());
        own_img.attachment_ids = vec!["att-1".to_string()];
        assert!(can_edit_message(&own_img, Some("alice")));
        assert!(can_delete_message(&own_img, Some("alice"), false));

        let single_own = resolve_unified_image_context_menu(
            false,
            true,
            true,
            None,
            &own_img.body,
            own_img.deleted_at.is_some(),
            own_img.is_system,
            own_img.server_id.is_some(),
            can_edit_message(&own_img, Some("alice")),
            can_delete_message(&own_img, Some("alice"), false),
            true,
        );
        assert_eq!(single_own.quick_reaction_emojis, &QUICK_REACTION_EMOJIS);
        assert!(single_own.shows_more_emoji);
        assert_eq!(single_own.copy_text_action, MessageCopyAction::None);
        assert!(single_own.shows_reply);
        assert!(single_own.shows_edit);
        assert!(single_own.shows_read_by);
        assert!(single_own.shows_delete);
        assert!(single_own.shows_copy_image);
        assert!(single_own.copy_image_enabled);
        assert!(single_own.shows_open_in_quick_look);
        assert_eq!(single_own.layout_toggle, None);
        assert!(single_own.has_message_actions());
        assert!(single_own.has_image_actions());

        // 2. Multi-image stack (non-author, non-moderator, no caption):
        //    Quick Reactions + More Emoji + Reply + Read By + Copy Image + Quick Look + Show as Grid;
        //    omits Edit, Delete, and Copy Text.
        let mut peer_stack = msg(2, "bob", "   ", "10:01", false);
        peer_stack.server_id = Some("m-stack-2".to_string());
        peer_stack.attachment_ids = vec!["att-a".to_string(), "att-b".to_string()];
        assert!(!can_edit_message(&peer_stack, Some("alice")));
        assert!(!can_delete_message(&peer_stack, Some("alice"), false));

        let stack_menu = resolve_unified_image_context_menu(
            false,
            true,
            true,
            Some(ImageLayoutToggleAction::ShowAsGrid),
            &peer_stack.body,
            false,
            false,
            true,
            can_edit_message(&peer_stack, Some("alice")),
            can_delete_message(&peer_stack, Some("alice"), false),
            true,
        );
        assert_eq!(stack_menu.quick_reaction_emojis.len(), 6);
        assert!(stack_menu.shows_more_emoji);
        assert_eq!(stack_menu.copy_text_action, MessageCopyAction::None);
        assert!(stack_menu.shows_reply);
        assert!(!stack_menu.shows_edit);
        assert!(stack_menu.shows_read_by);
        assert!(!stack_menu.shows_delete);
        assert_eq!(
            stack_menu.layout_toggle,
            Some(ImageLayoutToggleAction::ShowAsGrid)
        );
        assert_eq!(
            menu_image_layout_toggle_label(ImageLayoutToggleAction::ShowAsGrid, ReaderLocale::En),
            "Show as Grid"
        );
        assert_eq!(
            menu_image_layout_toggle_label(
                ImageLayoutToggleAction::ShowAsStack,
                ReaderLocale::ZhHans
            ),
            "以堆叠显示"
        );

        // 3. Multi-image grid tile with caption (channel moderator on another user's message):
        //    has Copy Text + Copy Image + Delete + Show as Stack, omits Edit.
        let mut captioned = msg(3, "bob", "Look at this!", "10:02", false);
        captioned.server_id = Some("m-grid-3".to_string());
        assert!(!can_edit_message(&captioned, Some("mod")));
        assert!(can_delete_message(&captioned, Some("mod"), true));
        let grid_mod = resolve_unified_image_context_menu(
            false,
            true,
            true,
            Some(ImageLayoutToggleAction::ShowAsStack),
            &captioned.body,
            false,
            false,
            true,
            can_edit_message(&captioned, Some("mod")),
            can_delete_message(&captioned, Some("mod"), true),
            true,
        );
        assert_eq!(
            grid_mod.copy_text_action,
            MessageCopyAction::CopyMessage {
                text: "Look at this!".to_string()
            }
        );
        assert!(!grid_mod.shows_edit);
        assert!(grid_mod.shows_delete);
        assert_eq!(
            grid_mod.layout_toggle,
            Some(ImageLayoutToggleAction::ShowAsStack)
        );

        // 4. DM non-author cannot delete even when `can_moderate_channel` is true.
        let mut dm_peer = msg(4, "bob", "", "10:03", false);
        dm_peer.is_direct = true;
        dm_peer.direct_peer = Some("bob".to_string());
        dm_peer.server_id = Some("dm-4".to_string());
        assert!(!can_delete_message(&dm_peer, Some("mod"), true));

        // 5. Expired image omits Copy Image & Quick Look while keeping message actions (reactions/Reply/Delete).
        let expired = resolve_unified_image_context_menu(
            true, false, false, None, "", false, false, true, false, true, true,
        );
        assert!(expired.has_message_actions());
        assert!(!expired.shows_copy_image);
        assert!(!expired.shows_open_in_quick_look);
        assert!(expired.shows_reply);
        assert!(expired.shows_delete);
        assert_eq!(expired.quick_reaction_emojis, &QUICK_REACTION_EMOJIS);

        // 6. Reaction updates patch incrementally (`updated_reaction_indices`) without Reset
        //    so active Photo Stack widgets remain alive.
        let key_before = TimelineRenderKey {
            structural: TimelineRowStructuralKey {
                id: 1,
                server_id: Some("m-img-1".to_string()),
                is_system: false,
                is_local: true,
                is_direct: false,
                sender_identity: "alice".to_string(),
                sender_display_name_hash: stable_text_hash("alice"),
                body_hash: stable_text_hash(""),
                attachment_ids: vec!["att-1".to_string()],
                timestamp_label: "10:00".to_string(),
                show_header: true,
                show_time_separator: false,
                reply_to_id: None,
                edited_at: None,
                deleted_at: None,
            },
            position: BubblePosition::Single,
            shows_tail: true,
            reactions_sig: String::new(),
            delivery_caption: None,
            watermark_sig: String::new(),
            show_inline_watermark_summary: false,
            is_dm_read: false,
            dm_receipt_sig: String::new(),
        };
        let mut key_after = key_before.clone();
        key_after.reactions_sig = "👍:1:1;".to_string();
        assert_eq!(
            plan_timeline_diff(&[key_before], &[key_after]),
            TimelineDiffOp::Incremental {
                updated_tail_indices: vec![],
                updated_reaction_indices: vec![0],
                updated_receipt_indices: vec![],
                appended_start: 1,
            }
        );

        // 7. Localized reaction pill a11y labels & GUI wiring assertions.
        assert_eq!(
            format_reaction_pill_a11y_label("👍", 3, true, ReaderLocale::En),
            "👍, 3 reactions, reacted by you"
        );
        assert_eq!(
            format_reaction_pill_a11y_label("🔥", 2, false, ReaderLocale::ZhHans),
            "🔥，2 个回应"
        );

        let photo_stack_src = include_str!("photo_stack.rs");
        assert!(photo_stack_src.contains("pub struct MediaContextMenuRequest"));
        assert!(photo_stack_src.contains("pub on_context_menu: Option<MediaContextMenuHandler>"));
        assert!(
            photo_stack_src.contains("pub layout_toggle: Option<(PhotoStackMode, Rc<dyn Fn()>)>")
        );

        let views_src = include_str!("views.rs");
        assert!(views_src.contains("fn present_unified_message_context_menu("));
        assert!(views_src.contains("fn open_more_emoji_picker_popover("));
        assert!(views_src.contains("fn build_message_reactions_row("));
        assert!(views_src.contains("resolve_unified_image_context_menu("));
        assert!(views_src.contains("ImageLayoutToggleAction::ShowAsGrid"));
        assert!(views_src.contains("ImageLayoutToggleAction::ShowAsStack"));
    }

    #[test]
    fn issue_1061_motion_tokens_and_reduced_motion_gating() {
        // Canonical Apple motion token parity (docs/ui-reference/ui-motion-and-chat-polish/README.md).
        assert_eq!(
            effective_motion_duration_ms(MOTION_FLOATING_CONTROL_MS, true),
            260
        );
        assert_eq!(
            effective_motion_duration_ms(MOTION_BANNER_SLIDE_MS, true),
            260
        );
        assert_eq!(effective_motion_duration_ms(MOTION_BADGE_POP_MS, true), 240);
        assert_eq!(
            effective_motion_duration_ms(MOTION_INTERACTIVE_PRESS_MS, true),
            160
        );
        assert_eq!(
            effective_motion_duration_ms(MOTION_SELECTION_HIGHLIGHT_MS, true),
            220
        );
        assert_eq!(
            effective_motion_duration_ms(MOTION_STATE_CROSSFADE_MS, true),
            180
        );

        // Under Reduced Motion, every duration collapses strictly to 0ms.
        for base in [
            MOTION_FLOATING_CONTROL_MS,
            MOTION_BANNER_SLIDE_MS,
            MOTION_BADGE_POP_MS,
            MOTION_INTERACTIVE_PRESS_MS,
            MOTION_SELECTION_HIGHLIGHT_MS,
            MOTION_STATE_CROSSFADE_MS,
        ] {
            assert_eq!(effective_motion_duration_ms(base, false), 0);
        }

        // Scroll-to-bottom spatial target collapses to neutral scale/offset under Reduced Motion.
        assert_eq!(scroll_to_bottom_motion_state(true, true), (1.0, 1.0, 0.0));
        assert_eq!(scroll_to_bottom_motion_state(false, true), (0.0, 0.85, 8.0));
        assert_eq!(scroll_to_bottom_motion_state(false, false), (0.0, 1.0, 0.0));

        // Disclosure chevron rotation mapping (`0°` collapsed <-> `90°` expanded).
        assert_eq!(disclosure_chevron_degrees(false), 0.0);
        assert_eq!(disclosure_chevron_degrees(true), 90.0);

        // Reply Escape cancel action exists cleanly alongside mention dismiss.
        assert_eq!(
            decide_composer_mention_key("Escape", false, false, 0),
            ComposerKeyAction::PassThrough
        );
        assert_ne!(
            ComposerKeyAction::CancelReply,
            ComposerKeyAction::PassThrough
        );

        // Verify all required GTK4 revealers, transitions, audio-mix crossfade, reduced-motion overrides,
        // and strict absence of forbidden rendering APIs.
        let views_src = include_str!("views.rs");
        let toast_src = include_str!("toast_banner.rs");
        let live_src = include_str!("live_stage_view.rs");
        let photo_src = include_str!("photo_stack.rs");

        for required in [
            "composer_notice_revealer",
            "mention_popover_revealer",
            "composer_banner_revealer",
            "dm_guest_banner_revealer",
            "pending_attachments_revealer",
            "typing_revealer",
            "leave_button_revealer",
            "dm_list_revealer",
            "scroll_to_bottom_revealer",
            "scroll_to_bottom_badge_revealer",
            "mumbo-disclosure-chevron",
            "mumbo-disclosure-expanded",
            "mumbo-reaction-pill",
            "mumbo-reaction-pill-active",
            "mumbo-msg-highlight-target",
            "mumbo-sticky-pill-enter",
            "mumbo-pending-thumb-enter",
            "mumbo-reduced-motion",
            "badge_stack: gtk::Stack",
            "effective_motion_duration_ms(",
        ] {
            assert!(
                views_src.contains(required),
                "views.rs must contain {required}"
            );
        }
        assert!(toast_src.contains("MOTION_BANNER_SLIDE_MS"));
        assert!(toast_src.contains("effective_motion_duration_ms("));
        assert!(live_src.contains(".mumbo-live-badge-enter"));
        assert!(live_src.contains(".mumbo-reduced-motion"));

        for (name, src) in [
            ("views.rs", views_src),
            ("toast_banner.rs", toast_src),
            ("live_stage_view.rs", live_src),
            ("photo_stack.rs", photo_src),
        ] {
            for forbidden in [
                "GskGLShader",
                "GLShaderNode",
                "wgpu::",
                "WebKitWebView",
                "backdrop-filter",
            ] {
                assert!(
                    !src.contains(forbidden),
                    "{name} must never use forbidden token {forbidden}"
                );
            }
        }
    }
}
