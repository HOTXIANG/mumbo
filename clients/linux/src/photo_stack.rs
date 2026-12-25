//! GTK4 frameless single-image card and fanned iMessage Photo Stack widget
//! replicating `clients/apple/Sources/MumboUI/IMessagePhotoStackView.swift`
//! (`docs/ui-reference/imessage-chat/README.md`).
//!
//! Features:
//! - Single image: frameless edge-to-edge card preserving true aspect ratio
//!   (`INLINE_IMAGE_MAX_WIDTH × INLINE_IMAGE_MAX_HEIGHT`, `min_tap = 44px`),
//!   `16px` corner radius, and razor-thin `0.75px` inner stroke.
//! - 2+ images: default fanned Photo Stack (`±3°–6°` alternating rotation via
//!   `gsk::Transform` inside `gtk::Fixed`, depth shadow, capped at 4 visible
//!   layers), dark frosted `1 / N` badge, one-click `Stack` ↔ `Grid` toggle,
//!   drag/scroll/`←`/`→`/hover-chevron card cycling, and click or `Space`
//!   opening `present_gallery` with all sibling IDs and originating widget bounds.

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::{mpsc, Arc, Mutex};
use std::time::Duration;

use gtk4 as gtk;
use gtk4::prelude::*;
use gtk4::{gdk, glib, graphene, gsk};

use crate::api::MumboApiClient;
use crate::attachments::{
    compute_aspect_fit_dimensions, sanitize_original_download_error, AttachmentCache,
    AttachmentResponse, AttachmentVariant, OriginalDownloadState, OriginalDownloadStateChange,
    OriginalDownloaderFn, QuickLookOpenGate, IMAGE_MIN_TAP_SIZE, INLINE_IMAGE_MAX_HEIGHT,
    INLINE_IMAGE_MAX_WIDTH,
};
use crate::chat_presentation::{
    classify_photo_stack_drag, decide_quick_look_key_action, PhotoStackDragLock, PhotoStackMode,
    PhotoStackState, QuickLookKeyAction, PHOTO_STACK_CARD_MAX_HEIGHT, PHOTO_STACK_CARD_MAX_WIDTH,
    PHOTO_STACK_GRID_SPACING, PHOTO_STACK_GRID_TILE_HEIGHT, PHOTO_STACK_GRID_TILE_WIDTH,
    PHOTO_STACK_H_MARGIN, PHOTO_STACK_MAX_VISIBLE_LAYERS, PHOTO_STACK_SWIPE_THRESHOLD_PX,
    PHOTO_STACK_V_MARGIN,
};
use crate::image_gallery::{fetch_attachment_async, texture_from_bytes};

/// Builds a shared, zero-secret [`OriginalDownloaderFn`] backed by `MumboApiClient`.
pub fn make_original_downloader(
    api_client: Option<MumboApiClient>,
    bearer_token: Option<String>,
) -> OriginalDownloaderFn {
    Arc::new(move |attachment_id, if_none_match| {
        let client = api_client
            .as_ref()
            .ok_or_else(|| "Unable to reach server".to_string())?;
        let token = bearer_token
            .as_deref()
            .ok_or_else(|| "Download failed".to_string())?;
        client
            .download_attachment(
                token,
                attachment_id,
                AttachmentVariant::Original,
                if_none_match,
            )
            .map_err(|err| sanitize_original_download_error(&err.to_string()))
    })
}

#[derive(Clone)]
struct OriginalBadgeWidgets {
    downloading_pill: gtk::Box,
    downloading_spinner: gtk::Spinner,
    retry_button: gtk::Button,
}

#[derive(Clone)]
struct OriginalBadgeWeak {
    downloading_pill: glib::WeakRef<gtk::Box>,
    downloading_spinner: glib::WeakRef<gtk::Spinner>,
    retry_button: glib::WeakRef<gtk::Button>,
}

impl OriginalBadgeWidgets {
    fn downgrade(&self) -> OriginalBadgeWeak {
        OriginalBadgeWeak {
            downloading_pill: self.downloading_pill.downgrade(),
            downloading_spinner: self.downloading_spinner.downgrade(),
            retry_button: self.retry_button.downgrade(),
        }
    }
}

/// Builds **non-nested** sibling overlays for `.original` download status:
/// - `Idle` -> both hidden (NO perpetual spinner on LRU eviction!)
/// - `Downloading` -> dark-frosted pill (`rgba(0,0,0,0.46)`, `0.75px` border, white spinner + `"Downloading…"`)
/// - `Failed` -> red-tinted frosted button (`rgba(215,0,21,0.82)`, white icon + `"Retry"`)
/// - `Ready` -> both hidden
fn build_original_status_badges(
    compact: bool,
    margin_end: i32,
    margin_bottom: i32,
) -> OriginalBadgeWidgets {
    let downloading_pill = gtk::Box::new(gtk::Orientation::Horizontal, if compact { 4 } else { 5 });
    downloading_pill.add_css_class("mumbo-original-downloading-badge");
    if compact {
        downloading_pill.add_css_class("mumbo-original-downloading-badge-compact");
    }
    downloading_pill.set_can_target(false);
    downloading_pill.set_halign(gtk::Align::End);
    downloading_pill.set_valign(gtk::Align::End);
    downloading_pill.set_margin_end(margin_end);
    downloading_pill.set_margin_bottom(margin_bottom);
    downloading_pill.set_visible(false);

    let downloading_spinner = gtk::Spinner::new();
    downloading_spinner.add_css_class("mumbo-original-badge-spinner");
    downloading_spinner.set_size_request(12, 12);
    downloading_spinner.set_valign(gtk::Align::Center);

    let downloading_label = gtk::Label::new(Some("Downloading\u{2026}"));
    downloading_label.set_valign(gtk::Align::Center);
    downloading_label.set_single_line_mode(true);
    downloading_pill.append(&downloading_spinner);
    downloading_pill.append(&downloading_label);

    let retry_button = gtk::Button::new();
    retry_button.add_css_class("mumbo-original-retry-btn");
    if compact {
        retry_button.add_css_class("mumbo-original-retry-btn-compact");
    }
    retry_button.add_css_class("flat");
    retry_button.set_focusable(true);
    retry_button.set_halign(gtk::Align::End);
    retry_button.set_valign(gtk::Align::End);
    retry_button.set_margin_end(margin_end);
    retry_button.set_margin_bottom(margin_bottom);
    retry_button.set_tooltip_text(Some("Retry downloading full-resolution image"));
    retry_button.update_property(&[gtk::accessible::Property::Label("Retry download")]);
    retry_button.set_visible(false);

    let retry_content = gtk::Box::new(gtk::Orientation::Horizontal, 4);
    retry_content.set_valign(gtk::Align::Center);
    let retry_icon = gtk::Image::from_icon_name("view-refresh-symbolic");
    retry_icon.set_pixel_size(11);
    let retry_label = gtk::Label::new(Some("Retry"));
    retry_label.set_single_line_mode(true);
    retry_content.append(&retry_icon);
    retry_content.append(&retry_label);
    retry_button.set_child(Some(&retry_content));

    OriginalBadgeWidgets {
        downloading_pill,
        downloading_spinner,
        retry_button,
    }
}

fn apply_original_badge_state(badge: &OriginalBadgeWeak, state: &OriginalDownloadState) {
    match state {
        OriginalDownloadState::Downloading => {
            if let Some(spin) = badge.downloading_spinner.upgrade() {
                spin.start();
            }
            if let Some(pill) = badge.downloading_pill.upgrade() {
                pill.set_visible(true);
            }
            if let Some(btn) = badge.retry_button.upgrade() {
                btn.set_visible(false);
            }
        }
        OriginalDownloadState::Failed(reason) => {
            if let Some(spin) = badge.downloading_spinner.upgrade() {
                spin.stop();
            }
            if let Some(pill) = badge.downloading_pill.upgrade() {
                pill.set_visible(false);
            }
            if let Some(btn) = badge.retry_button.upgrade() {
                let tip = format!("{reason}. Click to retry downloading full-resolution image.");
                btn.set_tooltip_text(Some(&tip));
                btn.set_visible(true);
            }
        }
        OriginalDownloadState::Idle | OriginalDownloadState::Ready(_) => {
            if let Some(spin) = badge.downloading_spinner.upgrade() {
                spin.stop();
            }
            if let Some(pill) = badge.downloading_pill.upgrade() {
                pill.set_visible(false);
            }
            if let Some(btn) = badge.retry_button.upgrade() {
                btn.set_visible(false);
            }
        }
    }
}

fn apply_card_a11y_for_state(
    widget: &gtk::Button,
    base_label: &str,
    state: &OriginalDownloadState,
) {
    match state {
        OriginalDownloadState::Downloading => {
            let label = format!("{base_label}. Downloading full-resolution image");
            widget.update_property(&[gtk::accessible::Property::Label(&label)]);
            widget.set_tooltip_text(Some("Downloading full-resolution image"));
        }
        OriginalDownloadState::Failed(reason) => {
            let label = format!("{base_label}. Full-resolution download failed");
            widget.update_property(&[gtk::accessible::Property::Label(&label)]);
            let tip = format!("{reason}. Activate to retry downloading full-resolution image.");
            widget.set_tooltip_text(Some(&tip));
        }
        OriginalDownloadState::Idle => {
            widget.update_property(&[gtk::accessible::Property::Label(base_label)]);
            widget.set_tooltip_text(Some(
                "Click or press Space to download full-resolution image",
            ));
        }
        OriginalDownloadState::Ready(_) => {
            widget.update_property(&[gtk::accessible::Property::Label(base_label)]);
            widget.set_tooltip_text(Some("Click or press Space to open Quick Look"));
        }
    }
}

fn trigger_retry_original(
    cache: &Arc<AttachmentCache>,
    server_url: &str,
    identity: &str,
    attachment_id: &str,
    api_client: &Option<MumboApiClient>,
    bearer_token: &Option<String>,
) {
    if api_client.is_none() || bearer_token.is_none() {
        return;
    }
    let dl = make_original_downloader(api_client.clone(), bearer_token.clone());
    cache.retry_original_download(server_url, identity, attachment_id, dl);
}

#[allow(clippy::too_many_arguments)]
fn handle_card_activate(
    cache: &Arc<AttachmentCache>,
    server_url: &str,
    identity: &str,
    attachment_ids: &[String],
    active_index: usize,
    api_client: &Option<MumboApiClient>,
    bearer_token: &Option<String>,
    on_open: &OpenGalleryFn,
    bounds: Option<(i32, i32, i32, i32)>,
    focus_ref: Option<glib::WeakRef<gtk::Widget>>,
) {
    let Some(active_id) = attachment_ids.get(active_index) else {
        return;
    };
    let state = cache.original_download_state(active_id);
    match QuickLookOpenGate::evaluate(&state) {
        QuickLookOpenGate::Allowed(_) => {
            on_open(attachment_ids.to_vec(), active_index, bounds, focus_ref);
        }
        QuickLookOpenGate::BlockedDownloading => {
            // Stay blocked while downloading `.original`.
        }
        QuickLookOpenGate::BlockedNotReady | QuickLookOpenGate::RetryRequired(_) => {
            trigger_retry_original(
                cache,
                server_url,
                identity,
                active_id,
                api_client,
                bearer_token,
            );
        }
    }
}

/// Inputs needed to build an inline single-image card or multi-image Photo Stack.
pub struct PhotoStackOptions {
    pub server_url: String,
    pub identity: String,
    pub attachment_ids: Vec<String>,
    pub metadata: HashMap<String, AttachmentResponse>,
    pub cache: Arc<AttachmentCache>,
    pub api_client: Option<MumboApiClient>,
    pub bearer_token: Option<String>,
    pub is_outgoing: bool,
    pub reduced_motion: bool,
    /// Notified (`true` / `false`) during pointer hover or horizontal deck drag
    /// so the parent timeline suppresses swipe-for-timestamp reveal.
    pub on_drag_active: Option<Rc<dyn Fn(bool)>>,
}

/// Callback invoked when the user clicks or presses `Space` to open Quick Look.
pub type OpenGalleryFn = Rc<
    dyn Fn(Vec<String>, usize, Option<(i32, i32, i32, i32)>, Option<glib::WeakRef<gtk::Widget>>),
>;

/// Computes `widget`'s bounding rectangle relative to `window` (in px), if mapped.
pub fn widget_bounds_in_window<W: IsA<gtk::Widget>, P: IsA<gtk::Widget>>(
    widget: &W,
    window: &P,
) -> Option<(i32, i32, i32, i32)> {
    let rect = widget.compute_bounds(window)?;
    let w = rect.width().round() as i32;
    let h = rect.height().round() as i32;
    if w <= 0 || h <= 0 {
        return None;
    }
    Some((rect.x().round() as i32, rect.y().round() as i32, w, h))
}

/// Builds either a frameless single-image card (`len == 1`) or an interactive
/// fanned Photo Stack with `Stack` ↔ `Grid` toggle (`len >= 2`).
pub fn build_media_group<W: IsA<gtk::Widget>>(
    window: &W,
    opts: PhotoStackOptions,
    on_open: OpenGalleryFn,
) -> gtk::Box {
    let container = gtk::Box::new(gtk::Orientation::Vertical, 6);
    container.set_halign(if opts.is_outgoing {
        gtk::Align::End
    } else {
        gtk::Align::Start
    });

    if opts.attachment_ids.is_empty() {
        return container;
    }

    if opts.attachment_ids.len() == 1 {
        let card = build_single_image_card(window, &opts, &on_open);
        container.append(&card);
        return container;
    }

    let stack_widget = build_multi_image_stack(window, opts, on_open);
    container.append(&stack_widget);
    container
}

fn build_single_image_card<W: IsA<gtk::Widget>>(
    window: &W,
    opts: &PhotoStackOptions,
    on_open: &OpenGalleryFn,
) -> gtk::Overlay {
    let att_id = opts.attachment_ids[0].clone();
    let known_dims = opts.metadata.get(&att_id).map(|m| (m.width, m.height));
    let (init_w, init_h) = known_dims
        .and_then(|(w, h)| {
            compute_aspect_fit_dimensions(w, h, INLINE_IMAGE_MAX_WIDTH, INLINE_IMAGE_MAX_HEIGHT)
        })
        .unwrap_or((180, 135));
    let has_known_dims = known_dims
        .and_then(|(w, h)| {
            compute_aspect_fit_dimensions(w, h, INLINE_IMAGE_MAX_WIDTH, INLINE_IMAGE_MAX_HEIGHT)
        })
        .is_some();

    // Outer overlay keeps downloading pill & Retry button strictly as non-nested
    // siblings outside the clickable `gtk::Button`.
    let outer_overlay = gtk::Overlay::new();
    outer_overlay.set_size_request(
        init_w.max(IMAGE_MIN_TAP_SIZE) as i32,
        init_h.max(IMAGE_MIN_TAP_SIZE) as i32,
    );

    let button = gtk::Button::new();
    button.add_css_class("mumbo-single-image-card");
    button.add_css_class("flat");
    button.set_focusable(true);
    button.set_size_request(
        init_w.max(IMAGE_MIN_TAP_SIZE) as i32,
        init_h.max(IMAGE_MIN_TAP_SIZE) as i32,
    );
    button.set_overflow(gtk::Overflow::Hidden);

    let inner_overlay = gtk::Overlay::new();
    inner_overlay.set_size_request(init_w as i32, init_h as i32);

    let picture = gtk::Picture::new();
    picture.set_content_fit(gtk::ContentFit::Contain);
    picture.set_can_shrink(true);
    picture.set_size_request(init_w as i32, init_h as i32);
    picture.set_visible(false);
    inner_overlay.set_child(Some(&picture));

    let spinner = gtk::Spinner::new();
    spinner.set_halign(gtk::Align::Center);
    spinner.set_valign(gtk::Align::Center);
    spinner.set_visible(true);
    spinner.start();
    inner_overlay.add_overlay(&spinner);

    let fail_box = build_load_error_placeholder();
    inner_overlay.add_overlay(&fail_box);
    button.set_child(Some(&inner_overlay));
    outer_overlay.set_child(Some(&button));

    let badges = build_original_status_badges(false, 8, 8);
    outer_overlay.add_overlay(&badges.downloading_pill);
    outer_overlay.add_overlay(&badges.retry_button);
    let badges_weak = badges.downgrade();

    let init_state = opts.cache.original_download_state(&att_id);
    apply_original_badge_state(&badges_weak, &init_state);
    apply_card_a11y_for_state(&button, "Image attachment", &init_state);

    let expected_cache_gen = opts.cache.generation();
    let cache_cb = Arc::clone(&opts.cache);
    let outer_weak_sz = outer_overlay.downgrade();
    let btn_weak = button.downgrade();
    let overlay_weak = inner_overlay.downgrade();
    let pic_weak = picture.downgrade();
    let spin_weak = spinner.downgrade();
    let fail_weak = fail_box.downgrade();
    fetch_attachment_async(
        opts.server_url.clone(),
        opts.identity.clone(),
        att_id.clone(),
        AttachmentVariant::Thumb,
        Arc::clone(&opts.cache),
        opts.api_client.clone(),
        opts.bearer_token.clone(),
        move |res| {
            if cache_cb.generation() != expected_cache_gen {
                return;
            }
            let (Some(pic), Some(spin), Some(fail)) =
                (pic_weak.upgrade(), spin_weak.upgrade(), fail_weak.upgrade())
            else {
                return;
            };
            spin.stop();
            spin.set_visible(false);
            match res {
                Ok((bytes, mime)) => {
                    if let Some(tex) = texture_from_bytes(&bytes, Some(&mime)) {
                        if !has_known_dims {
                            if let Some((fit_w, fit_h)) = compute_aspect_fit_dimensions(
                                tex.width().max(0) as u32,
                                tex.height().max(0) as u32,
                                INLINE_IMAGE_MAX_WIDTH,
                                INLINE_IMAGE_MAX_HEIGHT,
                            ) {
                                pic.set_size_request(fit_w as i32, fit_h as i32);
                                if let Some(ov) = overlay_weak.upgrade() {
                                    ov.set_size_request(fit_w as i32, fit_h as i32);
                                }
                                let tap_w = fit_w.max(IMAGE_MIN_TAP_SIZE) as i32;
                                let tap_h = fit_h.max(IMAGE_MIN_TAP_SIZE) as i32;
                                if let Some(btn) = btn_weak.upgrade() {
                                    btn.set_size_request(tap_w, tap_h);
                                }
                                if let Some(outer) = outer_weak_sz.upgrade() {
                                    outer.set_size_request(tap_w, tap_h);
                                }
                            }
                        }
                        pic.set_paintable(Some(&tex));
                        pic.set_visible(true);
                        fail.set_visible(false);
                    } else {
                        fail.set_visible(true);
                    }
                }
                Err(_) => {
                    fail.set_visible(true);
                }
            }
        },
    );

    // Subscribe to `.original` state updates outside lock and apply on GTK main loop.
    let (obs_tx, obs_rx) = mpsc::channel::<OriginalDownloadStateChange>();
    let obs_tx = Mutex::new(obs_tx);
    let watched_id = att_id.clone();
    let observer_id = opts.cache.subscribe_original_state(Arc::new(move |change| {
        if change.attachment_id == watched_id {
            if let Ok(tx) = obs_tx.lock() {
                let _ = tx.send(change.clone());
            }
        }
    }));
    let obs_cache = Arc::clone(&opts.cache);
    let obs_btn_weak = button.downgrade();
    let obs_badges_weak = badges_weak.clone();
    glib::timeout_add_local(Duration::from_millis(32), move || {
        let Some(btn) = obs_btn_weak.upgrade() else {
            obs_cache.unsubscribe_original_state(observer_id);
            return glib::ControlFlow::Break;
        };
        loop {
            match obs_rx.try_recv() {
                Ok(change) => {
                    apply_original_badge_state(&obs_badges_weak, &change.state);
                    apply_card_a11y_for_state(&btn, "Image attachment", &change.state);
                }
                Err(mpsc::TryRecvError::Empty) => break,
                Err(mpsc::TryRecvError::Disconnected) => {
                    obs_cache.unsubscribe_original_state(observer_id);
                    return glib::ControlFlow::Break;
                }
            }
        }
        glib::ControlFlow::Continue
    });

    // Non-nested Retry button handler: re-enqueues `.original` at front of queue.
    let retry_cache = Arc::clone(&opts.cache);
    let retry_url = opts.server_url.clone();
    let retry_identity = opts.identity.clone();
    let retry_att = att_id.clone();
    let retry_client = opts.api_client.clone();
    let retry_token = opts.bearer_token.clone();
    badges.retry_button.connect_clicked(move |_| {
        trigger_retry_original(
            &retry_cache,
            &retry_url,
            &retry_identity,
            &retry_att,
            &retry_client,
            &retry_token,
        );
    });

    let win_weak = window.upcast_ref::<gtk::Widget>().downgrade();
    let open_click = Rc::clone(on_open);
    let ids_click = opts.attachment_ids.clone();
    let click_cache = Arc::clone(&opts.cache);
    let click_url = opts.server_url.clone();
    let click_identity = opts.identity.clone();
    let click_client = opts.api_client.clone();
    let click_token = opts.bearer_token.clone();
    button.connect_clicked(move |btn| {
        let bounds = win_weak
            .upgrade()
            .and_then(|w| widget_bounds_in_window(btn, &w));
        let focus_ref = btn.clone().upcast::<gtk::Widget>().downgrade();
        handle_card_activate(
            &click_cache,
            &click_url,
            &click_identity,
            &ids_click,
            0,
            &click_client,
            &click_token,
            &open_click,
            bounds,
            Some(focus_ref),
        );
    });

    let win_weak_key = window.upcast_ref::<gtk::Widget>().downgrade();
    let open_key = Rc::clone(on_open);
    let ids_key = opts.attachment_ids.clone();
    let btn_weak_key = button.downgrade();
    let key_cache = Arc::clone(&opts.cache);
    let key_url = opts.server_url.clone();
    let key_identity = opts.identity.clone();
    let key_client = opts.api_client.clone();
    let key_token = opts.bearer_token.clone();
    let key_ctrl = gtk::EventControllerKey::new();
    key_ctrl.connect_key_pressed(move |_, key, _, mods| {
        let Some(name) = key.name() else {
            return glib::Propagation::Proceed;
        };
        let has_mods = mods.contains(gdk::ModifierType::CONTROL_MASK)
            || mods.contains(gdk::ModifierType::ALT_MASK)
            || mods.contains(gdk::ModifierType::SUPER_MASK);
        if decide_quick_look_key_action(name.as_str(), false, false, true, has_mods)
            == QuickLookKeyAction::Open
        {
            let (bounds, focus_ref) = if let Some(btn) = btn_weak_key.upgrade() {
                let b = win_weak_key
                    .upgrade()
                    .and_then(|w| widget_bounds_in_window(&btn, &w));
                (b, Some(btn.upcast::<gtk::Widget>().downgrade()))
            } else {
                (None, None)
            };
            handle_card_activate(
                &key_cache,
                &key_url,
                &key_identity,
                &ids_key,
                0,
                &key_client,
                &key_token,
                &open_key,
                bounds,
                focus_ref,
            );
            return glib::Propagation::Stop;
        }
        glib::Propagation::Proceed
    });
    button.add_controller(key_ctrl);

    // Propagate hover interaction lock to timeline; leaving NEVER cancels eager downloads.
    let single_motion = gtk::EventControllerMotion::new();
    let lock_enter = opts.on_drag_active.clone();
    single_motion.connect_enter(move |_, _, _| {
        if let Some(ref cb) = lock_enter {
            cb(true);
        }
    });
    let lock_leave = opts.on_drag_active.clone();
    single_motion.connect_leave(move |_| {
        if let Some(ref cb) = lock_leave {
            cb(false);
        }
    });
    outer_overlay.add_controller(single_motion);

    outer_overlay
}

#[derive(Clone)]
struct LayerCardWeak {
    button: glib::WeakRef<gtk::Button>,
    picture: glib::WeakRef<gtk::Picture>,
    spinner: glib::WeakRef<gtk::Spinner>,
    fail_box: glib::WeakRef<gtk::Box>,
}

/// Holds only weak references to GTK widgets so signal closures never form an
/// `Rc` reference cycle that leaks decoded textures after a message rebuild.
struct DeckRuntime {
    state: RefCell<PhotoStackState>,
    attachment_ids: Vec<String>,
    textures: RefCell<HashMap<String, gdk::Texture>>,
    failed_ids: RefCell<HashMap<String, bool>>,
    drag_dx: Cell<f64>,
    drag_lock: Cell<PhotoStackDragLock>,
    card_w: i32,
    card_h: i32,
    reduced_motion: bool,
    server_url: String,
    identity: String,
    cache: Arc<AttachmentCache>,
    api_client: Option<MumboApiClient>,
    bearer_token: Option<String>,
    on_drag_active: Option<Rc<dyn Fn(bool)>>,
    deck_fixed_weak: glib::WeakRef<gtk::Fixed>,
    badge_label_weak: glib::WeakRef<gtk::Label>,
    mode_stack_weak: glib::WeakRef<gtk::Stack>,
    stack_root_weak: glib::WeakRef<gtk::Overlay>,
    stack_orig_badge: OriginalBadgeWeak,
    grid_orig_badges: RefCell<HashMap<String, Vec<OriginalBadgeWeak>>>,
    grid_tile_buttons: RefCell<HashMap<String, Vec<(glib::WeakRef<gtk::Button>, String)>>>,
    window_weak: glib::WeakRef<gtk::Widget>,
    on_open: OpenGalleryFn,
    layer_cards: RefCell<Vec<LayerCardWeak>>,
}

fn build_multi_image_stack<W: IsA<gtk::Widget>>(
    window: &W,
    opts: PhotoStackOptions,
    on_open: OpenGalleryFn,
) -> gtk::Stack {
    let ids = opts.attachment_ids.clone();
    let count = ids.len();
    let reduced_motion = opts.reduced_motion;
    let card_w = PHOTO_STACK_CARD_MAX_WIDTH as i32;
    let card_h = PHOTO_STACK_CARD_MAX_HEIGHT as i32;

    let mode_stack = gtk::Stack::new();
    mode_stack.set_transition_type(if reduced_motion {
        gtk::StackTransitionType::None
    } else {
        gtk::StackTransitionType::Crossfade
    });
    mode_stack.set_transition_duration(if reduced_motion { 0 } else { 200 });
    mode_stack.set_halign(if opts.is_outgoing {
        gtk::Align::End
    } else {
        gtk::Align::Start
    });

    // ── Stack page ────────────────────────────────────────────────────────────
    let deck_fixed = gtk::Fixed::new();
    deck_fixed.set_size_request(
        card_w + PHOTO_STACK_H_MARGIN * 2,
        card_h + PHOTO_STACK_V_MARGIN * 2,
    );
    deck_fixed.set_overflow(gtk::Overflow::Visible);

    let stack_overlay = gtk::Overlay::new();
    stack_overlay.add_css_class("mumbo-photo-stack");
    stack_overlay.set_focusable(true);
    stack_overlay.set_child(Some(&deck_fixed));

    let badge_label = gtk::Label::new(Some(&format!("1 / {count}")));
    badge_label.add_css_class("mumbo-stack-glass-pill");
    badge_label.set_can_target(false);
    badge_label.set_halign(gtk::Align::Start);
    badge_label.set_valign(gtk::Align::Start);
    badge_label.set_margin_start(PHOTO_STACK_H_MARGIN + 8);
    badge_label.set_margin_top(PHOTO_STACK_V_MARGIN + 8);
    stack_overlay.add_overlay(&badge_label);
    stack_overlay.set_clip_overlay(&badge_label, false);

    let to_grid_btn = gtk::Button::from_icon_name("view-grid-symbolic");
    to_grid_btn.add_css_class("mumbo-stack-glass-pill");
    to_grid_btn.add_css_class("mumbo-stack-icon-btn");
    to_grid_btn.add_css_class("flat");
    to_grid_btn.set_tooltip_text(Some("Show as grid"));
    to_grid_btn.update_property(&[gtk::accessible::Property::Label("Switch to grid view")]);
    to_grid_btn.set_halign(gtk::Align::End);
    to_grid_btn.set_valign(gtk::Align::Start);
    to_grid_btn.set_margin_end(PHOTO_STACK_H_MARGIN + 8);
    to_grid_btn.set_margin_top(PHOTO_STACK_V_MARGIN + 8);
    stack_overlay.add_overlay(&to_grid_btn);
    stack_overlay.set_clip_overlay(&to_grid_btn, false);

    let prev_chevron = gtk::Button::from_icon_name("go-previous-symbolic");
    prev_chevron.add_css_class("mumbo-stack-chevron-btn");
    prev_chevron.add_css_class("flat");
    prev_chevron.set_size_request(26, 26);
    prev_chevron.set_halign(gtk::Align::Start);
    prev_chevron.set_valign(gtk::Align::Center);
    prev_chevron.set_margin_start(PHOTO_STACK_H_MARGIN + 6);
    prev_chevron.set_tooltip_text(Some("Previous photo"));
    prev_chevron.set_visible(false);
    stack_overlay.add_overlay(&prev_chevron);

    let next_chevron = gtk::Button::from_icon_name("go-next-symbolic");
    next_chevron.add_css_class("mumbo-stack-chevron-btn");
    next_chevron.add_css_class("flat");
    next_chevron.set_size_request(26, 26);
    next_chevron.set_halign(gtk::Align::End);
    next_chevron.set_valign(gtk::Align::Center);
    next_chevron.set_margin_end(PHOTO_STACK_H_MARGIN + 6);
    next_chevron.set_tooltip_text(Some("Next photo"));
    next_chevron.set_visible(false);
    stack_overlay.add_overlay(&next_chevron);

    // Non-nested `.original` download status pill & Retry button for the active top card.
    let stack_orig_badges =
        build_original_status_badges(false, PHOTO_STACK_H_MARGIN + 8, PHOTO_STACK_V_MARGIN + 8);
    stack_overlay.add_overlay(&stack_orig_badges.downloading_pill);
    stack_overlay.set_clip_overlay(&stack_orig_badges.downloading_pill, false);
    stack_overlay.add_overlay(&stack_orig_badges.retry_button);
    stack_overlay.set_clip_overlay(&stack_orig_badges.retry_button, false);

    let layer_count = count.min(PHOTO_STACK_MAX_VISIBLE_LAYERS);
    let runtime = Rc::new(DeckRuntime {
        state: RefCell::new(PhotoStackState::new(count, 0, PhotoStackMode::Stack)),
        attachment_ids: ids.clone(),
        textures: RefCell::new(HashMap::new()),
        failed_ids: RefCell::new(HashMap::new()),
        drag_dx: Cell::new(0.0),
        drag_lock: Cell::new(PhotoStackDragLock::Undecided),
        card_w,
        card_h,
        reduced_motion,
        server_url: opts.server_url.clone(),
        identity: opts.identity.clone(),
        cache: Arc::clone(&opts.cache),
        api_client: opts.api_client.clone(),
        bearer_token: opts.bearer_token.clone(),
        on_drag_active: opts.on_drag_active.clone(),
        deck_fixed_weak: deck_fixed.downgrade(),
        badge_label_weak: badge_label.downgrade(),
        mode_stack_weak: mode_stack.downgrade(),
        stack_root_weak: stack_overlay.downgrade(),
        stack_orig_badge: stack_orig_badges.downgrade(),
        grid_orig_badges: RefCell::new(HashMap::new()),
        grid_tile_buttons: RefCell::new(HashMap::new()),
        window_weak: window.upcast_ref::<gtk::Widget>().downgrade(),
        on_open: Rc::clone(&on_open),
        layer_cards: RefCell::new(Vec::with_capacity(layer_count)),
    });

    // Allocate back-to-front card buttons once inside `gtk::Fixed` so z-order stays
    // strictly deterministic (back layers appended first, front layer 0 last).
    let mut created_cards = Vec::with_capacity(layer_count);
    for layer in (0..layer_count).rev() {
        let is_top = layer == 0;
        let (button, card_weak) = build_stack_card_button(card_w, card_h, is_top, &runtime);
        deck_fixed.put(
            &button,
            f64::from(PHOTO_STACK_H_MARGIN),
            f64::from(PHOTO_STACK_V_MARGIN),
        );
        created_cards.push((layer, card_weak));
    }
    created_cards.sort_by_key(|(layer, _)| *layer);
    {
        let mut guard = runtime.layer_cards.borrow_mut();
        for (_, card) in created_cards {
            guard.push(card);
        }
    }

    // ── Grid page ─────────────────────────────────────────────────────────────
    let grid_page = gtk::Box::new(gtk::Orientation::Vertical, 6);
    grid_page.set_halign(if opts.is_outgoing {
        gtk::Align::End
    } else {
        gtk::Align::Start
    });

    let grid_header = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    grid_header.set_halign(if opts.is_outgoing {
        gtk::Align::End
    } else {
        gtk::Align::Start
    });
    let count_pill = gtk::Label::new(Some(&format!("{count} photos")));
    count_pill.add_css_class("mumbo-stack-grid-pill");
    let to_stack_btn = gtk::Button::from_icon_name("view-paged-symbolic");
    to_stack_btn.add_css_class("mumbo-stack-grid-pill");
    to_stack_btn.add_css_class("flat");
    to_stack_btn.set_tooltip_text(Some("Show as stack"));
    to_stack_btn.update_property(&[gtk::accessible::Property::Label("Switch to stack view")]);
    grid_header.append(&count_pill);
    grid_header.append(&to_stack_btn);
    grid_page.append(&grid_header);

    let grid = gtk::Grid::new();
    grid.set_row_spacing(PHOTO_STACK_GRID_SPACING);
    grid.set_column_spacing(PHOTO_STACK_GRID_SPACING);
    grid.set_column_homogeneous(true);

    let mut grid_pictures: HashMap<String, Vec<glib::WeakRef<gtk::Picture>>> = HashMap::new();
    let mut grid_spinners: HashMap<String, Vec<glib::WeakRef<gtk::Spinner>>> = HashMap::new();
    let mut grid_fails: HashMap<String, Vec<glib::WeakRef<gtk::Box>>> = HashMap::new();

    let mut grid_badges_map: HashMap<String, Vec<OriginalBadgeWeak>> = HashMap::new();
    let mut grid_buttons_map: HashMap<String, Vec<(glib::WeakRef<gtk::Button>, String)>> =
        HashMap::new();

    for (idx, att_id) in ids.iter().enumerate() {
        let base_tile_label = format!("Photo {} of {count}", idx + 1);
        // Outer overlay keeps downloading pill & Retry button strictly outside `tile` button.
        let tile_outer = gtk::Overlay::new();
        tile_outer.set_size_request(PHOTO_STACK_GRID_TILE_WIDTH, PHOTO_STACK_GRID_TILE_HEIGHT);

        let tile = gtk::Button::new();
        tile.add_css_class("mumbo-stack-grid-tile");
        tile.add_css_class("flat");
        tile.set_focusable(true);
        tile.set_size_request(PHOTO_STACK_GRID_TILE_WIDTH, PHOTO_STACK_GRID_TILE_HEIGHT);
        tile.set_overflow(gtk::Overflow::Hidden);

        let tile_overlay = gtk::Overlay::new();
        tile_overlay.set_size_request(PHOTO_STACK_GRID_TILE_WIDTH, PHOTO_STACK_GRID_TILE_HEIGHT);
        let pic = gtk::Picture::new();
        pic.set_content_fit(gtk::ContentFit::Cover);
        pic.set_can_shrink(true);
        pic.set_size_request(PHOTO_STACK_GRID_TILE_WIDTH, PHOTO_STACK_GRID_TILE_HEIGHT);
        pic.set_visible(false);
        tile_overlay.set_child(Some(&pic));

        let sp = gtk::Spinner::new();
        sp.set_halign(gtk::Align::Center);
        sp.set_valign(gtk::Align::Center);
        sp.start();
        tile_overlay.add_overlay(&sp);

        let fail = build_load_error_placeholder();
        tile_overlay.add_overlay(&fail);
        tile.set_child(Some(&tile_overlay));
        tile_outer.set_child(Some(&tile));

        let tile_badges = build_original_status_badges(true, 6, 6);
        tile_outer.add_overlay(&tile_badges.downloading_pill);
        tile_outer.add_overlay(&tile_badges.retry_button);
        let tile_badges_weak = tile_badges.downgrade();

        let init_tile_state = opts.cache.original_download_state(att_id);
        apply_original_badge_state(&tile_badges_weak, &init_tile_state);
        apply_card_a11y_for_state(&tile, &base_tile_label, &init_tile_state);

        let retry_cache_t = Arc::clone(&opts.cache);
        let retry_url_t = opts.server_url.clone();
        let retry_identity_t = opts.identity.clone();
        let retry_att_t = att_id.clone();
        let retry_client_t = opts.api_client.clone();
        let retry_token_t = opts.bearer_token.clone();
        tile_badges.retry_button.connect_clicked(move |_| {
            trigger_retry_original(
                &retry_cache_t,
                &retry_url_t,
                &retry_identity_t,
                &retry_att_t,
                &retry_client_t,
                &retry_token_t,
            );
        });

        grid_badges_map
            .entry(att_id.clone())
            .or_default()
            .push(tile_badges_weak);
        grid_buttons_map
            .entry(att_id.clone())
            .or_default()
            .push((tile.downgrade(), base_tile_label));
        grid_pictures
            .entry(att_id.clone())
            .or_default()
            .push(pic.downgrade());
        grid_spinners
            .entry(att_id.clone())
            .or_default()
            .push(sp.downgrade());
        grid_fails
            .entry(att_id.clone())
            .or_default()
            .push(fail.downgrade());

        let win_weak_t = window.upcast_ref::<gtk::Widget>().downgrade();
        let open_t = Rc::clone(&on_open);
        let ids_t = ids.clone();
        let cache_t = Arc::clone(&opts.cache);
        let url_t = opts.server_url.clone();
        let identity_t = opts.identity.clone();
        let client_t = opts.api_client.clone();
        let token_t = opts.bearer_token.clone();
        tile.connect_clicked(move |btn| {
            let bounds = win_weak_t
                .upgrade()
                .and_then(|w| widget_bounds_in_window(btn, &w));
            let focus_ref = btn.clone().upcast::<gtk::Widget>().downgrade();
            handle_card_activate(
                &cache_t,
                &url_t,
                &identity_t,
                &ids_t,
                idx,
                &client_t,
                &token_t,
                &open_t,
                bounds,
                Some(focus_ref),
            );
        });

        let win_weak_tk = window.upcast_ref::<gtk::Widget>().downgrade();
        let open_tk = Rc::clone(&on_open);
        let ids_tk = ids.clone();
        let tile_weak_k = tile.downgrade();
        let cache_tk = Arc::clone(&opts.cache);
        let url_tk = opts.server_url.clone();
        let identity_tk = opts.identity.clone();
        let client_tk = opts.api_client.clone();
        let token_tk = opts.bearer_token.clone();
        let key_t = gtk::EventControllerKey::new();
        key_t.connect_key_pressed(move |_, key, _, mods| {
            let Some(name) = key.name() else {
                return glib::Propagation::Proceed;
            };
            let has_mods = mods.contains(gdk::ModifierType::CONTROL_MASK)
                || mods.contains(gdk::ModifierType::ALT_MASK)
                || mods.contains(gdk::ModifierType::SUPER_MASK);
            if decide_quick_look_key_action(name.as_str(), false, false, true, has_mods)
                == QuickLookKeyAction::Open
            {
                let (bounds, focus_ref) = if let Some(btn) = tile_weak_k.upgrade() {
                    let b = win_weak_tk
                        .upgrade()
                        .and_then(|w| widget_bounds_in_window(&btn, &w));
                    (b, Some(btn.upcast::<gtk::Widget>().downgrade()))
                } else {
                    (None, None)
                };
                handle_card_activate(
                    &cache_tk,
                    &url_tk,
                    &identity_tk,
                    &ids_tk,
                    idx,
                    &client_tk,
                    &token_tk,
                    &open_tk,
                    bounds,
                    focus_ref,
                );
                return glib::Propagation::Stop;
            }
            glib::Propagation::Proceed
        });
        tile.add_controller(key_t);

        let col = (idx % 2) as i32;
        let row = (idx / 2) as i32;
        grid.attach(&tile_outer, col, row, 1, 1);
    }
    *runtime.grid_orig_badges.borrow_mut() = grid_badges_map;
    *runtime.grid_tile_buttons.borrow_mut() = grid_buttons_map;
    grid_page.append(&grid);

    mode_stack.add_named(&stack_overlay, Some("stack"));
    mode_stack.add_named(&grid_page, Some("grid"));
    mode_stack.set_visible_child_name("stack");

    // ── Controls & gestures ───────────────────────────────────────────────────
    // Signal handlers keep `Rc<DeckRuntime>` alive for the lifetime of `mode_stack`,
    // while `DeckRuntime` stores only `glib::WeakRef` handles back to GTK widgets
    // so there is zero reference cycle and decoded textures free cleanly on rebuild.
    let rt_to_grid = Rc::clone(&runtime);
    to_grid_btn.connect_clicked(move |_| {
        toggle_stack_mode(&rt_to_grid);
    });
    let rt_to_stack = Rc::clone(&runtime);
    to_stack_btn.connect_clicked(move |_| {
        toggle_stack_mode(&rt_to_stack);
    });

    let rt_prev = Rc::clone(&runtime);
    prev_chevron.connect_clicked(move |_| {
        step_deck(&rt_prev, -1);
    });
    let rt_next = Rc::clone(&runtime);
    next_chevron.connect_clicked(move |_| {
        step_deck(&rt_next, 1);
    });

    // Non-nested stack Retry button retries the currently active top card at front of queue.
    let rt_retry = Rc::clone(&runtime);
    stack_orig_badges.retry_button.connect_clicked(move |_| {
        let active_att = {
            let mut st = rt_retry.state.borrow_mut();
            st.clamp_to(rt_retry.attachment_ids.len());
            rt_retry.attachment_ids.get(st.active_index()).cloned()
        };
        if let Some(att_id) = active_att {
            trigger_retry_original(
                &rt_retry.cache,
                &rt_retry.server_url,
                &rt_retry.identity,
                &att_id,
                &rt_retry.api_client,
                &rt_retry.bearer_token,
            );
        }
    });

    // Subscribe to `.original` download state changes for all IDs in this deck/grid.
    let (obs_tx, obs_rx) = mpsc::channel::<OriginalDownloadStateChange>();
    let obs_tx = Mutex::new(obs_tx);
    let watched_ids: HashSet<String> = ids.iter().cloned().collect();
    let observer_id = opts.cache.subscribe_original_state(Arc::new(move |change| {
        if watched_ids.contains(&change.attachment_id) {
            if let Ok(tx) = obs_tx.lock() {
                let _ = tx.send(change.clone());
            }
        }
    }));
    let obs_cache = Arc::clone(&opts.cache);
    let rt_obs_weak = Rc::downgrade(&runtime);
    glib::timeout_add_local(Duration::from_millis(32), move || {
        let Some(rt) = rt_obs_weak.upgrade() else {
            obs_cache.unsubscribe_original_state(observer_id);
            return glib::ControlFlow::Break;
        };
        if rt.stack_root_weak.upgrade().is_none() {
            obs_cache.unsubscribe_original_state(observer_id);
            return glib::ControlFlow::Break;
        }
        let mut touched_active = false;
        loop {
            match obs_rx.try_recv() {
                Ok(change) => {
                    let badges_for_id = rt
                        .grid_orig_badges
                        .borrow()
                        .get(&change.attachment_id)
                        .cloned();
                    if let Some(badges) = badges_for_id {
                        for b in &badges {
                            apply_original_badge_state(b, &change.state);
                        }
                    }
                    let buttons_for_id = rt
                        .grid_tile_buttons
                        .borrow()
                        .get(&change.attachment_id)
                        .cloned();
                    if let Some(btns) = buttons_for_id {
                        for (btn_weak, base_label) in &btns {
                            if let Some(btn) = btn_weak.upgrade() {
                                apply_card_a11y_for_state(&btn, base_label, &change.state);
                            }
                        }
                    }
                    touched_active = true;
                }
                Err(mpsc::TryRecvError::Empty) => break,
                Err(mpsc::TryRecvError::Disconnected) => {
                    obs_cache.unsubscribe_original_state(observer_id);
                    return glib::ControlFlow::Break;
                }
            }
        }
        if touched_active {
            render_deck(&rt);
        }
        glib::ControlFlow::Continue
    });

    // Hover chevrons reveal smoothly on pointer enter/leave and notify the
    // timeline to suppress swipe-for-timestamp. Leaving NEVER cancels eager downloads.
    let motion = gtk::EventControllerMotion::new();
    let prev_enter = prev_chevron.downgrade();
    let next_enter = next_chevron.downgrade();
    let rt_enter = Rc::clone(&runtime);
    motion.connect_enter(move |_, _, _| {
        if let Some(p) = prev_enter.upgrade() {
            p.set_visible(true);
        }
        if let Some(n) = next_enter.upgrade() {
            n.set_visible(true);
        }
        if let Some(ref cb) = rt_enter.on_drag_active {
            cb(true);
        }
    });
    let prev_leave = prev_chevron.downgrade();
    let next_leave = next_chevron.downgrade();
    let rt_leave = Rc::clone(&runtime);
    motion.connect_leave(move |_| {
        if let Some(p) = prev_leave.upgrade() {
            p.set_visible(false);
        }
        if let Some(n) = next_leave.upgrade() {
            n.set_visible(false);
        }
        if let Some(ref cb) = rt_leave.on_drag_active {
            cb(false);
        }
    });
    stack_overlay.add_controller(motion);

    // Drag-to-cycle gesture on the fanned deck with direction lock and timeline
    // swipe-for-timestamp deconfliction.
    let drag = gtk::GestureDrag::new();
    let rt_drag_begin = Rc::clone(&runtime);
    drag.connect_drag_begin(move |_, _, _| {
        rt_drag_begin.drag_lock.set(PhotoStackDragLock::Undecided);
        if let Some(ref cb) = rt_drag_begin.on_drag_active {
            cb(true);
        }
    });
    let rt_drag_upd = Rc::clone(&runtime);
    drag.connect_drag_update(move |_, offset_x, offset_y| {
        let mut lock = rt_drag_upd.drag_lock.get();
        if lock == PhotoStackDragLock::Undecided {
            lock = classify_photo_stack_drag(offset_x, offset_y);
            rt_drag_upd.drag_lock.set(lock);
        }
        if lock == PhotoStackDragLock::Horizontal {
            rt_drag_upd.drag_dx.set(offset_x);
            render_deck(&rt_drag_upd);
        }
    });
    let rt_drag_end = Rc::clone(&runtime);
    drag.connect_drag_end(move |_, offset_x, offset_y| {
        let lock = rt_drag_end.drag_lock.replace(PhotoStackDragLock::Undecided);
        rt_drag_end.drag_dx.set(0.0);
        if lock == PhotoStackDragLock::Horizontal
            || (lock == PhotoStackDragLock::Undecided && offset_x.abs() > offset_y.abs() * 0.9)
        {
            let mut st = rt_drag_end.state.borrow_mut();
            st.clamp_to(rt_drag_end.attachment_ids.len());
            let _ = st.apply_swipe(offset_x, PHOTO_STACK_SWIPE_THRESHOLD_PX);
        }
        if let Some(ref cb) = rt_drag_end.on_drag_active {
            cb(false);
        }
        render_deck(&rt_drag_end);
    });
    let rt_drag_cancel = Rc::clone(&runtime);
    drag.connect_cancel(move |_, _| {
        rt_drag_cancel.drag_lock.set(PhotoStackDragLock::Undecided);
        rt_drag_cancel.drag_dx.set(0.0);
        if let Some(ref cb) = rt_drag_cancel.on_drag_active {
            cb(false);
        }
        render_deck(&rt_drag_cancel);
    });
    stack_overlay.add_controller(drag);

    // Horizontal discrete scroll cycles cards one at a time.
    let scroll = gtk::EventControllerScroll::new(
        gtk::EventControllerScrollFlags::HORIZONTAL | gtk::EventControllerScrollFlags::DISCRETE,
    );
    let rt_scroll = Rc::clone(&runtime);
    scroll.connect_scroll(move |_, dx, _dy| {
        if dx > 0.1 {
            step_deck(&rt_scroll, 1);
            glib::Propagation::Stop
        } else if dx < -0.1 {
            step_deck(&rt_scroll, -1);
            glib::Propagation::Stop
        } else {
            glib::Propagation::Proceed
        }
    });
    stack_overlay.add_controller(scroll);

    // Keyboard shortcuts on focused stack: Left / Right / Space.
    let key_ctrl = gtk::EventControllerKey::new();
    let rt_key = Rc::clone(&runtime);
    key_ctrl.connect_key_pressed(move |_, key, _, mods| {
        let Some(name) = key.name() else {
            return glib::Propagation::Proceed;
        };
        let has_mods = mods.contains(gdk::ModifierType::CONTROL_MASK)
            || mods.contains(gdk::ModifierType::ALT_MASK)
            || mods.contains(gdk::ModifierType::SUPER_MASK);
        match decide_quick_look_key_action(name.as_str(), false, false, true, has_mods) {
            QuickLookKeyAction::Open => {
                open_active_card_gallery(&rt_key);
                glib::Propagation::Stop
            }
            _ if !has_mods && key == gdk::Key::Left => {
                step_deck(&rt_key, -1);
                glib::Propagation::Stop
            }
            _ if !has_mods && key == gdk::Key::Right => {
                step_deck(&rt_key, 1);
                glib::Propagation::Stop
            }
            _ => glib::Propagation::Proceed,
        }
    });
    stack_overlay.add_controller(key_ctrl);

    render_deck(&runtime);

    // Kick off deduplicated thumbnail fetches for all unique attachment IDs.
    let expected_gen = opts.cache.generation();
    let mut fetched = std::collections::HashSet::new();
    for att_id in &ids {
        if !fetched.insert(att_id.clone()) {
            continue;
        }
        let rt_done = Rc::downgrade(&runtime);
        let cache_cb = Arc::clone(&opts.cache);
        let id_done = att_id.clone();
        let pics = grid_pictures.remove(att_id).unwrap_or_default();
        let spins = grid_spinners.remove(att_id).unwrap_or_default();
        let fails = grid_fails.remove(att_id).unwrap_or_default();
        fetch_attachment_async(
            opts.server_url.clone(),
            opts.identity.clone(),
            att_id.clone(),
            AttachmentVariant::Thumb,
            Arc::clone(&opts.cache),
            opts.api_client.clone(),
            opts.bearer_token.clone(),
            move |res| {
                if cache_cb.generation() != expected_gen {
                    return;
                }
                for sw in &spins {
                    if let Some(s) = sw.upgrade() {
                        s.stop();
                        s.set_visible(false);
                    }
                }
                let rt_opt = rt_done.upgrade();
                match res {
                    Ok((bytes, mime)) => {
                        if let Some(tex) = texture_from_bytes(&bytes, Some(&mime)) {
                            if let Some(ref rt) = rt_opt {
                                rt.textures
                                    .borrow_mut()
                                    .insert(id_done.clone(), tex.clone());
                                rt.failed_ids.borrow_mut().remove(&id_done);
                            }
                            for pw in &pics {
                                if let Some(p) = pw.upgrade() {
                                    p.set_paintable(Some(&tex));
                                    p.set_visible(true);
                                }
                            }
                        } else {
                            if let Some(ref rt) = rt_opt {
                                rt.failed_ids.borrow_mut().insert(id_done.clone(), true);
                            }
                            for fw in &fails {
                                if let Some(f) = fw.upgrade() {
                                    f.set_visible(true);
                                }
                            }
                        }
                    }
                    Err(_) => {
                        if let Some(ref rt) = rt_opt {
                            rt.failed_ids.borrow_mut().insert(id_done.clone(), true);
                        }
                        for fw in &fails {
                            if let Some(f) = fw.upgrade() {
                                f.set_visible(true);
                            }
                        }
                    }
                }
                if let Some(ref rt) = rt_opt {
                    render_deck(rt);
                }
            },
        );
    }

    mode_stack
}

fn build_stack_card_button(
    card_w: i32,
    card_h: i32,
    is_top: bool,
    runtime: &Rc<DeckRuntime>,
) -> (gtk::Button, LayerCardWeak) {
    let button = gtk::Button::new();
    button.add_css_class("mumbo-stack-card");
    button.add_css_class("flat");
    button.set_size_request(card_w, card_h);
    button.set_overflow(gtk::Overflow::Hidden);
    button.set_focusable(false);

    let overlay = gtk::Overlay::new();
    overlay.set_size_request(card_w, card_h);

    let picture = gtk::Picture::new();
    picture.set_content_fit(gtk::ContentFit::Cover);
    picture.set_can_shrink(true);
    picture.set_size_request(card_w, card_h);
    picture.set_visible(false);
    overlay.set_child(Some(&picture));

    let spinner = gtk::Spinner::new();
    spinner.set_halign(gtk::Align::Center);
    spinner.set_valign(gtk::Align::Center);
    spinner.start();
    overlay.add_overlay(&spinner);

    let fail_box = build_load_error_placeholder();
    overlay.add_overlay(&fail_box);
    button.set_child(Some(&overlay));

    let rt_weak = Rc::downgrade(runtime);
    button.connect_clicked(move |_| {
        let Some(rt) = rt_weak.upgrade() else {
            return;
        };
        if is_top {
            open_active_card_gallery(&rt);
        } else {
            step_deck(&rt, 1);
        }
    });

    let weak = LayerCardWeak {
        button: button.downgrade(),
        picture: picture.downgrade(),
        spinner: spinner.downgrade(),
        fail_box: fail_box.downgrade(),
    };
    (button, weak)
}

fn build_load_error_placeholder() -> gtk::Box {
    let fail_box = gtk::Box::new(gtk::Orientation::Vertical, 6);
    fail_box.set_halign(gtk::Align::Center);
    fail_box.set_valign(gtk::Align::Center);
    fail_box.set_visible(false);
    let fail_icon = gtk::Image::from_icon_name("image-missing-symbolic");
    fail_icon.set_pixel_size(24);
    fail_icon.add_css_class("dim-label");
    let fail_label = gtk::Label::new(Some("Failed to load"));
    fail_label.add_css_class("caption");
    fail_label.add_css_class("dim-label");
    fail_box.append(&fail_icon);
    fail_box.append(&fail_label);
    fail_box
}

fn toggle_stack_mode(runtime: &Rc<DeckRuntime>) {
    let next_mode = {
        let mut st = runtime.state.borrow_mut();
        st.clamp_to(runtime.attachment_ids.len());
        st.toggle_mode();
        st.mode()
    };
    let page = match next_mode {
        PhotoStackMode::Stack => "stack",
        PhotoStackMode::Grid => "grid",
    };
    if let Some(mode_stack) = runtime.mode_stack_weak.upgrade() {
        mode_stack.set_visible_child_name(page);
    }
    render_deck(runtime);
}

fn step_deck(runtime: &Rc<DeckRuntime>, delta: isize) {
    {
        let mut st = runtime.state.borrow_mut();
        st.clamp_to(runtime.attachment_ids.len());
        if delta > 0 {
            st.step_forward();
        } else if delta < 0 {
            st.step_backward();
        }
    }
    render_deck(runtime);
}

fn open_active_card_gallery(runtime: &Rc<DeckRuntime>) {
    let active_idx = {
        let mut st = runtime.state.borrow_mut();
        st.clamp_to(runtime.attachment_ids.len());
        st.active_index()
    };
    let (bounds, focus_ref) = if let Some(root) = runtime.stack_root_weak.upgrade() {
        let b = runtime
            .window_weak
            .upgrade()
            .and_then(|w| widget_bounds_in_window(&root, &w));
        (b, Some(root.upcast::<gtk::Widget>().downgrade()))
    } else {
        (None, None)
    };
    handle_card_activate(
        &runtime.cache,
        &runtime.server_url,
        &runtime.identity,
        &runtime.attachment_ids,
        active_idx,
        &runtime.api_client,
        &runtime.bearer_token,
        &runtime.on_open,
        bounds,
        focus_ref,
    );
}

fn render_deck(runtime: &Rc<DeckRuntime>) {
    let Some(deck_fixed) = runtime.deck_fixed_weak.upgrade() else {
        return;
    };
    // Extract state snapshot first and drop RefCell guards before touching GTK widgets.
    let (badge, a11y, visible_indices, active_att_id) = {
        let mut st = runtime.state.borrow_mut();
        st.clamp_to(runtime.attachment_ids.len());
        let active_id = runtime.attachment_ids.get(st.active_index()).cloned();
        (
            st.badge_text(),
            st.accessibility_summary(),
            st.visible_layer_indices(),
            active_id,
        )
    };
    let active_orig_state = active_att_id
        .as_deref()
        .map(|id| runtime.cache.original_download_state(id))
        .unwrap_or(OriginalDownloadState::Idle);
    apply_original_badge_state(&runtime.stack_orig_badge, &active_orig_state);

    let full_a11y = match &active_orig_state {
        OriginalDownloadState::Downloading => {
            format!("{a11y}. Downloading full-resolution image")
        }
        OriginalDownloadState::Failed(_) => {
            format!("{a11y}. Full-resolution download failed")
        }
        OriginalDownloadState::Idle | OriginalDownloadState::Ready(_) => a11y,
    };

    let cards = runtime.layer_cards.borrow().clone();
    let drag_dx = runtime.drag_dx.get();
    let cx = runtime.card_w as f32 * 0.5;
    let cy = runtime.card_h as f32 * 0.5;

    if let Some(badge_label) = runtime.badge_label_weak.upgrade() {
        badge_label.set_text(&badge);
    }
    if let Some(stack_root) = runtime.stack_root_weak.upgrade() {
        stack_root.update_property(&[gtk::accessible::Property::Label(&full_a11y)]);
    }

    for (layer, card) in cards.iter().enumerate() {
        let Some(button) = card.button.upgrade() else {
            continue;
        };
        let Some(&item_idx) = visible_indices.get(layer) else {
            button.set_visible(false);
            continue;
        };
        let Some(att_id) = runtime.attachment_ids.get(item_idx) else {
            button.set_visible(false);
            continue;
        };
        button.set_visible(true);

        let is_top = layer == 0;
        let base_deg = PhotoStackState::rotation_degrees(layer, runtime.reduced_motion);
        let drag_deg = if is_top && !runtime.reduced_motion {
            drag_dx / 28.0
        } else {
            0.0
        };
        let (off_x, off_y) = PhotoStackState::layer_offset(layer, runtime.reduced_motion);
        let dx = off_x + if is_top { drag_dx } else { 0.0 };
        let dy = off_y;
        let scale = PhotoStackState::layer_scale(layer) as f32;

        let transform = gsk::Transform::new()
            .translate(&graphene::Point::new(cx + dx as f32, cy + dy as f32))
            .rotate((base_deg + drag_deg) as f32)
            .scale(scale, scale)
            .translate(&graphene::Point::new(-cx, -cy));
        deck_fixed.set_child_transform(&button, Some(&transform));

        let maybe_tex = runtime.textures.borrow().get(att_id).cloned();
        let is_failed = runtime
            .failed_ids
            .borrow()
            .get(att_id)
            .copied()
            .unwrap_or(false);

        if let (Some(pic), Some(spin), Some(fail)) = (
            card.picture.upgrade(),
            card.spinner.upgrade(),
            card.fail_box.upgrade(),
        ) {
            if let Some(tex) = maybe_tex {
                pic.set_paintable(Some(&tex));
                pic.set_visible(true);
                spin.stop();
                spin.set_visible(false);
                fail.set_visible(false);
            } else if is_failed {
                pic.set_paintable(None::<&gdk::Texture>);
                pic.set_visible(false);
                spin.stop();
                spin.set_visible(false);
                fail.set_visible(true);
            } else {
                pic.set_paintable(None::<&gdk::Texture>);
                pic.set_visible(false);
                fail.set_visible(false);
                spin.set_visible(true);
                spin.start();
            }
        }
    }
}
