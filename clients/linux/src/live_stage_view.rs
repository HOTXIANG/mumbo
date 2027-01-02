//! Native GTK4 / libadwaita LiveStage viewer and WHIP Go Live dialog.
//!
//! Faithfully replicates the Apple-first benchmark documented in
//! `docs/ui-reference/live-stage-whip/README.md` per `docs/UI_DESIGN_RULES.md`:
//! - On-demand Watch Live cards by default (cap 2 concurrent video streams).
//! - Tightly-packed RGBA8888 rendering via `gdk::MemoryTexture` (`R8g8b8a8`).
//! - Independent stream audio controls honoring `volume_backend` honesty
//!   (`hard_mute_and_software_gain_pending`) and global deafen precedence.
//! - Theater (`400px`) and Fullscreen toggles plus toggleable QoS stats HUD.
//! - Modal `GoLiveDialog` with `Quick Share` (Track 1, SFrame-compatible) and
//!   `WHIP Stream` (Track 2, E2EE fail-closed, masked one-time `stream_key`
//!   wiped immediately on Done, close, Stop, Reset, leave, or disconnect).

use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::{Arc, Mutex};

use adw::prelude::*;
use gtk4 as gtk;
use gtk4::{gdk, glib};
use libadwaita as adw;

use crate::api::{CreateWhipIngressRequest, LiveStream, LiveStreamPreset, LiveStreamSource};
use crate::state::{
    map_live_api_error, LiveTracksSnapshot, MumboSessionState, SessionSnapshot,
    MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS, SCREEN_AUDIO_VOLUME_BACKEND,
};

/// Apple-benchmark LiveStage & Go Live CSS tokens derived from
/// `docs/ui-reference/live-stage-whip/README.md` (zero `@media` rules).
pub(crate) const LIVE_STAGE_CSS: &str = r#"
@keyframes mumbo-live-badge-pop {
    0% { opacity: 0.0; transform: scale(0.80); }
    100% { opacity: 1.0; transform: scale(1.0); }
}
.mumbo-live-badge {
    background-color: #eb3845;
    color: #ffffff;
    border-radius: 999px;
    padding: 2px 7px;
    font-size: 9px;
    font-weight: 700;
    letter-spacing: 0.3px;
}
.mumbo-live-badge-enter {
    animation: mumbo-live-badge-pop 240ms cubic-bezier(0.34, 1.32, 0.64, 1.0) both;
}
.mumbo-reduced-motion .mumbo-live-badge,
.mumbo-reduced-motion .mumbo-live-badge-enter {
    animation: none;
    transition: none;
}
.mumbo-live-dot {
    min-width: 6px;
    min-height: 6px;
    border-radius: 999px;
    background-color: #ffffff;
}
.mumbo-live-dot-red {
    min-width: 7px;
    min-height: 7px;
    border-radius: 999px;
    background-color: #eb3845;
}
.mumbo-live-shelf {
    border-radius: 14px;
    padding: 12px;
}
.mumbo-dark .mumbo-live-shelf {
    background-color: rgba(38, 38, 39, 0.86);
    border: 1px solid rgba(255, 255, 255, 0.12);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.20);
}
.mumbo-dark .mumbo-live-shelf:backdrop {
    background-color: rgba(34, 34, 36, 0.82);
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: none;
}
.mumbo-light .mumbo-live-shelf {
    background-color: rgba(255, 255, 255, 0.86);
    border: 1px solid rgba(0, 0, 0, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.85), 0 2px 6px rgba(0, 0, 0, 0.08);
}
.mumbo-light .mumbo-live-shelf:backdrop {
    background-color: rgba(242, 242, 245, 0.84);
    border-color: rgba(0, 0, 0, 0.06);
    box-shadow: none;
}
.mumbo-live-card {
    border-radius: 12px;
    padding: 10px 12px;
    transition: background-color 220ms ease-in-out, border-color 220ms ease-in-out;
}
.mumbo-reduced-motion .mumbo-live-card {
    transition: none;
}
.mumbo-dark .mumbo-live-card {
    background-color: rgba(48, 50, 56, 0.90);
    border: 1px solid rgba(255, 255, 255, 0.12);
}
.mumbo-dark .mumbo-live-card:backdrop {
    background-color: rgba(42, 43, 47, 0.88);
    border-color: rgba(255, 255, 255, 0.07);
}
.mumbo-light .mumbo-live-card {
    background-color: rgba(242, 244, 247, 0.94);
    border: 1px solid rgba(0, 0, 0, 0.08);
}
.mumbo-light .mumbo-live-card:backdrop {
    background-color: rgba(235, 237, 240, 0.92);
    border-color: rgba(0, 0, 0, 0.06);
}
.mumbo-live-card-icon {
    min-width: 40px;
    min-height: 36px;
    border-radius: 9px;
    color: #ffffff;
}
.mumbo-live-card-icon-screen {
    background: linear-gradient(135deg, #275368, #3d758c);
}
.mumbo-live-card-icon-whip {
    background: linear-gradient(135deg, #523b7a, #7d53a6);
}
.mumbo-live-stage-frame {
    border-radius: 14px;
    background: linear-gradient(180deg, #101827, #172033);
    border: 1px solid rgba(255, 255, 255, 0.12);
}
.mumbo-live-stage-frame:backdrop {
    border-color: rgba(255, 255, 255, 0.06);
}
.mumbo-live-overlay-pill {
    border-radius: 999px;
    background-color: rgba(0, 0, 0, 0.52);
    border: 1px solid rgba(255, 255, 255, 0.16);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.22);
    color: #ffffff;
    padding: 4px 10px;
}
.mumbo-live-overlay-pill:backdrop {
    background-color: rgba(0, 0, 0, 0.40);
    border-color: rgba(255, 255, 255, 0.10);
    box-shadow: none;
}
.mumbo-live-overlay-btn {
    min-width: 28px;
    min-height: 28px;
    padding: 0;
    border-radius: 999px;
    color: #ffffff;
    transition: background-color 180ms ease-in-out, color 180ms ease-in-out, transform 160ms cubic-bezier(0.25, 0.9, 0.35, 1.0);
}
.mumbo-live-overlay-btn:active {
    transform: scale(0.94);
}
.mumbo-reduced-motion .mumbo-live-overlay-btn,
.mumbo-reduced-motion .mumbo-live-overlay-btn:active {
    transition: none;
    transform: none;
}
.mumbo-live-overlay-btn.active {
    background-color: rgba(10, 132, 255, 0.32);
    color: #64b5ff;
}
.mumbo-live-overlay-btn.muted {
    background-color: rgba(235, 56, 69, 0.28);
    color: #ff6975;
}
.mumbo-live-stats-hud {
    border-radius: 10px;
    background-color: rgba(0, 0, 0, 0.66);
    border: 1px solid rgba(255, 255, 255, 0.14);
    color: #ffffff;
    padding: 8px 10px;
}
.mumbo-live-stats-hud:backdrop {
    background-color: rgba(0, 0, 0, 0.56);
    border-color: rgba(255, 255, 255, 0.08);
}
.mumbo-live-stats-codec {
    color: #5ac8fa;
    font-size: 10px;
    font-weight: 700;
}
.mumbo-live-stats-key {
    font-size: 9px;
    opacity: 0.72;
}
.mumbo-live-stats-val {
    font-size: 12px;
    font-weight: 600;
    font-variant-numeric: tabular-nums;
}
.mumbo-live-thumb {
    border-radius: 10px;
    padding: 0;
    min-width: 144px;
    min-height: 81px;
    background-color: rgba(34, 36, 40, 0.88);
    border: 1px solid rgba(255, 255, 255, 0.12);
}
.mumbo-live-thumb.focused {
    border: 2px solid #0a84ff;
}
.mumbo-live-thumb-caption {
    background-color: rgba(0, 0, 0, 0.62);
    color: #ffffff;
    border-radius: 0 0 8px 8px;
    padding: 3px 6px;
    font-size: 10px;
    font-weight: 600;
}
.mumbo-golive-segmented {
    border-radius: 10px;
    padding: 3px;
}
.mumbo-dark .mumbo-golive-segmented {
    background-color: rgba(44, 44, 48, 0.90);
    border: 1px solid rgba(255, 255, 255, 0.10);
}
.mumbo-dark .mumbo-golive-segmented:backdrop {
    background-color: rgba(38, 38, 40, 0.86);
    border-color: rgba(255, 255, 255, 0.06);
}
.mumbo-light .mumbo-golive-segmented {
    background-color: rgba(229, 229, 234, 0.92);
    border: 1px solid rgba(0, 0, 0, 0.06);
}
.mumbo-light .mumbo-golive-segmented:backdrop {
    background-color: rgba(224, 224, 228, 0.88);
    border-color: rgba(0, 0, 0, 0.05);
}
.mumbo-golive-tab {
    border-radius: 8px;
    padding: 5px 12px;
    font-weight: 600;
    font-size: 13px;
}
.mumbo-golive-card {
    border-radius: 12px;
    padding: 12px;
}
.mumbo-dark .mumbo-golive-card {
    background-color: rgba(46, 47, 47, 0.92);
    border: 1px solid rgba(255, 255, 255, 0.12);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.18);
}
.mumbo-dark .mumbo-golive-card:backdrop {
    background-color: rgba(40, 40, 42, 0.90);
    border-color: rgba(255, 255, 255, 0.07);
    box-shadow: none;
}
.mumbo-light .mumbo-golive-card {
    background-color: rgba(240, 240, 240, 0.96);
    border: 1px solid rgba(0, 0, 0, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.85), 0 1px 4px rgba(0, 0, 0, 0.06);
}
.mumbo-light .mumbo-golive-card:backdrop {
    background-color: rgba(235, 235, 238, 0.94);
    border-color: rgba(0, 0, 0, 0.06);
    box-shadow: none;
}
.mumbo-golive-e2ee-ok {
    border-radius: 10px;
    padding: 8px 12px;
    background-color: rgba(48, 209, 88, 0.14);
    border: 1px solid rgba(48, 209, 88, 0.32);
    color: #30d158;
    font-weight: 600;
    font-size: 12px;
}
.mumbo-light .mumbo-golive-e2ee-ok {
    color: #166534;
    border-color: rgba(22, 101, 52, 0.28);
}
.mumbo-golive-e2ee-warn {
    border-radius: 12px;
    padding: 12px;
    background-color: rgba(255, 149, 0, 0.14);
    border: 1px solid rgba(255, 149, 0, 0.38);
}
.mumbo-golive-error {
    border-radius: 10px;
    padding: 8px 12px;
    background-color: rgba(235, 56, 69, 0.14);
    border: 1px solid rgba(235, 56, 69, 0.36);
    color: #ff6975;
    font-size: 12px;
}
.mumbo-light .mumbo-golive-error {
    color: #b91c1c;
    border-color: rgba(185, 28, 28, 0.30);
}
.mumbo-golive-stop {
    background-color: #eb3845;
    color: #ffffff;
    font-weight: 600;
}
.mumbo-golive-orange-note {
    color: #ff9f0a;
    font-size: 11px;
    font-weight: 600;
}
.mumbo-light .mumbo-golive-orange-note {
    color: #9a4b00;
}
.mumbo-node-pill {
    border-radius: 999px;
    padding: 2px 7px;
    font-size: 10px;
    font-weight: 600;
}
.mumbo-dark .mumbo-node-pill {
    background-color: rgba(255, 255, 255, 0.10);
    border: 1px solid rgba(255, 255, 255, 0.16);
    color: #f5f5f7;
}
.mumbo-light .mumbo-node-pill {
    background-color: rgba(0, 0, 0, 0.06);
    border: 1px solid rgba(0, 0, 0, 0.12);
    color: #1c1c1e;
}
.mumbo-split-badge {
    border-radius: 999px;
    padding: 2px 7px;
    font-size: 10px;
    font-weight: 600;
    background-color: rgba(10, 132, 255, 0.14);
    border: 1px solid rgba(10, 132, 255, 0.28);
    color: #64b5ff;
}
.mumbo-light .mumbo-split-badge {
    color: #0059b3;
}
.mumbo-split-badge-error {
    border-radius: 999px;
    padding: 2px 7px;
    font-size: 10px;
    font-weight: 600;
    background-color: rgba(255, 149, 0, 0.14);
    border: 1px solid rgba(255, 149, 0, 0.28);
    color: #ff9f0a;
}
.mumbo-light .mumbo-split-badge-error {
    color: #9a4b00;
}
.mumbo-stream-error-banner {
    border-radius: 12px;
    padding: 10px 12px;
    border: 1px solid rgba(255, 149, 0, 0.32);
}
.mumbo-dark .mumbo-stream-error-banner {
    background-color: rgba(255, 149, 0, 0.14);
}
.mumbo-light .mumbo-stream-error-banner {
    background-color: rgba(255, 149, 0, 0.10);
}
.mumbo-stream-error-icon {
    color: #ff9f0a;
}
.mumbo-stream-retry-btn {
    background-color: #ff9500;
    color: #ffffff;
    border-radius: 8px;
    font-weight: 600;
}
.mumbo-reduced-motion .mumbo-live-stage-frame,
.mumbo-reduced-motion .mumbo-live-thumb,
.mumbo-reduced-motion .mumbo-live-card {
    transition: none;
    animation: none;
}
"#;

/// Actions emitted by [`LiveStageWidgets`] to `views.rs` for session/backend wiring.
pub(crate) enum LiveStageAction {
    WatchStream(String),
    UnwatchStream(String),
    FocusStream(String),
    SetStreamAudioVolume { track_sid: String, volume: f32 },
    RetrySplitStream,
    OpenGoLive,
}

#[derive(Clone)]
pub(crate) struct LiveStageWidgets {
    pub(crate) root: gtk::Box,
    stream_error_banner: gtk::Box,
    stream_error_badge_label: gtk::Label,
    stream_error_body_label: gtk::Label,
    shelf_box: gtk::Box,
    shelf_badge_label: gtk::Label,
    shelf_title_label: gtk::Label,
    voice_node_pill: gtk::Label,
    split_badge: gtk::Box,
    split_badge_label: gtk::Label,
    shelf_cards_box: gtk::Box,
    stage_container: gtk::Box,
    stage_overlay: gtk::Overlay,
    stage_picture: gtk::Picture,
    stage_placeholder: gtk::Box,
    stage_source_label: gtk::Label,
    stage_title_label: gtk::Label,
    stage_res_label: gtk::Label,
    stage_node_pill: gtk::Label,
    stats_button: gtk::ToggleButton,
    theater_button: gtk::ToggleButton,
    fullscreen_button: gtk::ToggleButton,
    close_watch_button: gtk::Button,
    stats_hud: gtk::Box,
    stats_res_label: gtk::Label,
    stats_fps_label: gtk::Label,
    stats_bitrate_label: gtk::Label,
    stats_loss_label: gtk::Label,
    stats_jitter_label: gtk::Label,
    stats_rtt_label: gtk::Label,
    stats_layer_label: gtk::Label,
    stats_codec_label: gtk::Label,
    stream_mute_button: gtk::ToggleButton,
    stream_volume_scale: gtk::Scale,
    stream_volume_label: gtk::Label,
    thumbs_scroll: gtk::ScrolledWindow,
    thumbs_box: gtk::Box,
    theater_mode: Rc<Cell<bool>>,
    syncing_volume: Rc<Cell<bool>>,
    focused_track_sid: Rc<RefCell<Option<String>>>,
    last_cards_sig: Rc<RefCell<String>>,
    last_thumbs_sig: Rc<RefCell<String>>,
    rgba_scratch: Rc<RefCell<Vec<u8>>>,
    on_action: Rc<dyn Fn(LiveStageAction)>,
}

impl LiveStageWidgets {
    /// Builds the collapsible LiveStage panel (on-demand watch shelf + active
    /// RGBA video stage + multi-stream thumbnail switcher).
    pub(crate) fn new<F>(parent_window: &adw::ApplicationWindow, on_action: F) -> Self
    where
        F: Fn(LiveStageAction) + 'static,
    {
        let on_action = Rc::new(on_action);
        let theater_mode = Rc::new(Cell::new(false));
        let syncing_volume = Rc::new(Cell::new(false));
        let focused_track_sid: Rc<RefCell<Option<String>>> = Rc::new(RefCell::new(None));

        let root = gtk::Box::new(gtk::Orientation::Vertical, 8);
        root.set_margin_start(12);
        root.set_margin_end(12);
        root.set_margin_top(8);
        root.set_margin_bottom(4);
        root.set_visible(false);

        // --- Non-destructive Node B Stream-Node Error Banner (keeps Voice alive) ---
        let err_icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
        err_icon.add_css_class("mumbo-stream-error-icon");
        err_icon.set_valign(gtk::Align::Center);

        let err_title = gtk::Label::new(Some("Live-Stream node unavailable"));
        err_title.add_css_class("caption");
        err_title.add_css_class("heading");
        err_title.set_xalign(0.0);

        let err_badge_icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
        err_badge_icon.set_pixel_size(10);
        let stream_error_badge_label = gtk::Label::new(Some("Stream · Split"));
        let err_badge = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        err_badge.add_css_class("mumbo-split-badge-error");
        err_badge.set_valign(gtk::Align::Center);
        err_badge.append(&err_badge_icon);
        err_badge.append(&stream_error_badge_label);

        let err_title_row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        err_title_row.append(&err_title);
        err_title_row.append(&err_badge);

        let stream_error_body_label = gtk::Label::new(Some("Voice remains connected."));
        stream_error_body_label.add_css_class("caption");
        stream_error_body_label.add_css_class("dim-label");
        stream_error_body_label.set_xalign(0.0);
        stream_error_body_label.set_wrap(true);
        stream_error_body_label.set_lines(2);
        stream_error_body_label.set_ellipsize(gtk::pango::EllipsizeMode::End);

        let err_labels = gtk::Box::new(gtk::Orientation::Vertical, 2);
        err_labels.set_hexpand(true);
        err_labels.append(&err_title_row);
        err_labels.append(&stream_error_body_label);

        let stream_retry_btn = gtk::Button::with_label("Retry");
        stream_retry_btn.add_css_class("mumbo-stream-retry-btn");
        stream_retry_btn.set_valign(gtk::Align::Center);
        stream_retry_btn
            .update_property(&[gtk::accessible::Property::Label("Retry live-stream node")]);
        {
            let cb = Rc::clone(&on_action);
            stream_retry_btn.connect_clicked(move |_| cb(LiveStageAction::RetrySplitStream));
        }

        let stream_error_banner = gtk::Box::new(gtk::Orientation::Horizontal, 10);
        stream_error_banner.add_css_class("mumbo-stream-error-banner");
        stream_error_banner.append(&err_icon);
        stream_error_banner.append(&err_labels);
        stream_error_banner.append(&stream_retry_btn);
        stream_error_banner.set_visible(false);

        // --- On-Demand Watch Cards Shelf (default unsubscribed state) ---
        let shelf_header = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let shelf_badge = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        shelf_badge.add_css_class("mumbo-live-badge");
        shelf_badge.set_valign(gtk::Align::Center);
        let badge_dot = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        badge_dot.add_css_class("mumbo-live-dot");
        badge_dot.set_valign(gtk::Align::Center);
        let shelf_badge_label = gtk::Label::new(Some("LIVE"));
        shelf_badge.append(&badge_dot);
        shelf_badge.append(&shelf_badge_label);

        let shelf_title_label = gtk::Label::new(Some("Live"));
        shelf_title_label.add_css_class("heading");
        shelf_title_label.set_xalign(0.0);
        shelf_title_label.set_hexpand(true);
        shelf_title_label.set_ellipsize(gtk::pango::EllipsizeMode::End);

        let voice_node_pill = gtk::Label::new(None);
        voice_node_pill.add_css_class("mumbo-node-pill");
        voice_node_pill.set_valign(gtk::Align::Center);
        voice_node_pill.set_visible(false);

        let split_badge_icon = gtk::Image::from_icon_name("media-playlist-shuffle-symbolic");
        split_badge_icon.set_pixel_size(10);
        let split_badge_label = gtk::Label::new(Some("Stream · Split"));
        let split_badge = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        split_badge.add_css_class("mumbo-split-badge");
        split_badge.set_valign(gtk::Align::Center);
        split_badge.append(&split_badge_icon);
        split_badge.append(&split_badge_label);
        split_badge.set_visible(false);

        let shelf_hint = gtk::Label::new(Some("On-demand · click Watch to subscribe"));
        shelf_hint.add_css_class("dim-label");
        shelf_hint.add_css_class("caption");

        let shelf_go_live_btn = gtk::Button::with_label("Go Live…");
        shelf_go_live_btn.add_css_class("flat");
        shelf_go_live_btn.add_css_class("caption");
        shelf_go_live_btn.update_property(&[gtk::accessible::Property::Label("Open Go Live")]);
        {
            let cb = Rc::clone(&on_action);
            shelf_go_live_btn.connect_clicked(move |_| cb(LiveStageAction::OpenGoLive));
        }

        shelf_header.append(&shelf_badge);
        shelf_header.append(&shelf_title_label);
        shelf_header.append(&voice_node_pill);
        shelf_header.append(&split_badge);
        shelf_header.append(&shelf_hint);
        shelf_header.append(&shelf_go_live_btn);

        let shelf_cards_box = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let shelf_scroll = gtk::ScrolledWindow::new();
        shelf_scroll.set_policy(gtk::PolicyType::Automatic, gtk::PolicyType::Never);
        shelf_scroll.set_child(Some(&shelf_cards_box));

        let shelf_box = gtk::Box::new(gtk::Orientation::Vertical, 8);
        shelf_box.add_css_class("mumbo-live-shelf");
        shelf_box.append(&shelf_header);
        shelf_box.append(&shelf_scroll);
        shelf_box.set_visible(false);

        // --- Active Video Stage (14px radius, 240px inline / 400px theater) ---
        let stage_picture = gtk::Picture::new();
        stage_picture.set_can_shrink(true);
        stage_picture.set_content_fit(gtk::ContentFit::Contain);
        stage_picture.set_hexpand(true);
        stage_picture.set_vexpand(true);

        let placeholder_icon = gtk::Image::from_icon_name("media-playback-start-symbolic");
        placeholder_icon.set_pixel_size(36);
        placeholder_icon.set_opacity(0.85);
        let placeholder_label = gtk::Label::new(Some("Live Preview"));
        placeholder_label.add_css_class("heading");
        let stage_placeholder = gtk::Box::new(gtk::Orientation::Vertical, 6);
        stage_placeholder.set_halign(gtk::Align::Center);
        stage_placeholder.set_valign(gtk::Align::Center);
        stage_placeholder.append(&placeholder_icon);
        stage_placeholder.append(&placeholder_label);

        let stage_overlay = gtk::Overlay::new();
        stage_overlay.set_child(Some(&stage_picture));
        stage_overlay.add_overlay(&stage_placeholder);
        stage_overlay.set_overflow(gtk::Overflow::Hidden);
        stage_overlay.add_css_class("mumbo-live-stage-frame");
        stage_overlay.set_size_request(-1, 240);

        // Top-left header pill
        let live_dot = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        live_dot.add_css_class("mumbo-live-dot-red");
        live_dot.set_valign(gtk::Align::Center);
        let stage_source_label = gtk::Label::new(Some("SCREEN"));
        stage_source_label.add_css_class("caption");
        stage_source_label.add_css_class("heading");
        let stage_title_label = gtk::Label::new(Some("Stream"));
        stage_title_label.add_css_class("caption");
        stage_title_label.set_ellipsize(gtk::pango::EllipsizeMode::End);
        let stage_res_label = gtk::Label::new(Some(""));
        stage_res_label.add_css_class("caption");
        stage_res_label.add_css_class("numeric");
        stage_res_label.set_opacity(0.78);

        let stage_node_pill = gtk::Label::new(None);
        stage_node_pill.add_css_class("mumbo-split-badge");
        stage_node_pill.set_valign(gtk::Align::Center);
        stage_node_pill.set_visible(false);

        let top_left_pill = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        top_left_pill.add_css_class("mumbo-live-overlay-pill");
        top_left_pill.set_halign(gtk::Align::Start);
        top_left_pill.set_valign(gtk::Align::Start);
        top_left_pill.set_margin_start(10);
        top_left_pill.set_margin_top(10);
        top_left_pill.append(&live_dot);
        top_left_pill.append(&stage_source_label);
        top_left_pill.append(&stage_title_label);
        top_left_pill.append(&stage_res_label);
        top_left_pill.append(&stage_node_pill);
        stage_overlay.add_overlay(&top_left_pill);

        // Top-right controls pill
        let stats_button = gtk::ToggleButton::new();
        stats_button.set_icon_name("utilities-system-monitor-symbolic");
        stats_button.add_css_class("flat");
        stats_button.add_css_class("mumbo-live-overlay-btn");
        stats_button.set_tooltip_text(Some("Show stream stats"));
        stats_button.update_property(&[gtk::accessible::Property::Label("Show stream stats")]);

        let theater_button = gtk::ToggleButton::new();
        theater_button.set_icon_name("view-dual-symbolic");
        theater_button.add_css_class("flat");
        theater_button.add_css_class("mumbo-live-overlay-btn");
        theater_button.set_tooltip_text(Some("Enter Theatre Mode"));
        theater_button.update_property(&[gtk::accessible::Property::Label("Enter Theatre Mode")]);

        let fullscreen_button = gtk::ToggleButton::new();
        fullscreen_button.set_icon_name("view-fullscreen-symbolic");
        fullscreen_button.add_css_class("flat");
        fullscreen_button.add_css_class("mumbo-live-overlay-btn");
        fullscreen_button.set_tooltip_text(Some("Open Fullscreen"));
        fullscreen_button.update_property(&[gtk::accessible::Property::Label("Open Fullscreen")]);

        let close_watch_button = gtk::Button::from_icon_name("window-close-symbolic");
        close_watch_button.add_css_class("flat");
        close_watch_button.add_css_class("mumbo-live-overlay-btn");
        close_watch_button.set_tooltip_text(Some("Stop Watching"));
        close_watch_button.update_property(&[gtk::accessible::Property::Label("Stop Watching")]);

        let top_right_pill = gtk::Box::new(gtk::Orientation::Horizontal, 2);
        top_right_pill.add_css_class("mumbo-live-overlay-pill");
        top_right_pill.set_halign(gtk::Align::End);
        top_right_pill.set_valign(gtk::Align::Start);
        top_right_pill.set_margin_end(10);
        top_right_pill.set_margin_top(10);
        top_right_pill.append(&stats_button);
        top_right_pill.append(&theater_button);
        top_right_pill.append(&fullscreen_button);
        top_right_pill.append(&close_watch_button);
        stage_overlay.add_overlay(&top_right_pill);

        // Bottom-left QoS Stats HUD (toggled on/off; zero candidate IPs/ports/JWTs)
        let stats_title_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let stats_hdr = gtk::Label::new(Some("STREAM STATS"));
        stats_hdr.add_css_class("mumbo-live-stats-key");
        let stats_codec_label = gtk::Label::new(Some("VIDEO"));
        stats_codec_label.add_css_class("mumbo-live-stats-codec");
        stats_title_row.append(&stats_hdr);
        stats_title_row.append(&stats_codec_label);

        let stats_res_label = gtk::Label::new(Some("—"));
        let stats_fps_label = gtk::Label::new(Some("—"));
        let stats_bitrate_label = gtk::Label::new(Some("—"));
        let stats_loss_label = gtk::Label::new(Some("—"));
        let stats_jitter_label = gtk::Label::new(Some("—"));
        let stats_rtt_label = gtk::Label::new(Some("—"));
        let stats_layer_label = gtk::Label::new(Some("—"));

        let row1 = gtk::Box::new(gtk::Orientation::Horizontal, 12);
        row1.append(&stat_cell("RES", &stats_res_label));
        row1.append(&stat_cell("FPS", &stats_fps_label));
        row1.append(&stat_cell("DROPPED", &stats_bitrate_label));

        let row2 = gtk::Box::new(gtk::Orientation::Horizontal, 12);
        row2.append(&stat_cell("ORIGIN", &stats_loss_label));
        row2.append(&stat_cell("AUDIO", &stats_jitter_label));
        row2.append(&stat_cell("RTT", &stats_rtt_label));
        row2.append(&stat_cell("SIMULCAST", &stats_layer_label));

        let stats_hud = gtk::Box::new(gtk::Orientation::Vertical, 4);
        stats_hud.add_css_class("mumbo-live-stats-hud");
        stats_hud.set_halign(gtk::Align::Start);
        stats_hud.set_valign(gtk::Align::End);
        stats_hud.set_margin_start(10);
        stats_hud.set_margin_bottom(10);
        stats_hud.append(&stats_title_row);
        stats_hud.append(&row1);
        stats_hud.append(&row2);
        stats_hud.set_visible(false);
        stage_overlay.add_overlay(&stats_hud);

        // Bottom-right independent stream audio pill
        let stream_mute_button = gtk::ToggleButton::new();
        stream_mute_button.set_icon_name("audio-volume-high-symbolic");
        stream_mute_button.add_css_class("flat");
        stream_mute_button.add_css_class("mumbo-live-overlay-btn");
        stream_mute_button.set_tooltip_text(Some("Mute stream audio"));
        stream_mute_button
            .update_property(&[gtk::accessible::Property::Label("Mute stream audio")]);

        let stream_volume_scale =
            gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, 100.0, 5.0);
        stream_volume_scale.set_draw_value(false);
        stream_volume_scale.set_value(100.0);
        stream_volume_scale.set_size_request(110, -1);
        stream_volume_scale
            .update_property(&[gtk::accessible::Property::Label("Stream audio volume")]);

        let stream_volume_label = gtk::Label::new(Some("100%"));
        stream_volume_label.add_css_class("caption");
        stream_volume_label.add_css_class("numeric");
        stream_volume_label.set_width_chars(4);

        let audio_pill = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        audio_pill.add_css_class("mumbo-live-overlay-pill");
        audio_pill.set_halign(gtk::Align::End);
        audio_pill.set_valign(gtk::Align::End);
        audio_pill.set_margin_end(10);
        audio_pill.set_margin_bottom(10);
        audio_pill.append(&stream_mute_button);
        audio_pill.append(&stream_volume_scale);
        audio_pill.append(&stream_volume_label);
        stage_overlay.add_overlay(&audio_pill);

        // Multi-stream thumbnail switcher (144x81 16:9 cards)
        let thumbs_box = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let thumbs_scroll = gtk::ScrolledWindow::new();
        thumbs_scroll.set_policy(gtk::PolicyType::Automatic, gtk::PolicyType::Never);
        thumbs_scroll.set_child(Some(&thumbs_box));
        thumbs_scroll.set_visible(false);

        let stage_container = gtk::Box::new(gtk::Orientation::Vertical, 8);
        stage_container.append(&stage_overlay);
        stage_container.append(&thumbs_scroll);
        stage_container.set_visible(false);

        root.append(&stream_error_banner);
        root.append(&shelf_box);
        root.append(&stage_container);

        // Wire controls
        {
            let hud = stats_hud.clone();
            stats_button.connect_toggled(move |btn| {
                let on = btn.is_active();
                hud.set_visible(on);
                if on {
                    btn.add_css_class("active");
                } else {
                    btn.remove_css_class("active");
                }
            });
        }
        {
            let overlay = stage_overlay.clone();
            let flag = Rc::clone(&theater_mode);
            theater_button.connect_toggled(move |btn| {
                let on = btn.is_active();
                flag.set(on);
                overlay.set_size_request(-1, if on { 400 } else { 240 });
                if on {
                    btn.add_css_class("active");
                } else {
                    btn.remove_css_class("active");
                }
            });
        }
        {
            let win = parent_window.clone();
            fullscreen_button.connect_toggled(move |btn| {
                if btn.is_active() {
                    win.fullscreen();
                    btn.add_css_class("active");
                } else {
                    win.unfullscreen();
                    btn.remove_css_class("active");
                }
            });
        }
        {
            let cb = Rc::clone(&on_action);
            let focused = Rc::clone(&focused_track_sid);
            close_watch_button.connect_clicked(move |_| {
                let maybe_sid = focused.borrow().clone();
                if let Some(sid) = maybe_sid {
                    cb(LiveStageAction::UnwatchStream(sid));
                }
            });
        }
        {
            let cb = Rc::clone(&on_action);
            let focused = Rc::clone(&focused_track_sid);
            let syncing = Rc::clone(&syncing_volume);
            let scale = stream_volume_scale.clone();
            let lbl = stream_volume_label.clone();
            stream_mute_button.connect_toggled(move |btn| {
                if syncing.get() {
                    return;
                }
                let muted = btn.is_active();
                let track_sid = focused.borrow().clone().unwrap_or_default();
                if muted {
                    btn.set_icon_name("audio-volume-muted-symbolic");
                    btn.add_css_class("muted");
                    lbl.set_text("0%");
                    cb(LiveStageAction::SetStreamAudioVolume {
                        track_sid,
                        volume: 0.0,
                    });
                } else {
                    btn.set_icon_name("audio-volume-high-symbolic");
                    btn.remove_css_class("muted");
                    let pct = scale.value().clamp(5.0, 100.0);
                    lbl.set_text(&format!("{}%", pct.round() as u32));
                    cb(LiveStageAction::SetStreamAudioVolume {
                        track_sid,
                        volume: (pct / 100.0) as f32,
                    });
                }
            });
        }
        {
            let cb = Rc::clone(&on_action);
            let focused = Rc::clone(&focused_track_sid);
            let syncing = Rc::clone(&syncing_volume);
            let mute_btn = stream_mute_button.clone();
            let lbl = stream_volume_label.clone();
            stream_volume_scale.connect_value_changed(move |scale| {
                if syncing.get() {
                    return;
                }
                let pct = scale.value().clamp(0.0, 100.0);
                lbl.set_text(&format!("{}%", pct.round() as u32));
                let is_zero = pct <= 0.1;
                syncing.set(true);
                mute_btn.set_active(is_zero);
                if is_zero {
                    mute_btn.set_icon_name("audio-volume-muted-symbolic");
                    mute_btn.add_css_class("muted");
                } else {
                    mute_btn.set_icon_name("audio-volume-high-symbolic");
                    mute_btn.remove_css_class("muted");
                }
                syncing.set(false);
                let track_sid = focused.borrow().clone().unwrap_or_default();
                cb(LiveStageAction::SetStreamAudioVolume {
                    track_sid,
                    volume: (pct / 100.0) as f32,
                });
            });
        }

        Self {
            root,
            stream_error_banner,
            stream_error_badge_label,
            stream_error_body_label,
            shelf_box,
            shelf_badge_label,
            shelf_title_label,
            voice_node_pill,
            split_badge,
            split_badge_label,
            shelf_cards_box,
            stage_container,
            stage_overlay,
            stage_picture,
            stage_placeholder,
            stage_source_label,
            stage_title_label,
            stage_res_label,
            stage_node_pill,
            stats_button,
            theater_button,
            fullscreen_button,
            close_watch_button,
            stats_hud,
            stats_res_label,
            stats_fps_label,
            stats_bitrate_label,
            stats_loss_label,
            stats_jitter_label,
            stats_rtt_label,
            stats_layer_label,
            stats_codec_label,
            stream_mute_button,
            stream_volume_scale,
            stream_volume_label,
            thumbs_scroll,
            thumbs_box,
            theater_mode,
            syncing_volume,
            focused_track_sid,
            last_cards_sig: Rc::new(RefCell::new(String::new())),
            last_thumbs_sig: Rc::new(RefCell::new(String::new())),
            rgba_scratch: Rc::new(RefCell::new(Vec::new())),
            on_action,
        }
    }

    /// Synchronizes the LiveStage shelf, active stage metadata, stats HUD,
    /// stream audio control, and multi-stream thumbnails with `snapshot`.
    pub(crate) fn apply_snapshot(&self, snapshot: &SessionSnapshot) {
        if !snapshot.is_connected {
            self.root.set_visible(false);
            self.stream_error_banner.set_visible(false);
            self.shelf_box.set_visible(false);
            self.stage_container.set_visible(false);
            self.voice_node_pill.set_visible(false);
            self.split_badge.set_visible(false);
            self.stage_node_pill.set_visible(false);
            *self.focused_track_sid.borrow_mut() = None;
            return;
        }

        let Some(selected_ch_id) = snapshot.selected_channel_id.as_deref() else {
            self.root.set_visible(false);
            self.stream_error_banner.set_visible(false);
            return;
        };
        let channel_name = snapshot
            .flat_channels
            .iter()
            .find(|e| e.channel.id == selected_ch_id)
            .map(|e| e.channel.name.as_str())
            .unwrap_or(selected_ch_id);

        let streams: Vec<&LiveStream> = snapshot
            .channel_live_streams(selected_ch_id)
            .iter()
            .filter(|s| s.status.is_active())
            .collect();

        let in_selected_voice = snapshot.active_channel_id.as_deref() == Some(selected_ch_id);
        let watched_sid = if in_selected_voice {
            snapshot.watched_stream_id.clone()
        } else {
            None
        };

        let voice_badge = if in_selected_voice {
            snapshot.active_routing.voice_badge_label()
        } else {
            None
        };
        let split_label = snapshot.split_node_badge_label(selected_ch_id);
        if let Some(ref label) = voice_badge {
            self.voice_node_pill.set_text(label);
            self.voice_node_pill.set_visible(true);
        } else {
            self.voice_node_pill.set_visible(false);
        }
        if let Some(ref label) = split_label {
            self.split_badge_label.set_text(label);
            self.split_badge.set_visible(true);
            self.stage_node_pill.set_text(label);
            self.stage_node_pill.set_visible(true);
        } else {
            self.split_badge.set_visible(false);
            self.stage_node_pill.set_visible(false);
        }

        let stream_err = if in_selected_voice {
            snapshot
                .active_routing
                .stream_room_error
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty())
        } else {
            None
        };
        if let Some(err_msg) = stream_err {
            self.stream_error_badge_label
                .set_text(split_label.as_deref().unwrap_or("Stream · Split"));
            self.stream_error_body_label
                .set_text(&format!("Voice remains connected. {err_msg}"));
            self.stream_error_banner.set_visible(true);
        } else {
            self.stream_error_banner.set_visible(false);
        }

        let show_stage = watched_sid.is_some();
        let show_shelf = !show_stage && !streams.is_empty();
        self.root
            .set_visible(show_stage || show_shelf || stream_err.is_some());
        self.shelf_box.set_visible(show_shelf);
        self.stage_container.set_visible(show_stage);

        if show_shelf {
            let count = streams.len();
            self.shelf_badge_label.set_text(&if count > 1 {
                format!("LIVE {count}")
            } else {
                "LIVE".to_string()
            });
            self.shelf_title_label
                .set_text(&format!("{count} live in {channel_name}"));
            let sig = streams
                .iter()
                .map(|s| {
                    format!(
                        "{}:{}:{}:{}",
                        s.stream_id,
                        s.track_sid.as_deref().unwrap_or(""),
                        s.source.as_str(),
                        s.title.as_deref().unwrap_or(&s.participant_identity)
                    )
                })
                .collect::<Vec<_>>()
                .join("|");
            let cards_changed = *self.last_cards_sig.borrow() != sig;
            if cards_changed {
                *self.last_cards_sig.borrow_mut() = sig;
                self.rebuild_watch_cards(&streams);
            }
            *self.focused_track_sid.borrow_mut() = None;
            return;
        }

        if let Some(focused_sid) = watched_sid {
            *self.focused_track_sid.borrow_mut() = Some(focused_sid.clone());
            let track = snapshot
                .live_tracks
                .video_tracks
                .iter()
                .find(|t| t.track_sid == focused_sid);
            let stream_meta = streams.iter().copied().find(|s| {
                s.track_sid.as_deref() == Some(focused_sid.as_str()) || s.stream_id == focused_sid
            });

            let source_label = stream_meta
                .map(|s| s.source.badge_label())
                .unwrap_or("SCREEN");
            let title_text = stream_meta
                .and_then(|s| s.title.as_deref())
                .or_else(|| track.map(|t| t.participant_name.as_str()))
                .unwrap_or("Live Stream");
            let res_text = match track {
                Some(t) if t.width > 0 && t.height > 0 => format!("{}×{}", t.width, t.height),
                _ => stream_meta
                    .and_then(|s| s.preset)
                    .map(|p| p.display_label().to_string())
                    .unwrap_or_default(),
            };

            self.stage_source_label.set_text(source_label);
            self.stage_title_label.set_text(title_text);
            self.stage_res_label.set_text(&res_text);
            self.stage_placeholder
                .set_visible(!track.is_some_and(|t| t.has_frame));

            // Update QoS stats HUD (honest metrics, zero IPs/ports/tokens).
            self.stats_codec_label.set_text(source_label);
            self.stats_res_label.set_text(if res_text.is_empty() {
                "—"
            } else {
                &res_text
            });
            self.stats_fps_label.set_text(
                stream_meta
                    .and_then(|s| s.preset)
                    .map(|p| match p {
                        LiveStreamPreset::P1080Fps60 => "60",
                        LiveStreamPreset::P720Fps30 => "30",
                        LiveStreamPreset::Bypass => "src",
                    })
                    .unwrap_or("—"),
            );
            let dropped = track.map(|t| t.dropped_frames).unwrap_or(0);
            self.stats_bitrate_label.set_text(&dropped.to_string());
            self.stats_loss_label.set_text(source_label);
            let paired_audio = track
                .and_then(|t| t.paired_audio_track_sid.as_deref())
                .and_then(|aid| {
                    snapshot
                        .live_tracks
                        .screen_audio_tracks
                        .iter()
                        .find(|a| a.track_sid == aid)
                });
            let audio_label = if snapshot.is_deafened {
                "deaf"
            } else if paired_audio.is_some_and(|a| !a.effective_enabled) {
                "muted"
            } else {
                "on"
            };
            self.stats_jitter_label.set_text(audio_label);
            let rtt_text = snapshot
                .latency_ms
                .map(|ms| format!("{ms} ms"))
                .unwrap_or_else(|| "—".to_string());
            self.stats_rtt_label.set_text(&rtt_text);
            self.stats_layer_label
                .set_text(if track.is_some_and(|t| t.simulcasted) {
                    "yes"
                } else {
                    "no"
                });

            // Update independent stream audio pill (honoring volume_backend + global deafen).
            let backend_hint = paired_audio
                .map(|a| a.volume_backend.as_str())
                .unwrap_or(SCREEN_AUDIO_VOLUME_BACKEND);
            let vol_tooltip = if snapshot.is_deafened {
                "Muted while globally deafened".to_string()
            } else if backend_hint == SCREEN_AUDIO_VOLUME_BACKEND {
                "Hard mute active; continuous software gain pending backend support".to_string()
            } else {
                "Independent stream audio volume".to_string()
            };
            self.stream_volume_scale
                .set_tooltip_text(Some(&vol_tooltip));
            self.stream_volume_scale
                .set_sensitive(!snapshot.is_deafened);
            self.stream_mute_button.set_sensitive(!snapshot.is_deafened);

            let effective_vol = paired_audio
                .map(|a| a.volume)
                .or_else(|| snapshot.stream_audio_overrides.get(&focused_sid).copied())
                .unwrap_or(1.0)
                .clamp(0.0, 1.0);
            self.syncing_volume.set(true);
            let pct = (effective_vol * 100.0).round();
            self.stream_volume_scale.set_value(pct as f64);
            self.stream_volume_label
                .set_text(&format!("{}%", pct as u32));
            let is_muted = snapshot.is_deafened || effective_vol <= 0.001;
            self.stream_mute_button.set_active(is_muted);
            if is_muted {
                self.stream_mute_button
                    .set_icon_name("audio-volume-muted-symbolic");
                self.stream_mute_button.add_css_class("muted");
            } else {
                self.stream_mute_button
                    .set_icon_name("audio-volume-high-symbolic");
                self.stream_mute_button.remove_css_class("muted");
            }
            self.syncing_volume.set(false);

            // Multi-stream thumbnails when >1 stream is available in this channel.
            let show_thumbs = streams.len() > 1 || snapshot.subscribed_stream_ids.len() > 1;
            self.thumbs_scroll.set_visible(show_thumbs);
            if show_thumbs {
                let sig = format!(
                    "{focused_sid}|{}|{}",
                    snapshot.subscribed_stream_ids.join(","),
                    streams
                        .iter()
                        .map(|s| format!(
                            "{}:{}",
                            s.stream_id,
                            s.track_sid.as_deref().unwrap_or("")
                        ))
                        .collect::<Vec<_>>()
                        .join(",")
                );
                let thumbs_changed = *self.last_thumbs_sig.borrow() != sig;
                if thumbs_changed {
                    *self.last_thumbs_sig.borrow_mut() = sig;
                    self.rebuild_thumbnails(
                        &streams,
                        &focused_sid,
                        &snapshot.subscribed_stream_ids,
                    );
                }
            }

            // Keep unused-warning-free references on stored controls.
            let _ = (
                &self.stage_overlay,
                &self.stats_button,
                &self.theater_button,
                &self.fullscreen_button,
                &self.close_watch_button,
                &self.stats_hud,
                &self.theater_mode,
            );
        }
    }

    /// Polls the latest RGBA8888 frame from `session` for the focused video
    /// track and uploads it via `gdk::MemoryTexture` (`R8g8b8a8`).
    pub(crate) fn poll_and_render_frame(&self, session: &Arc<Mutex<MumboSessionState>>) {
        let Some(track_sid) = self.focused_track_sid.borrow().clone() else {
            return;
        };
        if !self.stage_container.is_visible() {
            return;
        }
        let mut scratch = self.rgba_scratch.borrow_mut();
        let meta = if let Ok(mut guard) = session.try_lock() {
            guard
                .poll_video_frame_rgba(&track_sid, &mut scratch)
                .ok()
                .flatten()
        } else {
            None
        };
        let Some(meta) = meta else {
            return;
        };
        let required = (meta.height as usize).saturating_mul(meta.stride as usize);
        if scratch.len() < required || meta.width == 0 || meta.height == 0 {
            return;
        }
        let owned = scratch[..required].to_vec();
        let bytes = glib::Bytes::from_owned(owned);
        let texture = gdk::MemoryTexture::new(
            meta.width as i32,
            meta.height as i32,
            gdk::MemoryFormat::R8g8b8a8,
            &bytes,
            meta.stride as usize,
        );
        self.stage_picture.set_paintable(Some(&texture));
        self.stage_placeholder.set_visible(false);
        self.stage_res_label
            .set_text(&format!("{}×{}", meta.width, meta.height));
        self.stats_res_label
            .set_text(&format!("{}×{}", meta.width, meta.height));
    }

    fn rebuild_watch_cards(&self, streams: &[&LiveStream]) {
        while let Some(child) = self.shelf_cards_box.first_child() {
            self.shelf_cards_box.remove(&child);
        }
        for stream in streams {
            let card = gtk::Box::new(gtk::Orientation::Horizontal, 10);
            card.add_css_class("mumbo-live-card");

            let icon_box = gtk::Box::new(gtk::Orientation::Horizontal, 0);
            icon_box.add_css_class("mumbo-live-card-icon");
            icon_box.add_css_class(match stream.source {
                LiveStreamSource::ScreenShare => "mumbo-live-card-icon-screen",
                LiveStreamSource::Whip => "mumbo-live-card-icon-whip",
            });
            icon_box.set_valign(gtk::Align::Center);
            icon_box.set_halign(gtk::Align::Center);
            let icon = gtk::Image::from_icon_name(match stream.source {
                LiveStreamSource::ScreenShare => "video-display-symbolic",
                LiveStreamSource::Whip => "network-wireless-symbolic",
            });
            icon.set_halign(gtk::Align::Center);
            icon.set_hexpand(true);
            icon_box.append(&icon);

            let title_str = stream
                .title
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(&stream.participant_identity);
            let title = gtk::Label::new(Some(title_str));
            title.add_css_class("heading");
            title.set_xalign(0.0);
            title.set_ellipsize(gtk::pango::EllipsizeMode::End);

            let preset_str = stream.preset.map(|p| p.display_label()).unwrap_or("live");
            let sub = gtk::Label::new(Some(&format!(
                "{} · {}",
                match stream.source {
                    LiveStreamSource::ScreenShare => "Screen",
                    LiveStreamSource::Whip => "WHIP",
                },
                preset_str
            )));
            sub.add_css_class("dim-label");
            sub.add_css_class("caption");
            sub.set_xalign(0.0);

            let labels = gtk::Box::new(gtk::Orientation::Vertical, 2);
            labels.set_valign(gtk::Align::Center);
            labels.append(&title);
            labels.append(&sub);

            let target_sid = stream
                .track_sid
                .clone()
                .unwrap_or_else(|| stream.stream_id.clone());
            let watch_btn = gtk::Button::with_label("Watch");
            watch_btn.set_valign(gtk::Align::Center);
            watch_btn.update_property(&[gtk::accessible::Property::Label(&format!(
                "Watch {title_str}"
            ))]);
            let cb = Rc::clone(&self.on_action);
            watch_btn.connect_clicked(move |_| {
                cb(LiveStageAction::WatchStream(target_sid.clone()));
            });

            card.append(&icon_box);
            card.append(&labels);
            card.append(&watch_btn);
            self.shelf_cards_box.append(&card);
        }
    }

    fn rebuild_thumbnails(
        &self,
        streams: &[&LiveStream],
        focused_sid: &str,
        subscribed_ids: &[String],
    ) {
        while let Some(child) = self.thumbs_box.first_child() {
            self.thumbs_box.remove(&child);
        }
        for stream in streams {
            let sid = stream
                .track_sid
                .clone()
                .unwrap_or_else(|| stream.stream_id.clone());
            let is_focused = sid == focused_sid;
            let is_sub = subscribed_ids.iter().any(|s| s == &sid);
            let title_str = stream
                .title
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(&stream.participant_identity);

            let btn = gtk::Button::new();
            btn.add_css_class("mumbo-live-thumb");
            if is_focused {
                btn.add_css_class("focused");
            }
            btn.update_property(&[gtk::accessible::Property::Label(&format!(
                "{} {title_str}",
                if is_sub { "Focus" } else { "Watch" }
            ))]);

            let inner = gtk::Box::new(gtk::Orientation::Vertical, 4);
            inner.set_valign(gtk::Align::Fill);
            let top = gtk::Box::new(gtk::Orientation::Vertical, 2);
            top.set_vexpand(true);
            top.set_valign(gtk::Align::Center);
            let icon = gtk::Image::from_icon_name(match stream.source {
                LiveStreamSource::ScreenShare => "video-display-symbolic",
                LiveStreamSource::Whip => "network-wireless-symbolic",
            });
            let hint = gtk::Label::new(Some(if is_focused {
                "Watching"
            } else if is_sub {
                "Switch"
            } else {
                "Watch"
            }));
            hint.add_css_class("caption");
            hint.set_opacity(0.8);
            top.append(&icon);
            top.append(&hint);

            let cap = gtk::Label::new(Some(&format!(
                "{} {title_str}",
                stream.source.badge_label()
            )));
            cap.add_css_class("mumbo-live-thumb-caption");
            cap.set_ellipsize(gtk::pango::EllipsizeMode::End);

            inner.append(&top);
            inner.append(&cap);
            btn.set_child(Some(&inner));

            let cb = Rc::clone(&self.on_action);
            let sid_clone = sid.clone();
            btn.connect_clicked(move |_| {
                if is_sub {
                    cb(LiveStageAction::FocusStream(sid_clone.clone()));
                } else {
                    cb(LiveStageAction::WatchStream(sid_clone.clone()));
                }
            });
            self.thumbs_box.append(&btn);
        }
    }
}

/// Callback interface used by [`GoLiveDialog`] so network calls stay off the
/// GTK main thread and secret cleanup happens cleanly.
pub(crate) struct GoLiveCallbacks {
    pub(crate) on_toggle_screen_share: Rc<dyn Fn(bool, String)>,
    pub(crate) on_create_whip: Rc<dyn Fn(CreateWhipIngressRequest, LiveStreamPreset)>,
    pub(crate) on_stop_whip: Rc<dyn Fn()>,
    pub(crate) on_reset_whip: Rc<dyn Fn(LiveStreamPreset)>,
    pub(crate) on_wipe_on_close: Rc<dyn Fn()>,
    pub(crate) on_mark_key_copied: Rc<dyn Fn()>,
}

#[derive(Clone)]
pub(crate) struct GoLiveDialog {
    pub(crate) window: adw::Window,
    subtitle_label: gtk::Label,
    split_badge: gtk::Box,
    split_badge_label: gtk::Label,
    active_pill_label: gtk::Label,
    tab_quick: gtk::ToggleButton,
    tab_whip: gtk::ToggleButton,
    stack: gtk::Stack,
    // Quick share tab
    share_toggle_btn: gtk::Button,
    preset_720: gtk::ToggleButton,
    preset_1080: gtk::ToggleButton,
    cursor_check: gtk::CheckButton,
    // WHIP tab
    whip_e2ee_banner: gtk::Box,
    whip_idle_box: gtk::Box,
    whip_active_box: gtk::Box,
    whip_preset_bypass: gtk::ToggleButton,
    whip_preset_720: gtk::ToggleButton,
    whip_preset_1080: gtk::ToggleButton,
    whip_title_entry: gtk::Entry,
    whip_password_entry: gtk::PasswordEntry,
    whip_create_btn: gtk::Button,
    whip_ready_preset_label: gtk::Label,
    whip_url_entry: gtk::Entry,
    whip_key_entry: gtk::Entry,
    whip_reveal_btn: gtk::ToggleButton,
    whip_expiry_label: gtk::Label,
    error_label: gtk::Label,
    callbacks: Rc<GoLiveCallbacks>,
    syncing_state: Rc<Cell<bool>>,
    is_sharing: Rc<Cell<bool>>,
}

impl GoLiveDialog {
    pub(crate) fn new(parent: &adw::ApplicationWindow, callbacks: GoLiveCallbacks) -> Self {
        let callbacks = Rc::new(callbacks);
        let syncing_state = Rc::new(Cell::new(false));
        let is_sharing = Rc::new(Cell::new(false));

        let window = adw::Window::builder()
            .transient_for(parent)
            .modal(true)
            .title("Go Live")
            .default_width(480)
            .default_height(540)
            .build();
        window.add_css_class("mumbo-glass-dialog");
        sync_go_live_appearance(&window, parent);

        // Header bar area (matching Apple GoLiveSheetView 480x540 layout)
        let header_icon = gtk::Image::from_icon_name("network-wireless-symbolic");
        header_icon.set_pixel_size(22);
        let header_title = gtk::Label::new(Some("Go Live"));
        header_title.add_css_class("title-4");
        header_title.set_xalign(0.0);
        let subtitle_label = gtk::Label::new(Some("Broadcasting to channel"));
        subtitle_label.add_css_class("dim-label");
        subtitle_label.add_css_class("caption");
        subtitle_label.set_xalign(0.0);
        let header_labels = gtk::Box::new(gtk::Orientation::Vertical, 1);
        header_labels.set_hexpand(true);
        header_labels.append(&header_title);
        header_labels.append(&subtitle_label);

        let split_badge_icon = gtk::Image::from_icon_name("media-playlist-shuffle-symbolic");
        split_badge_icon.set_pixel_size(10);
        let split_badge_label = gtk::Label::new(Some("Stream · Split"));
        let split_badge = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        split_badge.add_css_class("mumbo-split-badge");
        split_badge.set_valign(gtk::Align::Center);
        split_badge.append(&split_badge_icon);
        split_badge.append(&split_badge_label);
        split_badge.set_visible(false);

        let active_pill_label = gtk::Label::new(Some("0/2 active"));
        active_pill_label.add_css_class("mumbo-pill");
        active_pill_label.add_css_class("caption");
        active_pill_label.add_css_class("numeric");
        active_pill_label.set_valign(gtk::Align::Center);

        let header = gtk::Box::new(gtk::Orientation::Horizontal, 10);
        header.set_margin_start(18);
        header.set_margin_end(18);
        header.set_margin_top(16);
        header.set_margin_bottom(12);
        header.append(&header_icon);
        header.append(&header_labels);
        header.append(&split_badge);
        header.append(&active_pill_label);

        // Segmented tabs: Quick Share / WHIP Stream
        let tab_quick = gtk::ToggleButton::with_label("Quick Share");
        tab_quick.add_css_class("flat");
        tab_quick.add_css_class("mumbo-golive-tab");
        tab_quick.set_active(true);
        tab_quick.set_hexpand(true);

        let tab_whip = gtk::ToggleButton::with_label("WHIP Stream");
        tab_whip.add_css_class("flat");
        tab_whip.add_css_class("mumbo-golive-tab");
        tab_whip.set_group(Some(&tab_quick));
        tab_whip.set_hexpand(true);

        let tab_bar = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        tab_bar.add_css_class("mumbo-golive-segmented");
        tab_bar.set_homogeneous(true);
        tab_bar.set_margin_start(18);
        tab_bar.set_margin_end(18);
        tab_bar.append(&tab_quick);
        tab_bar.append(&tab_whip);

        // --- Quick Share tab ---
        let e2ee_ok_label = gtk::Label::new(Some("End-to-End Encryption (SFrame) Compatible"));
        e2ee_ok_label.set_xalign(0.0);
        let e2ee_ok_icon = gtk::Image::from_icon_name("security-high-symbolic");
        let e2ee_ok_box = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        e2ee_ok_box.add_css_class("mumbo-golive-e2ee-ok");
        e2ee_ok_box.append(&e2ee_ok_icon);
        e2ee_ok_box.append(&e2ee_ok_label);

        let preset_heading = gtk::Label::new(Some("Quality Preset"));
        preset_heading.add_css_class("heading");
        preset_heading.set_xalign(0.0);

        let preset_720 = gtk::ToggleButton::with_label("720p · 30 fps");
        preset_720.add_css_class("flat");
        preset_720.add_css_class("mumbo-golive-tab");
        preset_720.set_active(true);
        let preset_1080 = gtk::ToggleButton::with_label("1080p · 60 fps");
        preset_1080.add_css_class("flat");
        preset_1080.add_css_class("mumbo-golive-tab");
        preset_1080.set_group(Some(&preset_720));

        let preset_bar = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        preset_bar.add_css_class("mumbo-golive-segmented");
        preset_bar.set_homogeneous(true);
        preset_bar.append(&preset_720);
        preset_bar.append(&preset_1080);

        let opts_card = gtk::Box::new(gtk::Orientation::Vertical, 8);
        opts_card.add_css_class("mumbo-golive-card");
        let cursor_check = gtk::CheckButton::with_label("Show Cursor");
        cursor_check.set_active(true);
        let echo_note = gtk::Label::new(Some(
            "Direct Track 1 capture stays inside your room's SFrame E2EE boundary.",
        ));
        echo_note.add_css_class("dim-label");
        echo_note.add_css_class("caption");
        echo_note.set_xalign(0.0);
        echo_note.set_wrap(true);
        opts_card.append(&cursor_check);
        opts_card.append(&echo_note);

        let share_toggle_btn = gtk::Button::with_label("Start Sharing");
        share_toggle_btn.add_css_class("suggested-action");
        share_toggle_btn.add_css_class("pill");

        let quick_page = gtk::Box::new(gtk::Orientation::Vertical, 14);
        quick_page.set_margin_start(18);
        quick_page.set_margin_end(18);
        quick_page.set_margin_top(14);
        quick_page.set_margin_bottom(12);
        quick_page.append(&e2ee_ok_box);
        quick_page.append(&preset_heading);
        quick_page.append(&preset_bar);
        quick_page.append(&opts_card);
        quick_page.append(&share_toggle_btn);

        // --- WHIP Stream tab ---
        let e2ee_warn_title = gtk::Label::new(Some("Disabled in E2EE Channel"));
        e2ee_warn_title.add_css_class("heading");
        e2ee_warn_title.set_xalign(0.0);
        let e2ee_warn_body = gtk::Label::new(Some(
            "WHIP ingest is unavailable in end-to-end encrypted channels. Use Quick Share instead.",
        ));
        e2ee_warn_body.add_css_class("caption");
        e2ee_warn_body.set_xalign(0.0);
        e2ee_warn_body.set_wrap(true);
        let switch_to_quick_btn = gtk::Button::with_label("Switch to Quick Share");
        switch_to_quick_btn.set_halign(gtk::Align::Start);
        let whip_e2ee_banner = gtk::Box::new(gtk::Orientation::Vertical, 8);
        whip_e2ee_banner.add_css_class("mumbo-golive-e2ee-warn");
        whip_e2ee_banner.append(&e2ee_warn_title);
        whip_e2ee_banner.append(&e2ee_warn_body);
        whip_e2ee_banner.append(&switch_to_quick_btn);
        whip_e2ee_banner.set_visible(false);

        // WHIP idle creation form
        let whip_preset_lbl = gtk::Label::new(Some("Ingress Preset"));
        whip_preset_lbl.add_css_class("heading");
        whip_preset_lbl.set_xalign(0.0);

        let whip_preset_bypass = gtk::ToggleButton::with_label("Bypass");
        whip_preset_bypass.add_css_class("flat");
        whip_preset_bypass.add_css_class("mumbo-golive-tab");
        whip_preset_bypass.set_active(true);
        let whip_preset_720 = gtk::ToggleButton::with_label("720p30");
        whip_preset_720.add_css_class("flat");
        whip_preset_720.add_css_class("mumbo-golive-tab");
        whip_preset_720.set_group(Some(&whip_preset_bypass));
        let whip_preset_1080 = gtk::ToggleButton::with_label("1080p60");
        whip_preset_1080.add_css_class("flat");
        whip_preset_1080.add_css_class("mumbo-golive-tab");
        whip_preset_1080.set_group(Some(&whip_preset_bypass));

        let whip_preset_bar = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        whip_preset_bar.add_css_class("mumbo-golive-segmented");
        whip_preset_bar.set_homogeneous(true);
        whip_preset_bar.append(&whip_preset_bypass);
        whip_preset_bar.append(&whip_preset_720);
        whip_preset_bar.append(&whip_preset_1080);

        let whip_title_entry = gtk::Entry::new();
        whip_title_entry.set_placeholder_text(Some("Stream title (optional, max 128 chars)"));
        let whip_password_entry = gtk::PasswordEntry::new();
        whip_password_entry.set_show_peek_icon(true);
        whip_password_entry.set_placeholder_text(Some("Channel password (if protected)"));

        let whip_create_btn = gtk::Button::with_label("Create WHIP Stream");
        whip_create_btn.add_css_class("suggested-action");
        whip_create_btn.add_css_class("pill");

        let whip_idle_box = gtk::Box::new(gtk::Orientation::Vertical, 10);
        whip_idle_box.add_css_class("mumbo-golive-card");
        whip_idle_box.append(&whip_preset_lbl);
        whip_idle_box.append(&whip_preset_bar);
        whip_idle_box.append(&whip_title_entry);
        whip_idle_box.append(&whip_password_entry);
        whip_idle_box.append(&whip_create_btn);

        // WHIP active secret card (masked by default; cleared on close/stop/reset)
        let ready_hdr = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let ready_lbl = gtk::Label::new(Some("WHIP Endpoint Ready"));
        ready_lbl.add_css_class("heading");
        ready_lbl.set_xalign(0.0);
        ready_lbl.set_hexpand(true);
        let whip_ready_preset_label = gtk::Label::new(Some("Bypass"));
        whip_ready_preset_label.add_css_class("mumbo-pill");
        whip_ready_preset_label.add_css_class("caption");
        ready_hdr.append(&ready_lbl);
        ready_hdr.append(&whip_ready_preset_label);

        let url_hdr = gtk::Label::new(Some("WHIP Server URL"));
        url_hdr.add_css_class("caption");
        url_hdr.add_css_class("heading");
        url_hdr.set_xalign(0.0);

        let whip_url_entry = gtk::Entry::new();
        whip_url_entry.set_editable(false);
        whip_url_entry.set_hexpand(true);
        let copy_url_btn = gtk::Button::with_label("Copy");
        copy_url_btn.update_property(&[gtk::accessible::Property::Label("Copy WHIP server URL")]);
        let url_row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        url_row.append(&whip_url_entry);
        url_row.append(&copy_url_btn);

        let key_hdr_row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        let key_hdr = gtk::Label::new(Some("One-Time Stream Key"));
        key_hdr.add_css_class("caption");
        key_hdr.add_css_class("heading");
        key_hdr.set_xalign(0.0);
        key_hdr.set_hexpand(true);
        let cleared_note = gtk::Label::new(Some("Cleared on close"));
        cleared_note.add_css_class("mumbo-golive-orange-note");
        key_hdr_row.append(&key_hdr);
        key_hdr_row.append(&cleared_note);

        let whip_key_entry = gtk::Entry::new();
        whip_key_entry.set_editable(false);
        whip_key_entry.set_visibility(false);
        whip_key_entry.set_invisible_char(Some('•'));
        whip_key_entry.set_hexpand(true);

        let whip_reveal_btn = gtk::ToggleButton::new();
        whip_reveal_btn.set_icon_name("view-reveal-symbolic");
        whip_reveal_btn.set_tooltip_text(Some("Reveal stream key"));
        whip_reveal_btn.update_property(&[gtk::accessible::Property::Label("Reveal stream key")]);

        let copy_key_btn = gtk::Button::with_label("Copy");
        copy_key_btn.update_property(&[gtk::accessible::Property::Label("Copy stream key")]);

        let key_row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        key_row.append(&whip_key_entry);
        key_row.append(&whip_reveal_btn);
        key_row.append(&copy_key_btn);

        let whip_expiry_label = gtk::Label::new(Some("Auto-expires if idle after 15m."));
        whip_expiry_label.add_css_class("dim-label");
        whip_expiry_label.add_css_class("caption");
        whip_expiry_label.set_xalign(0.0);

        let reset_btn = gtk::Button::with_label("Reset Key");
        let stop_btn = gtk::Button::with_label("Stop Stream");
        stop_btn.add_css_class("mumbo-golive-stop");
        let actions_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        actions_row.set_homogeneous(true);
        actions_row.append(&reset_btn);
        actions_row.append(&stop_btn);

        let whip_active_box = gtk::Box::new(gtk::Orientation::Vertical, 10);
        whip_active_box.add_css_class("mumbo-golive-card");
        whip_active_box.append(&ready_hdr);
        whip_active_box.append(&url_hdr);
        whip_active_box.append(&url_row);
        whip_active_box.append(&key_hdr_row);
        whip_active_box.append(&key_row);
        whip_active_box.append(&whip_expiry_label);
        whip_active_box.append(&actions_row);
        whip_active_box.set_visible(false);

        let obs_card = gtk::Box::new(gtk::Orientation::Vertical, 4);
        obs_card.add_css_class("mumbo-golive-card");
        let obs_title = gtk::Label::new(Some("OBS 30+ / FFmpeg Quick Setup"));
        obs_title.add_css_class("caption");
        obs_title.add_css_class("heading");
        obs_title.set_xalign(0.0);
        let obs_body = gtk::Label::new(Some(
            "In OBS → Settings → Stream, choose Service: WHIP, paste the WHIP Server URL and Bearer Token (Stream Key). Turn B-frames off for lowest latency.",
        ));
        obs_body.add_css_class("dim-label");
        obs_body.add_css_class("caption");
        obs_body.set_xalign(0.0);
        obs_body.set_wrap(true);
        obs_card.append(&obs_title);
        obs_card.append(&obs_body);

        let whip_page = gtk::Box::new(gtk::Orientation::Vertical, 12);
        whip_page.set_margin_start(18);
        whip_page.set_margin_end(18);
        whip_page.set_margin_top(14);
        whip_page.set_margin_bottom(12);
        whip_page.append(&whip_e2ee_banner);
        whip_page.append(&whip_idle_box);
        whip_page.append(&whip_active_box);
        whip_page.append(&obs_card);

        let stack = gtk::Stack::new();
        stack.add_named(&quick_page, Some("quick"));
        stack.add_named(&whip_page, Some("whip"));
        stack.set_visible_child_name("quick");
        stack.set_vexpand(true);

        let error_label = gtk::Label::new(None);
        error_label.add_css_class("mumbo-golive-error");
        error_label.set_margin_start(18);
        error_label.set_margin_end(18);
        error_label.set_xalign(0.0);
        error_label.set_wrap(true);
        error_label.set_visible(false);

        // Footer
        let footer_note = gtk::Label::new(Some("Stream keys are never saved to disk or logs."));
        footer_note.add_css_class("dim-label");
        footer_note.add_css_class("caption");
        footer_note.set_xalign(0.0);
        footer_note.set_hexpand(true);
        let done_btn = gtk::Button::with_label("Done");
        let footer = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        footer.set_margin_start(18);
        footer.set_margin_end(18);
        footer.set_margin_top(10);
        footer.set_margin_bottom(14);
        footer.append(&footer_note);
        footer.append(&done_btn);

        let scroll = gtk::ScrolledWindow::new();
        scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
        scroll.set_vexpand(true);
        scroll.set_child(Some(&stack));

        let root = gtk::Box::new(gtk::Orientation::Vertical, 0);
        root.append(&header);
        root.append(&tab_bar);
        root.append(&scroll);
        root.append(&error_label);
        root.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        root.append(&footer);

        window.set_content(Some(&root));

        // Wire tab switching
        {
            let st = stack.clone();
            tab_quick.connect_toggled(move |btn| {
                if btn.is_active() {
                    st.set_visible_child_name("quick");
                }
            });
        }
        {
            let st = stack.clone();
            tab_whip.connect_toggled(move |btn| {
                if btn.is_active() {
                    st.set_visible_child_name("whip");
                }
            });
        }
        {
            let tq = tab_quick.clone();
            switch_to_quick_btn.connect_clicked(move |_| {
                tq.set_active(true);
            });
        }

        // Quick Share toggle
        {
            let cb = Rc::clone(&callbacks);
            let p1080 = preset_1080.clone();
            let cursor = cursor_check.clone();
            let sharing = Rc::clone(&is_sharing);
            share_toggle_btn.connect_clicked(move |_| {
                let enable = !sharing.get();
                let preset = if p1080.is_active() {
                    "1080p60"
                } else {
                    "720p30"
                };
                let json = format!(
                    r#"{{"preset":"{preset}","include_cursor":{}}}"#,
                    cursor.is_active()
                );
                (cb.on_toggle_screen_share)(enable, json);
            });
        }

        // WHIP create
        {
            let cb = Rc::clone(&callbacks);
            let p720 = whip_preset_720.clone();
            let p1080 = whip_preset_1080.clone();
            let title_e = whip_title_entry.clone();
            let pw_e = whip_password_entry.clone();
            whip_create_btn.connect_clicked(move |_| {
                let preset = if p1080.is_active() {
                    LiveStreamPreset::P1080Fps60
                } else if p720.is_active() {
                    LiveStreamPreset::P720Fps30
                } else {
                    LiveStreamPreset::Bypass
                };
                let title_txt = title_e.text().trim().to_string();
                let pw_txt = pw_e.text().to_string();
                let req = CreateWhipIngressRequest {
                    title: (!title_txt.is_empty()).then_some(title_txt),
                    preset: Some(preset),
                    password: (!pw_txt.is_empty()).then_some(pw_txt),
                };
                // Immediately clear password widget buffer after reading.
                pw_e.set_text("");
                (cb.on_create_whip)(req, preset);
            });
        }

        // Reveal / Copy URL / Copy Key
        {
            let ke = whip_key_entry.clone();
            whip_reveal_btn.connect_toggled(move |btn| {
                ke.set_visibility(btn.is_active());
            });
        }
        {
            let ue = whip_url_entry.clone();
            copy_url_btn.connect_clicked(move |btn| {
                let text = ue.text().to_string();
                if !text.is_empty() {
                    btn.clipboard().set_text(&text);
                }
            });
        }
        {
            let ke = whip_key_entry.clone();
            let cb = Rc::clone(&callbacks);
            copy_key_btn.connect_clicked(move |btn| {
                let text = ke.text().to_string();
                if !text.is_empty() {
                    btn.clipboard().set_text(&text);
                    (cb.on_mark_key_copied)();
                }
            });
        }

        // Reset & Stop wipe buffers immediately
        {
            let cb = Rc::clone(&callbacks);
            let ke = whip_key_entry.clone();
            let ue = whip_url_entry.clone();
            let rev = whip_reveal_btn.clone();
            let p720 = whip_preset_720.clone();
            let p1080 = whip_preset_1080.clone();
            reset_btn.connect_clicked(move |_| {
                wipe_entry(&ke);
                wipe_entry(&ue);
                rev.set_active(false);
                let preset = if p1080.is_active() {
                    LiveStreamPreset::P1080Fps60
                } else if p720.is_active() {
                    LiveStreamPreset::P720Fps30
                } else {
                    LiveStreamPreset::Bypass
                };
                (cb.on_reset_whip)(preset);
            });
        }
        {
            let cb = Rc::clone(&callbacks);
            let ke = whip_key_entry.clone();
            let ue = whip_url_entry.clone();
            let rev = whip_reveal_btn.clone();
            stop_btn.connect_clicked(move |_| {
                wipe_entry(&ke);
                wipe_entry(&ue);
                rev.set_active(false);
                (cb.on_stop_whip)();
            });
        }

        // Wipe secrets on both Done click and window close-request.
        {
            let win = window.clone();
            done_btn.connect_clicked(move |_| {
                win.close();
            });
        }
        {
            let cb = Rc::clone(&callbacks);
            let ke = whip_key_entry.clone();
            let ue = whip_url_entry.clone();
            let pw = whip_password_entry.clone();
            let rev = whip_reveal_btn.clone();
            window.connect_close_request(move |_| {
                wipe_entry(&ke);
                wipe_entry(&ue);
                pw.set_text("");
                rev.set_active(false);
                (cb.on_wipe_on_close)();
                glib::Propagation::Proceed
            });
        }

        Self {
            window,
            subtitle_label,
            split_badge,
            split_badge_label,
            active_pill_label,
            tab_quick,
            tab_whip,
            stack,
            share_toggle_btn,
            preset_720,
            preset_1080,
            cursor_check,
            whip_e2ee_banner,
            whip_idle_box,
            whip_active_box,
            whip_preset_bypass,
            whip_preset_720,
            whip_preset_1080,
            whip_title_entry,
            whip_password_entry,
            whip_create_btn,
            whip_ready_preset_label,
            whip_url_entry,
            whip_key_entry,
            whip_reveal_btn,
            whip_expiry_label,
            error_label,
            callbacks,
            syncing_state,
            is_sharing,
        }
    }

    pub(crate) fn present(&self) {
        if let Some(parent) = self.window.transient_for() {
            sync_go_live_appearance(&self.window, &parent);
        }
        self.window.present();
    }

    /// Synchronizes the open dialog with `snapshot` and any in-memory
    /// `EphemeralWhipSession` pulled directly from `session`.
    pub(crate) fn sync_from_session(
        &self,
        snapshot: &SessionSnapshot,
        session: &Arc<Mutex<MumboSessionState>>,
    ) {
        if let Some(parent) = self.window.transient_for() {
            sync_go_live_appearance(&self.window, &parent);
        }
        self.syncing_state.set(true);
        let ch_id = snapshot
            .active_channel_id
            .as_deref()
            .or(snapshot.selected_channel_id.as_deref())
            .unwrap_or("");
        let ch_name = snapshot
            .flat_channels
            .iter()
            .find(|e| e.channel.id == ch_id)
            .map(|e| e.channel.name.as_str())
            .unwrap_or(ch_id);
        let is_e2ee = !ch_id.is_empty() && snapshot.channel_is_e2ee(ch_id);
        let whip_ok = !ch_id.is_empty() && snapshot.channel_whip_available(ch_id);
        let max_streams = snapshot
            .live_config_by_channel
            .get(ch_id)
            .map(|c| c.max_concurrent_streams)
            .unwrap_or(MAX_CONCURRENT_SUBSCRIBED_VIDEO_TRACKS);
        let active_count = snapshot.channel_live_count(ch_id);

        self.subtitle_label.set_text(&if is_e2ee {
            format!("Broadcasting to #{ch_name} (E2EE)")
        } else {
            format!("Broadcasting to #{ch_name}")
        });
        self.active_pill_label
            .set_text(&format!("{active_count}/{max_streams} active"));
        if !ch_id.is_empty() {
            if let Some(split_lbl) = snapshot.split_node_badge_label(ch_id) {
                self.split_badge_label.set_text(&split_lbl);
                self.split_badge.set_visible(true);
            } else {
                self.split_badge.set_visible(false);
            }
        } else {
            self.split_badge.set_visible(false);
        }

        // Quick Share state
        let LiveTracksSnapshot {
            local_screen_share, ..
        } = &snapshot.live_tracks;
        self.is_sharing.set(local_screen_share.enabled);
        if local_screen_share.enabled {
            self.share_toggle_btn.set_label("Stop Sharing");
            self.share_toggle_btn.remove_css_class("suggested-action");
            self.share_toggle_btn.add_css_class("mumbo-golive-stop");
        } else {
            self.share_toggle_btn.set_label("Start Sharing");
            self.share_toggle_btn.remove_css_class("mumbo-golive-stop");
            self.share_toggle_btn.add_css_class("suggested-action");
        }

        // WHIP E2EE guard + secret card
        self.whip_e2ee_banner.set_visible(is_e2ee);
        if is_e2ee {
            self.whip_idle_box.set_visible(false);
            self.whip_active_box.set_visible(false);
            self.whip_create_btn.set_sensitive(false);
            wipe_entry(&self.whip_key_entry);
            wipe_entry(&self.whip_url_entry);
        } else {
            let whip_data = session.try_lock().ok().and_then(|g| {
                g.ephemeral_whip_session().map(|s| {
                    (
                        s.whip_url().to_string(),
                        s.stream_key().to_string(),
                        s.preset,
                        s.idle_expires_at.clone(),
                    )
                })
            });
            if let Some((mut url, mut key, preset, expires)) = whip_data {
                self.whip_idle_box.set_visible(false);
                self.whip_active_box.set_visible(true);
                self.whip_ready_preset_label
                    .set_text(preset.display_label());
                if self.whip_url_entry.text().as_str() != url.as_str() {
                    self.whip_url_entry.set_text(&url);
                }
                if self.whip_key_entry.text().as_str() != key.as_str() {
                    self.whip_key_entry.set_text(&key);
                }
                if let Some(exp) = expires {
                    self.whip_expiry_label
                        .set_text(&format!("Idle auto-expiry: {exp}"));
                } else {
                    self.whip_expiry_label
                        .set_text("Auto-expires if idle after 15m.");
                }
                // Zeroize temporary UI-sync copies immediately.
                mumbo_voice::zeroize_string(&mut url);
                mumbo_voice::zeroize_string(&mut key);
            } else {
                self.whip_active_box.set_visible(false);
                self.whip_idle_box.set_visible(true);
                self.whip_create_btn.set_sensitive(whip_ok);
                wipe_entry(&self.whip_key_entry);
                wipe_entry(&self.whip_url_entry);
            }
        }

        if let Some(err) = snapshot.live_error.as_deref().filter(|s| !s.is_empty()) {
            self.error_label.set_text(err);
            self.error_label.set_visible(true);
        } else {
            self.error_label.set_visible(false);
        }

        // Keep references alive cleanly without dead_code warnings.
        let _ = (
            &self.tab_quick,
            &self.tab_whip,
            &self.stack,
            &self.preset_720,
            &self.preset_1080,
            &self.cursor_check,
            &self.whip_preset_bypass,
            &self.whip_preset_720,
            &self.whip_preset_1080,
            &self.whip_title_entry,
            &self.whip_password_entry,
            &self.whip_reveal_btn,
            &self.callbacks,
        );
        self.syncing_state.set(false);
    }
}

fn sync_go_live_appearance<W: IsA<gtk::Widget>>(dialog: &adw::Window, parent: &W) {
    let is_dark = if parent.has_css_class("mumbo-dark") {
        true
    } else if parent.has_css_class("mumbo-light") {
        false
    } else {
        adw::StyleManager::default().is_dark()
    };
    if is_dark {
        dialog.remove_css_class("mumbo-light");
        dialog.add_css_class("mumbo-dark");
    } else {
        dialog.remove_css_class("mumbo-dark");
        dialog.add_css_class("mumbo-light");
    }
}

fn stat_cell(key: &str, value_label: &gtk::Label) -> gtk::Box {
    let k = gtk::Label::new(Some(key));
    k.add_css_class("mumbo-live-stats-key");
    k.set_xalign(0.0);
    value_label.add_css_class("mumbo-live-stats-val");
    value_label.set_xalign(0.0);
    let col = gtk::Box::new(gtk::Orientation::Vertical, 1);
    col.append(&k);
    col.append(value_label);
    col
}

fn wipe_entry(entry: &gtk::Entry) {
    entry.set_text("");
    entry.set_visibility(false);
}

/// Convenience helper for mapping `crate::api::ApiError` inside `views.rs`.
pub(crate) fn format_whip_error(err: &crate::api::ApiError) -> String {
    map_live_api_error(err)
}
