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
//!   layers), dark frosted `1 / N` badge (`rgba(0,0,0,0.42)` capsule /
//!   `rgba(0,0,0,0.44)` chevrons, `0.75px` `white @ 0.24` specular rim — pure
//!   CSS, zero `gsk::BlurNode`), one-click `Stack` ↔ `Grid` toggle,
//!   drag/scroll/`←`/`→`/hover-chevron card cycling, and click or `Space`
//!   opening `present_gallery` with all sibling IDs and originating widget bounds.

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Instant;

use gtk4 as gtk;
use gtk4::gio::prelude::ActionMapExt;
use gtk4::prelude::*;
use gtk4::{cairo, gdk, gio, glib, graphene, gsk};

use crate::api::{is_attachment_expired_error, MumboApiClient};
use crate::attachments::{
    attachment_badge_visibility, compute_aspect_fit_dimensions, expired_media_copy,
    is_attachment_expired_message, is_live_photo_playback_allowed,
    sanitize_original_download_error, AttachmentCache, AttachmentResponse, AttachmentVariant,
    DecodedTextureCacheKey, LivePhotoAudioPolicy, OriginalDownloadState,
    OriginalDownloadStateChange, OriginalDownloaderFn, QuickLookOpenGate, TextureCacheKind,
    ATTACHMENT_EXPIRED_SENTINEL, IMAGE_MIN_TAP_SIZE, INLINE_IMAGE_MAX_HEIGHT,
    INLINE_IMAGE_MAX_WIDTH,
};
use crate::chat_presentation::{
    classify_photo_stack_drag, clip_rect_to_viewport, decide_quick_look_key_action,
    sample_bottom_corner_gradient_argb32, CornerTailGradient, ImageDimensionMemory,
    PhotoStackDragLock, PhotoStackMode, PhotoStackState, PhotoStackWheelAccumulator,
    QuickLookKeyAction, ResolvedBounds, SharedQuickLookBoundsRegistry, PHOTO_STACK_CARD_MAX_HEIGHT,
    PHOTO_STACK_CARD_MAX_WIDTH, PHOTO_STACK_GRID_SPACING, PHOTO_STACK_GRID_TILE_HEIGHT,
    PHOTO_STACK_GRID_TILE_WIDTH, PHOTO_STACK_H_MARGIN, PHOTO_STACK_MAX_VISIBLE_LAYERS,
    PHOTO_STACK_SWIPE_THRESHOLD_PX, PHOTO_STACK_V_MARGIN, TAIL_HEIGHT, TAIL_WIDTH,
};
use crate::image_gallery::{
    decode_texture_async, fetch_attachment_async, fetch_live_video_async, texture_from_bytes,
    SharedTextureCache,
};

static OBSERVER_SINK_SEQ: AtomicU64 = AtomicU64::new(1);

type ObserverBatchFn = Box<dyn FnMut(Vec<OriginalDownloadStateChange>) -> bool>;

thread_local! {
    static OBSERVER_SINKS: RefCell<HashMap<u64, ObserverBatchFn>> = RefCell::new(HashMap::new());
}

thread_local! {
    static IMAGE_DIMENSIONS: RefCell<ImageDimensionMemory> =
        RefCell::new(ImageDimensionMemory::default());
}

/// Forgets remembered image sizes on disconnect or server switch.
pub fn clear_remembered_image_dimensions() {
    IMAGE_DIMENSIONS.with(|m| m.borrow_mut().clear());
}

/// Clears cached corner-tail gradient samples on disconnect, server switch, or channel switch.
pub fn clear_corner_tail_cache() {
    CORNER_TAIL_CACHE.with(|c| c.borrow_mut().clear());
}

/// Registers an event-driven observer on `cache` that coalesces background state
/// updates onto the GTK main loop via `glib::idle_add_once` (zero polling timers).
/// Automatically unsubscribes when `on_batch` returns `false` or when the returned
/// `(sink_id, observer_id, unsubscribed)` handle is detached by `attach_observer_auto_cleanup`.
fn subscribe_original_state_on_main<F, G>(
    cache: Arc<AttachmentCache>,
    filter: F,
    on_batch: G,
) -> (u64, u64, Arc<AtomicBool>)
where
    F: Fn(&OriginalDownloadStateChange) -> bool + Send + Sync + 'static,
    G: FnMut(Vec<OriginalDownloadStateChange>) -> bool + 'static,
{
    let sink_id = OBSERVER_SINK_SEQ.fetch_add(1, Ordering::Relaxed);
    let queue: Arc<Mutex<Vec<OriginalDownloadStateChange>>> = Arc::new(Mutex::new(Vec::new()));
    let scheduled = Arc::new(AtomicBool::new(false));
    let unsubscribed = Arc::new(AtomicBool::new(false));

    OBSERVER_SINKS.with(|map| {
        map.borrow_mut().insert(sink_id, Box::new(on_batch));
    });

    let queue_cb = Arc::clone(&queue);
    let sched_cb = Arc::clone(&scheduled);
    let unsub_cb = Arc::clone(&unsubscribed);
    let cache_cb = Arc::clone(&cache);
    let observer_id_slot = Arc::new(AtomicU64::new(0));
    let observer_id_cb = Arc::clone(&observer_id_slot);

    let observer_id = cache.subscribe_original_state(Arc::new(move |change| {
        if unsub_cb.load(Ordering::Acquire) || !filter(change) {
            return;
        }
        if let Ok(mut q) = queue_cb.lock() {
            q.push(change.clone());
        }
        if !sched_cb.swap(true, Ordering::AcqRel) {
            let q_drain = Arc::clone(&queue_cb);
            let s_drain = Arc::clone(&sched_cb);
            let u_drain = Arc::clone(&unsub_cb);
            let c_drain = Arc::clone(&cache_cb);
            let oid_drain = Arc::clone(&observer_id_cb);
            glib::idle_add_once(move || {
                s_drain.store(false, Ordering::Release);
                if u_drain.load(Ordering::Acquire) {
                    OBSERVER_SINKS.with(|map| {
                        map.borrow_mut().remove(&sink_id);
                    });
                    return;
                }
                let batch = match q_drain.lock() {
                    Ok(mut q) => std::mem::take(&mut *q),
                    Err(_) => Vec::new(),
                };
                if batch.is_empty() {
                    return;
                }
                let handler_opt = OBSERVER_SINKS.with(|map| map.borrow_mut().remove(&sink_id));
                let Some(mut handler) = handler_opt else {
                    return;
                };
                let keep = handler(batch);
                if keep && !u_drain.load(Ordering::Acquire) {
                    OBSERVER_SINKS.with(|map| {
                        map.borrow_mut().insert(sink_id, handler);
                    });
                } else {
                    u_drain.store(true, Ordering::Release);
                    let oid = oid_drain.load(Ordering::Acquire);
                    if oid != 0 {
                        c_drain.unsubscribe_original_state(oid);
                    }
                }
            });
        }
    }));
    observer_id_slot.store(observer_id, Ordering::Release);
    (sink_id, observer_id, unsubscribed)
}

fn attach_observer_auto_cleanup<W: IsA<gtk::Widget>>(
    widget: &W,
    cache: Arc<AttachmentCache>,
    sink_id: u64,
    observer_id: u64,
    unsubscribed: Arc<AtomicBool>,
) {
    let _ = widget.add_weak_ref_notify_local(move || {
        if !unsubscribed.swap(true, Ordering::AcqRel) {
            OBSERVER_SINKS.with(|map| {
                map.borrow_mut().remove(&sink_id);
            });
            cache.unsubscribe_original_state(observer_id);
        }
    });
}

const CORNER_TAIL_CACHE_MAX_ENTRIES: usize = 256;

thread_local! {
    static CORNER_TAIL_CACHE: RefCell<HashMap<(String, bool), CornerTailGradient>> =
        RefCell::new(HashMap::new());
}

fn sample_and_cache_corner_gradient(
    attachment_id: &str,
    texture: &gdk::Texture,
    physical_right: bool,
) -> CornerTailGradient {
    let key = (attachment_id.to_string(), physical_right);
    if let Some(cached) = CORNER_TAIL_CACHE.with(|c| c.borrow().get(&key).copied()) {
        return cached;
    }
    let w = texture.width();
    let h = texture.height();
    let grad = if w > 0 && h > 0 && w <= 4096 && h <= 4096 {
        let stride = (w as usize).saturating_mul(4);
        let mut buf = vec![0u8; stride.saturating_mul(h as usize)];
        texture.download(&mut buf, stride);
        sample_bottom_corner_gradient_argb32(&buf, w as usize, h as usize, stride, physical_right)
    } else {
        CornerTailGradient::fallback()
    };
    CORNER_TAIL_CACHE.with(|c| {
        let mut map = c.borrow_mut();
        if map.len() >= CORNER_TAIL_CACHE_MAX_ENTRIES {
            map.clear();
        }
        map.insert(key, grad);
    });
    grad
}

fn build_single_image_tail_area(
    gradient: Rc<RefCell<CornerTailGradient>>,
    physical_right: bool,
) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::new();
    area.set_content_width(TAIL_WIDTH);
    area.set_content_height(TAIL_HEIGHT + 2);
    area.set_can_target(false);
    area.set_focusable(false);

    area.set_draw_func(move |_area, cr, width, height| {
        let w = f64::from(width);
        let h = (f64::from(height) - 1.0).max(1.0);
        let tw = f64::from(TAIL_WIDTH).min(w);
        let th = f64::from(TAIL_HEIGHT).min(h);
        let grad_colors = *gradient.borrow();

        if !physical_right {
            cr.translate(w, 0.0);
            cr.scale(-1.0, 1.0);
        }

        cr.move_to(0.0, h - th);
        cr.curve_to(0.0, h - th * 0.42, tw * 0.48, h - th * 0.14, tw, h - 0.5);
        cr.curve_to(tw * 0.48, h + 0.35, tw * 0.04, h - 0.85, 0.0, h - 2.0);
        cr.close_path();

        let linear = cairo::LinearGradient::new(0.0, h - th, 0.0, h);
        linear.add_color_stop_rgba(
            0.0,
            grad_colors.top.r,
            grad_colors.top.g,
            grad_colors.top.b,
            grad_colors.top.a,
        );
        linear.add_color_stop_rgba(
            1.0,
            grad_colors.bottom.r,
            grad_colors.bottom.g,
            grad_colors.bottom.b,
            grad_colors.bottom.a,
        );
        let _ = cr.set_source(&linear);
        let _ = cr.fill();
    });

    area
}

fn load_best_copy_texture(
    cache: &AttachmentCache,
    attachment_id: &str,
    fallback_still: Option<gdk::Texture>,
) -> Option<gdk::Texture> {
    if let OriginalDownloadState::Ready(path) = cache.original_download_state(attachment_id) {
        if let Ok(bytes) = std::fs::read(&path) {
            if let Some(tex) = texture_from_bytes(&bytes, None) {
                return Some(tex);
            }
        }
    }
    fallback_still
}

type MediaModeToggle = (Rc<dyn Fn() -> PhotoStackMode>, Rc<dyn Fn()>);

/// Unified right-click request emitted by a single image, stacked photo deck,
/// or grid tile so the parent chat timeline can present one combined context
/// menu exposing reactions, reply, edit, read-by, delete, and image actions.
pub struct MediaContextMenuRequest {
    pub anchor: gtk::Widget,
    pub x: f64,
    pub y: f64,
    pub is_expired: bool,
    pub can_copy_image: bool,
    pub copy_image: Rc<dyn Fn()>,
    pub can_open_quick_look: bool,
    pub open_quick_look: Rc<dyn Fn()>,
    pub layout_toggle: Option<(PhotoStackMode, Rc<dyn Fn()>)>,
}

/// Callback invoked on secondary-click (`button == 3`) across single images,
/// stacked photo decks, and grid tiles.
pub type MediaContextMenuHandler = Rc<dyn Fn(MediaContextMenuRequest)>;

#[allow(clippy::too_many_arguments)]
fn attach_media_context_menu<W: IsA<gtk::Widget>>(
    anchor: &W,
    copy_texture: Rc<dyn Fn() -> Option<gdk::Texture>>,
    can_copy: Rc<dyn Fn() -> bool>,
    on_open_quick_look: Rc<dyn Fn()>,
    can_open_quick_look: Rc<dyn Fn() -> bool>,
    is_expired: Rc<dyn Fn() -> bool>,
    mode_toggle: Option<MediaModeToggle>,
    on_context_menu: Option<MediaContextMenuHandler>,
) {
    let anchor_widget = anchor.clone().upcast::<gtk::Widget>();
    let group = gio::SimpleActionGroup::new();

    let copy_action = gio::SimpleAction::new("copy-image", None);
    let anchor_copy_weak = anchor_widget.downgrade();
    let copy_tex_fn = Rc::clone(&copy_texture);
    copy_action.connect_activate(move |_, _| {
        if let (Some(w), Some(tex)) = (anchor_copy_weak.upgrade(), copy_tex_fn()) {
            w.clipboard().set_texture(&tex);
        }
    });
    group.add_action(&copy_action);

    let open_action = gio::SimpleAction::new("open-quick-look", None);
    let open_fn = Rc::clone(&on_open_quick_look);
    open_action.connect_activate(move |_, _| {
        open_fn();
    });
    group.add_action(&open_action);

    let toggle_action = mode_toggle.as_ref().map(|(_, toggle_fn)| {
        let action = gio::SimpleAction::new("toggle-mode", None);
        let tf = Rc::clone(toggle_fn);
        action.connect_activate(move |_, _| {
            tf();
        });
        group.add_action(&action);
        action
    });

    anchor_widget.insert_action_group("media", Some(&group));

    let right_click = gtk::GestureClick::new();
    right_click.set_button(3);
    right_click.set_propagation_phase(gtk::PropagationPhase::Bubble);
    let anchor_pop_weak = anchor_widget.downgrade();
    let copy_act = copy_action.clone();
    let open_act = open_action.clone();
    let toggle_act = toggle_action.clone();
    right_click.connect_pressed(move |gesture, _, x, y| {
        let Some(target) = anchor_pop_weak.upgrade() else {
            return;
        };
        gesture.set_state(gtk::EventSequenceState::Claimed);

        if let Some(ref handler) = on_context_menu {
            let anchor_for_copy = target.downgrade();
            let copy_tex_cb = Rc::clone(&copy_texture);
            let copy_image: Rc<dyn Fn()> = Rc::new(move || {
                if let (Some(w), Some(tex)) = (anchor_for_copy.upgrade(), copy_tex_cb()) {
                    w.clipboard().set_texture(&tex);
                }
            });
            let layout_toggle = mode_toggle
                .as_ref()
                .map(|(get_mode, toggle_fn)| (get_mode(), Rc::clone(toggle_fn)));
            handler(MediaContextMenuRequest {
                anchor: target,
                x,
                y,
                is_expired: is_expired(),
                can_copy_image: can_copy(),
                copy_image,
                can_open_quick_look: can_open_quick_look(),
                open_quick_look: Rc::clone(&on_open_quick_look),
                layout_toggle,
            });
            return;
        }

        copy_act.set_enabled(can_copy());
        open_act.set_enabled(can_open_quick_look());

        let menu = gio::Menu::new();
        menu.append(Some("Copy Image"), Some("media.copy-image"));
        menu.append(Some("Open in Quick Look"), Some("media.open-quick-look"));
        if let (Some((ref get_mode, _)), Some(ref t_act)) = (&mode_toggle, &toggle_act) {
            t_act.set_enabled(true);
            let label = match get_mode() {
                PhotoStackMode::Stack => "Show as Grid",
                PhotoStackMode::Grid => "Show as Stack",
            };
            menu.append(Some(label), Some("media.toggle-mode"));
        }

        let popover = gtk::PopoverMenu::from_model(Some(&menu));
        popover.set_parent(&target);
        popover.set_has_arrow(false);
        popover.set_pointing_to(Some(&gdk::Rectangle::new(x as i32, y as i32, 1, 1)));
        popover.connect_closed(|p| {
            if p.parent().is_some() {
                p.unparent();
            }
        });
        popover.popup();
    });
    anchor_widget.add_controller(right_click);
}

fn is_drag_started_on_overlay_control(
    picked: &gtk::Widget,
    deck_fixed: &gtk::Widget,
    boundary: &gtk::Widget,
) -> bool {
    let mut current = Some(picked.clone());
    let mut hit_button = false;
    while let Some(w) = current {
        if w == *deck_fixed {
            return false;
        }
        if w == *boundary {
            break;
        }
        if w.is::<gtk::Button>() || w.is::<gtk::ToggleButton>() || w.is::<gtk::MenuButton>() {
            hit_button = true;
        }
        current = w.parent();
    }
    hit_button
}

/// Builds a shared, zero-secret [`OriginalDownloaderFn`] backed by `MumboApiClient`.
/// Preserves [`ATTACHMENT_EXPIRED_SENTINEL`] on HTTP `410 Gone` so `AttachmentCache`
/// transitions expired attachments to terminal [`OriginalDownloadState::Expired`].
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
            .map_err(|err| {
                if is_attachment_expired_error(&err) {
                    ATTACHMENT_EXPIRED_SENTINEL.to_string()
                } else {
                    sanitize_original_download_error(&err.to_string())
                }
            })
    })
}

/// Builds a subtle frosted `HDR` capsule pill matching `docs/ui-reference/hdr-and-live-photos/`.
pub(crate) fn build_hdr_badge_pill(compact: bool) -> gtk::Label {
    let label = gtk::Label::new(Some("HDR"));
    label.add_css_class("mumbo-hdr-badge-pill");
    if compact {
        label.add_css_class("mumbo-hdr-badge-pill-compact");
    }
    label.set_can_target(false);
    label.set_single_line_mode(true);
    label.set_valign(gtk::Align::Center);
    label.set_visible(false);
    label
}

/// Builds a subtle frosted `LIVE` capsule pill matching `docs/ui-reference/hdr-and-live-photos/`.
pub(crate) fn build_live_badge_pill(compact: bool) -> (gtk::Box, gtk::Image) {
    let pill = gtk::Box::new(gtk::Orientation::Horizontal, if compact { 3 } else { 4 });
    pill.add_css_class("mumbo-live-badge-pill");
    if compact {
        pill.add_css_class("mumbo-live-badge-pill-compact");
    }
    pill.set_can_target(false);
    pill.set_valign(gtk::Align::Center);
    pill.set_visible(false);

    let icon = gtk::Image::from_icon_name("media-record-symbolic");
    icon.set_pixel_size(if compact { 9 } else { 10 });
    icon.set_valign(gtk::Align::Center);

    let text = gtk::Label::new(Some("LIVE"));
    text.set_single_line_mode(true);
    text.set_valign(gtk::Align::Center);

    pill.append(&icon);
    pill.append(&text);
    (pill, icon)
}

pub(crate) fn set_live_badge_playing(icon: &gtk::Image, playing: bool) {
    icon.set_icon_name(Some(if playing {
        "media-playback-start-symbolic"
    } else {
        "media-record-symbolic"
    }));
}

/// Builds a non-nested circular Live Photo audio toggle button.
pub(crate) fn build_live_audio_toggle_button(
    compact: bool,
    is_zh_hans: bool,
) -> (gtk::Button, gtk::Image) {
    let btn = gtk::Button::new();
    btn.add_css_class("mumbo-live-audio-btn");
    if compact {
        btn.add_css_class("mumbo-live-audio-btn-compact");
    }
    btn.add_css_class("flat");
    let size = if compact { 22 } else { 26 };
    btn.set_size_request(size, size);
    btn.set_focusable(true);
    btn.set_visible(false);

    let icon = gtk::Image::from_icon_name("audio-volume-muted-symbolic");
    icon.set_pixel_size(if compact { 10 } else { 12 });
    btn.set_child(Some(&icon));

    let label = if is_zh_hans {
        "取消静音实况照片"
    } else {
        "Unmute Live Photo"
    };
    btn.set_tooltip_text(Some(label));
    btn.update_property(&[gtk::accessible::Property::Label(label)]);
    (btn, icon)
}

pub(crate) fn apply_live_audio_button_state(
    btn: &gtk::Button,
    icon: &gtk::Image,
    muted: bool,
    is_zh_hans: bool,
) {
    icon.set_icon_name(Some(if muted {
        "audio-volume-muted-symbolic"
    } else {
        "audio-volume-high-symbolic"
    }));
    let label = if muted {
        if is_zh_hans {
            "取消静音实况照片"
        } else {
            "Unmute Live Photo"
        }
    } else if is_zh_hans {
        "静音实况照片"
    } else {
        "Mute Live Photo"
    };
    btn.set_tooltip_text(Some(label));
    btn.update_property(&[gtk::accessible::Property::Label(label)]);
}

/// Builds a calm, high-contrast expired-media placeholder matching
/// `docs/ui-reference/hdr-and-live-photos/` (`410 Gone` — zero broken icon,
/// zero spinner, zero Retry button).
pub(crate) fn build_expired_media_placeholder(
    is_zh_hans: bool,
    retention_seconds: Option<i64>,
    compact: bool,
) -> gtk::Box {
    let copy = expired_media_copy(is_zh_hans, retention_seconds, compact);
    let card = gtk::Box::new(gtk::Orientation::Vertical, if compact { 4 } else { 6 });
    card.add_css_class("mumbo-expired-media-card");
    if compact {
        card.add_css_class("mumbo-expired-media-card-compact");
    }
    card.set_halign(gtk::Align::Fill);
    card.set_valign(gtk::Align::Fill);
    card.set_hexpand(true);
    card.set_vexpand(true);
    card.set_visible(false);

    let center = gtk::Box::new(gtk::Orientation::Vertical, if compact { 3 } else { 5 });
    center.set_halign(gtk::Align::Center);
    center.set_valign(gtk::Align::Center);
    center.set_vexpand(true);

    let icon = gtk::Image::from_icon_name("document-open-recent-symbolic");
    icon.add_css_class("mumbo-expired-media-icon");
    icon.set_pixel_size(if compact { 18 } else { 22 });

    let title = gtk::Label::new(Some(copy.title));
    title.add_css_class("mumbo-expired-media-title");
    title.set_single_line_mode(true);
    center.append(&icon);
    center.append(&title);

    if let Some(retention) = copy.retention_line {
        let cap = gtk::Label::new(Some(&retention));
        cap.add_css_class("mumbo-expired-media-caption");
        cap.set_single_line_mode(true);
        center.append(&cap);
    }

    card.update_property(&[gtk::accessible::Property::Label(copy.title)]);
    card.append(&center);
    card
}

/// Releases an active `gtk::MediaFile` and restores the still `gdk::Texture` if available.
pub(crate) fn stop_media_file(
    media_slot: &RefCell<Option<gtk::MediaFile>>,
    picture: Option<&gtk::Picture>,
    still_texture: Option<&gdk::Texture>,
) {
    if let Some(media) = media_slot.borrow_mut().take() {
        media.pause();
        media.clear();
    }
    if let Some(pic) = picture {
        if let Some(tex) = still_texture {
            pic.set_paintable(Some(tex));
            pic.set_visible(true);
        }
    }
}

/// Starts muted/policy-gated playback of a cached `0600` Live Photo companion video
/// via `gtk::MediaFile::for_file`, falling back cleanly to the still image if
/// GStreamer codecs are absent or emit an error.
pub(crate) fn start_media_file_playback(
    media_slot: &Rc<RefCell<Option<gtk::MediaFile>>>,
    path: &std::path::Path,
    muted: bool,
    picture_weak: &glib::WeakRef<gtk::Picture>,
    still_fallback: impl Fn() -> Option<gdk::Texture> + 'static,
    on_error: impl Fn() + 'static,
) -> bool {
    let file = gio::File::for_path(path);
    let media = gtk::MediaFile::for_file(&file);
    media.set_loop(true);
    media.set_muted(muted);

    if let Some(prev) = media_slot.borrow_mut().replace(media.clone()) {
        prev.pause();
        prev.clear();
    }

    let pic_err = picture_weak.clone();
    let slot_err = Rc::clone(media_slot);
    media.connect_notify_local(Some("error"), move |stream, _| {
        if stream.error().is_some() {
            let still = still_fallback();
            if let Some(pic) = pic_err.upgrade() {
                stop_media_file(&slot_err, Some(&pic), still.as_ref());
            } else {
                stop_media_file(&slot_err, None, None);
            }
            on_error();
        }
    });

    if let Some(pic) = picture_weak.upgrade() {
        pic.set_paintable(Some(&media));
        pic.set_visible(true);
    }
    media.play();
    true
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
        OriginalDownloadState::Idle
        | OriginalDownloadState::Ready(_)
        | OriginalDownloadState::Expired => {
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
    is_zh_hans: bool,
) {
    match state {
        OriginalDownloadState::Expired => {
            let label = if is_zh_hans {
                "图片已过期"
            } else {
                "Media expired"
            };
            widget.update_property(&[gtk::accessible::Property::Label(label)]);
            widget.set_tooltip_text(Some(label));
        }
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
    fills_bounds: bool,
    focus_ref: Option<glib::WeakRef<gtk::Widget>>,
) {
    let Some(active_id) = attachment_ids.get(active_index) else {
        return;
    };
    let state = cache.original_download_state(active_id);
    match QuickLookOpenGate::evaluate(&state) {
        QuickLookOpenGate::Allowed(_) => {
            on_open(GalleryOpenRequest {
                attachment_ids: attachment_ids.to_vec(),
                initial_index: active_index,
                origin_rect: bounds,
                origin_fills_bounds: fills_bounds,
                return_focus_widget: focus_ref,
            });
        }
        QuickLookOpenGate::BlockedDownloading | QuickLookOpenGate::BlockedExpired => {
            // Stay blocked while downloading `.original` or when terminally expired (`410 Gone`).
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
    pub texture_cache: SharedTextureCache,
    pub api_client: Option<MumboApiClient>,
    pub bearer_token: Option<String>,
    pub is_outgoing: bool,
    pub show_single_image_tail: bool,
    pub is_rtl: bool,
    pub reduced_motion: bool,
    pub is_voice_active: bool,
    pub is_deafened: bool,
    pub is_e2ee: bool,
    pub is_zh_hans: bool,
    pub attachment_retention_seconds: Option<i64>,
    /// Optional owner-scoped live Quick Look bounds registry.
    pub bounds_registry: Option<SharedQuickLookBoundsRegistry>,
    /// Optional scrolling viewport widget (`gtk::ScrolledWindow`) used to clip
    /// resolved thumbnail bounds to the visible viewport.
    pub viewport_weak: Option<glib::WeakRef<gtk::Widget>>,
    /// Notified (`true` / `false`) during pointer hover or horizontal deck drag
    /// so the parent timeline suppresses swipe-for-timestamp reveal.
    pub on_drag_active: Option<Rc<dyn Fn(bool)>>,
    /// Called with the card and its height change (px) when a decoded image turns
    /// out to need a different size than the row had reserved.
    pub on_height_change: Option<HeightChangeFn>,
    /// Optional unified secondary-click menu handler combining message actions
    /// (Quick Reactions, `More Emoji…`, `Reply`, `Edit`, `Read By…`, `Delete`)
    /// with image actions (`Copy Image`, `Open in Quick Look`, `Stack ↔ Grid`).
    pub on_context_menu: Option<MediaContextMenuHandler>,
}

/// Callback receiving a resized card and its height delta in px.
pub type HeightChangeFn = Rc<dyn Fn(&gtk::Widget, i32)>;
/// Payload emitted when a thumbnail card, stack card, or grid tile opens Quick Look.
pub struct GalleryOpenRequest {
    pub attachment_ids: Vec<String>,
    pub initial_index: usize,
    pub origin_rect: Option<(i32, i32, i32, i32)>,
    pub origin_fills_bounds: bool,
    pub return_focus_widget: Option<glib::WeakRef<gtk::Widget>>,
}

/// Callback invoked when the user clicks or presses `Space` to open Quick Look.
pub type OpenGalleryFn = Rc<dyn Fn(GalleryOpenRequest)>;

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

/// Computes `widget`'s bounds in `window` coordinates clipped to an optional
/// visible scrolling `viewport`, returning a 3-state [`ResolvedBounds`].
pub fn clipped_widget_bounds_in_window<W: IsA<gtk::Widget>, P: IsA<gtk::Widget>>(
    widget: &W,
    window: &P,
    viewport: Option<&gtk::Widget>,
) -> ResolvedBounds {
    if !widget.is_mapped() || !widget.is_visible() {
        return ResolvedBounds::OffScreen;
    }
    let Some(rect) = widget_bounds_in_window(widget, window) else {
        return ResolvedBounds::OffScreen;
    };
    if let Some(vp) = viewport {
        if !vp.is_mapped() {
            return ResolvedBounds::OffScreen;
        }
        let Some(vp_rect) = widget_bounds_in_window(vp, window) else {
            return ResolvedBounds::OffScreen;
        };
        match clip_rect_to_viewport(rect, vp_rect) {
            Some(clipped) => ResolvedBounds::Rect(clipped),
            None => ResolvedBounds::OffScreen,
        }
    } else {
        ResolvedBounds::Rect(rect)
    }
}

fn clipped_rect_opt<W: IsA<gtk::Widget>, P: IsA<gtk::Widget>>(
    widget: &W,
    window: &P,
    viewport_weak: Option<&glib::WeakRef<gtk::Widget>>,
) -> Option<(i32, i32, i32, i32)> {
    let vp = viewport_weak.and_then(|v| v.upgrade());
    match clipped_widget_bounds_in_window(widget, window, vp.as_ref()) {
        ResolvedBounds::Rect(rect) => Some(rect),
        ResolvedBounds::OffScreen | ResolvedBounds::Detached => None,
    }
}

fn make_widget_bounds_resolver(
    widget_weak: glib::WeakRef<gtk::Widget>,
    window_weak: glib::WeakRef<gtk::Widget>,
    viewport_weak: Option<glib::WeakRef<gtk::Widget>>,
) -> crate::chat_presentation::BoundsResolverFn {
    Rc::new(move || {
        let Some(widget) = widget_weak.upgrade() else {
            return ResolvedBounds::Detached;
        };
        let Some(window) = window_weak.upgrade() else {
            return ResolvedBounds::Detached;
        };
        let viewport = viewport_weak.as_ref().and_then(|v| v.upgrade());
        clipped_widget_bounds_in_window(&widget, &window, viewport.as_ref())
    })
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
    let known_dims = opts
        .metadata
        .get(&att_id)
        .map(|m| (m.width, m.height))
        .filter(|(w, h)| *w > 0 && *h > 0)
        .or_else(|| IMAGE_DIMENSIONS.with(|m| m.borrow_mut().get(&att_id)));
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

    // Outer overlay keeps downloading pill, Retry button, and bubble tail strictly
    // as non-nested siblings outside the clickable `gtk::Button`.
    let physical_right = (opts.is_outgoing && !opts.is_rtl) || (!opts.is_outgoing && opts.is_rtl);
    let tail_pad_start = if opts.show_single_image_tail && !opts.is_outgoing {
        TAIL_WIDTH
    } else {
        0
    };
    let tail_pad_end = if opts.show_single_image_tail && opts.is_outgoing {
        TAIL_WIDTH
    } else {
        0
    };
    let outer_overlay = gtk::Overlay::new();
    outer_overlay.set_size_request(
        init_w.max(IMAGE_MIN_TAP_SIZE) as i32 + tail_pad_start + tail_pad_end,
        init_h.max(IMAGE_MIN_TAP_SIZE) as i32,
    );

    let button = gtk::Button::new();
    button.add_css_class("mumbo-single-image-card");
    button.add_css_class("flat");
    button.set_focusable(true);
    button.set_margin_start(tail_pad_start);
    button.set_margin_end(tail_pad_end);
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

    let expired_box =
        build_expired_media_placeholder(opts.is_zh_hans, opts.attachment_retention_seconds, false);
    inner_overlay.add_overlay(&expired_box);
    button.set_child(Some(&inner_overlay));
    outer_overlay.set_child(Some(&button));

    let meta_opt = opts.metadata.get(&att_id);
    let hdr_pill = build_hdr_badge_pill(false);
    hdr_pill.set_halign(gtk::Align::End);
    hdr_pill.set_valign(gtk::Align::Start);
    hdr_pill.set_margin_end(8 + tail_pad_end);
    hdr_pill.set_margin_top(8);
    outer_overlay.add_overlay(&hdr_pill);

    let (live_pill, live_icon) = build_live_badge_pill(false);
    live_pill.set_halign(gtk::Align::Start);
    live_pill.set_valign(gtk::Align::Start);
    live_pill.set_margin_start(8 + tail_pad_start);
    live_pill.set_margin_top(8);
    outer_overlay.add_overlay(&live_pill);

    let (audio_btn, audio_icon) = build_live_audio_toggle_button(false, opts.is_zh_hans);
    audio_btn.set_halign(gtk::Align::Start);
    audio_btn.set_valign(gtk::Align::End);
    audio_btn.set_margin_start(8 + tail_pad_start);
    audio_btn.set_margin_bottom(8);
    outer_overlay.add_overlay(&audio_btn);

    let badges = build_original_status_badges(false, 8 + tail_pad_end, 8);
    outer_overlay.add_overlay(&badges.downloading_pill);
    outer_overlay.add_overlay(&badges.retry_button);
    let badges_weak = badges.downgrade();

    let corner_gradient = Rc::new(RefCell::new(CornerTailGradient::fallback()));
    let tail_area_weak = if opts.show_single_image_tail {
        let tail = build_single_image_tail_area(Rc::clone(&corner_gradient), physical_right);
        tail.set_halign(if opts.is_outgoing {
            gtk::Align::End
        } else {
            gtk::Align::Start
        });
        tail.set_valign(gtk::Align::End);
        outer_overlay.add_overlay(&tail);
        outer_overlay.set_clip_overlay(&tail, false);
        Some(tail.downgrade())
    } else {
        None
    };

    let init_state = opts.cache.original_download_state(&att_id);
    let init_expired = init_state.is_expired();
    let badge_vis = attachment_badge_visibility(meta_opt, init_expired);
    hdr_pill.set_visible(badge_vis.show_hdr);
    live_pill.set_visible(badge_vis.show_live);
    let can_play_live = is_live_photo_playback_allowed(opts.is_e2ee, init_expired, meta_opt);
    let is_hdr_meta = meta_opt.is_some_and(AttachmentResponse::is_hdr_image);
    let is_live_meta = meta_opt.is_some_and(AttachmentResponse::is_live_photo);
    let base_a11y = match (is_live_meta, is_hdr_meta) {
        (true, true) => "Live Photo, HDR",
        (true, false) => "Live Photo",
        (false, true) => "HDR image attachment",
        (false, false) => "Image attachment",
    };

    if init_expired {
        spinner.stop();
        spinner.set_visible(false);
        fail_box.set_visible(false);
        picture.set_visible(false);
        expired_box.set_visible(true);
    }

    apply_original_badge_state(&badges_weak, &init_state);
    apply_card_a11y_for_state(&button, base_a11y, &init_state, opts.is_zh_hans);

    let still_tex: Rc<RefCell<Option<gdk::Texture>>> = Rc::new(RefCell::new(None));
    let active_media: Rc<RefCell<Option<gtk::MediaFile>>> = Rc::new(RefCell::new(None));
    let audio_policy: Rc<RefCell<LivePhotoAudioPolicy>> = Rc::new(RefCell::new(
        LivePhotoAudioPolicy::new(opts.is_voice_active, opts.is_deafened),
    ));
    let hover_active: Rc<Cell<bool>> = Rc::new(Cell::new(false));
    let is_zh_hans = opts.is_zh_hans;

    let expected_cache_gen = opts.cache.generation();
    let cache_cb = Arc::clone(&opts.cache);
    let outer_weak_sz = outer_overlay.downgrade();
    let btn_weak = button.downgrade();
    let overlay_weak = inner_overlay.downgrade();
    let pic_weak = picture.downgrade();
    let spin_weak = spinner.downgrade();
    let fail_weak = fail_box.downgrade();
    let exp_weak_thumb = expired_box.downgrade();
    let hdr_weak_thumb = hdr_pill.downgrade();
    let live_weak_thumb = live_pill.downgrade();
    let still_thumb = Rc::clone(&still_tex);
    let height_change_thumb = opts.on_height_change.clone();
    let att_id_thumb = att_id.clone();
    let corner_grad_thumb = Rc::clone(&corner_gradient);
    let tail_weak_thumb = tail_area_weak.clone();
    let tex_cache_thumb = opts.texture_cache.clone();
    let srv_thumb = opts.server_url.clone();
    let id_thumb = opts.identity.clone();
    if !init_expired && !opts.is_e2ee {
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
                if cache_cb.original_download_state(&att_id_thumb).is_expired() {
                    if let Some(spin) = spin_weak.upgrade() {
                        spin.stop();
                        spin.set_visible(false);
                    }
                    if let Some(fail) = fail_weak.upgrade() {
                        fail.set_visible(false);
                    }
                    if let Some(pic) = pic_weak.upgrade() {
                        pic.set_visible(false);
                    }
                    if let Some(exp) = exp_weak_thumb.upgrade() {
                        exp.set_visible(true);
                    }
                    if let Some(h) = hdr_weak_thumb.upgrade() {
                        h.set_visible(false);
                    }
                    if let Some(l) = live_weak_thumb.upgrade() {
                        l.set_visible(false);
                    }
                    return;
                }
                match res {
                    Ok((bytes, mime)) => {
                        let key = DecodedTextureCacheKey::new(
                            TextureCacheKind::AttachmentThumb,
                            &srv_thumb,
                            &id_thumb,
                            &att_id_thumb,
                            "thumb",
                        );
                        let cache_dec = Arc::clone(&cache_cb);
                        let att_dec = att_id_thumb.clone();
                        let pic_dec = pic_weak.clone();
                        let spin_dec = spin_weak.clone();
                        let fail_dec = fail_weak.clone();
                        let exp_dec = exp_weak_thumb.clone();
                        let hdr_dec = hdr_weak_thumb.clone();
                        let live_dec = live_weak_thumb.clone();
                        let ov_dec = overlay_weak.clone();
                        let btn_dec = btn_weak.clone();
                        let outer_dec = outer_weak_sz.clone();
                        let tw_dec = tail_weak_thumb.clone();
                        let grad_dec = Rc::clone(&corner_grad_thumb);
                        let still_dec = Rc::clone(&still_thumb);
                        let height_change = height_change_thumb.clone();
                        decode_texture_async(
                            bytes,
                            Some(mime),
                            tex_cache_thumb,
                            key,
                            move |maybe_tex| {
                                if cache_dec.generation() != expected_cache_gen {
                                    return;
                                }
                                let (Some(pic), Some(spin), Some(fail)) =
                                    (pic_dec.upgrade(), spin_dec.upgrade(), fail_dec.upgrade())
                                else {
                                    return;
                                };
                                spin.stop();
                                spin.set_visible(false);
                                if cache_dec.original_download_state(&att_dec).is_expired() {
                                    fail.set_visible(false);
                                    pic.set_visible(false);
                                    if let Some(exp) = exp_dec.upgrade() {
                                        exp.set_visible(true);
                                    }
                                    if let Some(h) = hdr_dec.upgrade() {
                                        h.set_visible(false);
                                    }
                                    if let Some(l) = live_dec.upgrade() {
                                        l.set_visible(false);
                                    }
                                    return;
                                }
                                if let Some(tex) = maybe_tex {
                                    if !has_known_dims {
                                        IMAGE_DIMENSIONS.with(|m| {
                                            m.borrow_mut().remember(
                                                &att_dec,
                                                tex.width().max(0) as u32,
                                                tex.height().max(0) as u32,
                                            );
                                        });
                                        if let Some((fit_w, fit_h)) = compute_aspect_fit_dimensions(
                                            tex.width().max(0) as u32,
                                            tex.height().max(0) as u32,
                                            INLINE_IMAGE_MAX_WIDTH,
                                            INLINE_IMAGE_MAX_HEIGHT,
                                        ) {
                                            pic.set_size_request(fit_w as i32, fit_h as i32);
                                            if let Some(ov) = ov_dec.upgrade() {
                                                ov.set_size_request(fit_w as i32, fit_h as i32);
                                            }
                                            let tap_w = fit_w.max(IMAGE_MIN_TAP_SIZE) as i32;
                                            let tap_h = fit_h.max(IMAGE_MIN_TAP_SIZE) as i32;
                                            if let Some(btn) = btn_dec.upgrade() {
                                                btn.set_size_request(tap_w, tap_h);
                                            }
                                            if let Some(outer) = outer_dec.upgrade() {
                                                let delta = tap_h - outer.height_request();
                                                outer.set_size_request(
                                                    tap_w + tail_pad_start + tail_pad_end,
                                                    tap_h,
                                                );
                                                if let Some(ref notify) = height_change {
                                                    notify(outer.upcast_ref(), delta);
                                                }
                                            }
                                        }
                                    }
                                    if let Some(ref tw) = tw_dec {
                                        let sampled = sample_and_cache_corner_gradient(
                                            &att_dec,
                                            &tex,
                                            physical_right,
                                        );
                                        *grad_dec.borrow_mut() = sampled;
                                        if let Some(tail) = tw.upgrade() {
                                            tail.queue_draw();
                                        }
                                    }
                                    *still_dec.borrow_mut() = Some(tex.clone());
                                    pic.set_paintable(Some(&tex));
                                    pic.set_visible(true);
                                    fail.set_visible(false);
                                } else {
                                    fail.set_visible(true);
                                }
                            },
                        );
                    }
                    Err(err) => {
                        if let Some(spin) = spin_weak.upgrade() {
                            spin.stop();
                            spin.set_visible(false);
                        }
                        if is_attachment_expired_message(&err) {
                            if let Some(fail) = fail_weak.upgrade() {
                                fail.set_visible(false);
                            }
                            if let Some(pic) = pic_weak.upgrade() {
                                pic.set_visible(false);
                            }
                            if let Some(exp) = exp_weak_thumb.upgrade() {
                                exp.set_visible(true);
                            }
                            if let Some(h) = hdr_weak_thumb.upgrade() {
                                h.set_visible(false);
                            }
                            if let Some(l) = live_weak_thumb.upgrade() {
                                l.set_visible(false);
                            }
                        } else if let Some(fail) = fail_weak.upgrade() {
                            fail.set_visible(true);
                        }
                    }
                }
            },
        );
    } else if opts.is_e2ee && !init_expired {
        spinner.stop();
        spinner.set_visible(false);
        fail_box.set_visible(true);
    }

    // Subscribe to `.original` state updates via coalesced event-driven `glib::idle_add_once`.
    let watched_id = att_id.clone();
    let obs_btn_weak = button.downgrade();
    let obs_badges_weak = badges_weak.clone();
    let obs_exp_weak = expired_box.downgrade();
    let obs_pic_weak = picture.downgrade();
    let obs_spin_weak = spinner.downgrade();
    let obs_fail_weak = fail_box.downgrade();
    let obs_hdr_weak = hdr_pill.downgrade();
    let obs_live_weak = live_pill.downgrade();
    let obs_audio_weak = audio_btn.downgrade();
    let obs_media = Rc::clone(&active_media);
    let obs_policy = Rc::clone(&audio_policy);
    let (sink_id, observer_id, obs_unsub) = subscribe_original_state_on_main(
        Arc::clone(&opts.cache),
        move |change| change.attachment_id == watched_id,
        move |batch| {
            let Some(btn) = obs_btn_weak.upgrade() else {
                return false;
            };
            for change in batch {
                apply_original_badge_state(&obs_badges_weak, &change.state);
                apply_card_a11y_for_state(&btn, base_a11y, &change.state, is_zh_hans);
                if change.state.is_expired() {
                    stop_media_file(&obs_media, None, None);
                    obs_policy.borrow_mut().end_playback();
                    if let Some(sp) = obs_spin_weak.upgrade() {
                        sp.stop();
                        sp.set_visible(false);
                    }
                    if let Some(f) = obs_fail_weak.upgrade() {
                        f.set_visible(false);
                    }
                    if let Some(p) = obs_pic_weak.upgrade() {
                        p.set_paintable(None::<&gdk::Texture>);
                        p.set_visible(false);
                    }
                    if let Some(h) = obs_hdr_weak.upgrade() {
                        h.set_visible(false);
                    }
                    if let Some(l) = obs_live_weak.upgrade() {
                        l.set_visible(false);
                    }
                    if let Some(a) = obs_audio_weak.upgrade() {
                        a.set_visible(false);
                    }
                    if let Some(exp) = obs_exp_weak.upgrade() {
                        exp.set_visible(true);
                    }
                }
            }
            true
        },
    );
    attach_observer_auto_cleanup(
        &button,
        Arc::clone(&opts.cache),
        sink_id,
        observer_id,
        obs_unsub,
    );

    // Non-nested audio toggle button (controls Live Photo media stream only; zero voice interaction).
    let audio_policy_click = Rc::clone(&audio_policy);
    let audio_media_click = Rc::clone(&active_media);
    let audio_icon_weak = audio_icon.downgrade();
    audio_btn.connect_clicked(move |btn| {
        let muted = audio_policy_click.borrow_mut().toggle_audio();
        if let Some(media) = audio_media_click.borrow().as_ref() {
            media.set_muted(muted);
        }
        if let Some(icon) = audio_icon_weak.upgrade() {
            apply_live_audio_button_state(btn, &icon, muted, is_zh_hans);
        }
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
    let vp_single = opts.viewport_weak.clone();
    if let Some(ref registry) = opts.bounds_registry {
        let owner_id = registry.borrow_mut().allocate_owner_id();
        let resolver = make_widget_bounds_resolver(
            button.clone().upcast::<gtk::Widget>().downgrade(),
            win_weak.clone(),
            vp_single.clone(),
        );
        registry
            .borrow_mut()
            .set_primary_resolver(att_id.clone(), owner_id, false, resolver);
        let reg_destroy = Rc::downgrade(registry);
        button.connect_destroy(move |_| {
            if let Some(reg) = reg_destroy.upgrade() {
                reg.borrow_mut().unregister_owner(owner_id);
            }
        });
    }
    let open_click = Rc::clone(on_open);
    let ids_click = opts.attachment_ids.clone();
    let click_cache = Arc::clone(&opts.cache);
    let click_url = opts.server_url.clone();
    let click_identity = opts.identity.clone();
    let click_client = opts.api_client.clone();
    let click_token = opts.bearer_token.clone();
    let vp_click = vp_single.clone();
    button.connect_clicked(move |btn| {
        let bounds = win_weak
            .upgrade()
            .and_then(|w| clipped_rect_opt(btn, &w, vp_click.as_ref()));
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
            false,
            Some(focus_ref),
        );
    });

    let win_weak_key = window.upcast_ref::<gtk::Widget>().downgrade();
    let vp_key = vp_single.clone();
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
                    .and_then(|w| clipped_rect_opt(&btn, &w, vp_key.as_ref()));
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
                false,
                focus_ref,
            );
            return glib::Propagation::Stop;
        }
        glib::Propagation::Proceed
    });
    button.add_controller(key_ctrl);

    // Propagate hover interaction lock to timeline; leaving NEVER cancels eager downloads,
    // and cleanly stops any active Live Photo preview.
    let single_motion = gtk::EventControllerMotion::new();
    let lock_enter = opts.on_drag_active.clone();
    let hover_enter_flag = Rc::clone(&hover_active);
    let media_enter = Rc::clone(&active_media);
    let policy_enter = Rc::clone(&audio_policy);
    let still_enter = Rc::clone(&still_tex);
    let pic_enter_weak = picture.downgrade();
    let audio_enter_weak = audio_btn.downgrade();
    let audio_icon_enter_weak = audio_icon.downgrade();
    let live_icon_enter_weak = live_icon.downgrade();
    let cache_enter = Arc::clone(&opts.cache);
    let url_enter = opts.server_url.clone();
    let id_enter = opts.identity.clone();
    let att_enter = att_id.clone();
    let api_enter = opts.api_client.clone();
    let tok_enter = opts.bearer_token.clone();
    single_motion.connect_enter(move |_, _, _| {
        if let Some(ref cb) = lock_enter {
            cb(true);
        }
        hover_enter_flag.set(true);
        if !can_play_live || cache_enter.original_download_state(&att_enter).is_expired() {
            return;
        }
        let pic_play = pic_enter_weak.clone();
        let media_play = Rc::clone(&media_enter);
        let policy_play = Rc::clone(&policy_enter);
        let still_play = Rc::clone(&still_enter);
        let hover_check = Rc::clone(&hover_enter_flag);
        let audio_btn_play = audio_enter_weak.clone();
        let audio_icon_play = audio_icon_enter_weak.clone();
        let live_icon_play = live_icon_enter_weak.clone();
        let cache_play = Arc::clone(&cache_enter);
        let att_play = att_enter.clone();
        let start_with_path = move |path: std::path::PathBuf| {
            if !hover_check.get()
                || cache_play.original_download_state(&att_play).is_expired()
                || !pic_play.upgrade().is_some_and(|p| p.is_mapped())
            {
                return;
            }
            policy_play.borrow_mut().begin_playback(true);
            let muted = policy_play.borrow().is_effective_muted();
            if let (Some(abtn), Some(aicon)) = (audio_btn_play.upgrade(), audio_icon_play.upgrade())
            {
                apply_live_audio_button_state(&abtn, &aicon, muted, is_zh_hans);
                abtn.set_visible(true);
            }
            if let Some(licon) = live_icon_play.upgrade() {
                set_live_badge_playing(&licon, true);
            }
            let still_err = Rc::clone(&still_play);
            let audio_btn_err = audio_btn_play.clone();
            let live_icon_err = live_icon_play.clone();
            let policy_err = Rc::clone(&policy_play);
            start_media_file_playback(
                &media_play,
                &path,
                muted,
                &pic_play,
                move || still_err.borrow().clone(),
                move || {
                    policy_err.borrow_mut().end_playback();
                    if let Some(abtn) = audio_btn_err.upgrade() {
                        abtn.set_visible(false);
                    }
                    if let Some(licon) = live_icon_err.upgrade() {
                        set_live_badge_playing(&licon, false);
                    }
                },
            );
        };
        if let Some(path) =
            cache_enter.cached_live_video_file_path(&url_enter, &id_enter, &att_enter)
        {
            start_with_path(path);
        } else {
            fetch_live_video_async(
                url_enter.clone(),
                id_enter.clone(),
                att_enter.clone(),
                Arc::clone(&cache_enter),
                api_enter.clone(),
                tok_enter.clone(),
                move |res| {
                    if let Ok(path) = res {
                        start_with_path(path);
                    }
                },
            );
        }
    });
    let lock_leave = opts.on_drag_active.clone();
    let hover_leave_flag = Rc::clone(&hover_active);
    let media_leave = Rc::clone(&active_media);
    let policy_leave = Rc::clone(&audio_policy);
    let still_leave = Rc::clone(&still_tex);
    let pic_leave_weak = picture.downgrade();
    let audio_leave_weak = audio_btn.downgrade();
    let live_icon_leave_weak = live_icon.downgrade();
    single_motion.connect_leave(move |_| {
        if let Some(ref cb) = lock_leave {
            cb(false);
        }
        hover_leave_flag.set(false);
        policy_leave.borrow_mut().end_playback();
        let still = still_leave.borrow().clone();
        if let Some(pic) = pic_leave_weak.upgrade() {
            stop_media_file(&media_leave, Some(&pic), still.as_ref());
        } else {
            stop_media_file(&media_leave, None, None);
        }
        if let Some(abtn) = audio_leave_weak.upgrade() {
            abtn.set_visible(false);
        }
        if let Some(licon) = live_icon_leave_weak.upgrade() {
            set_live_badge_playing(&licon, false);
        }
    });
    outer_overlay.add_controller(single_motion);

    let hover_unmap = Rc::clone(&hover_active);
    let media_unmap = Rc::clone(&active_media);
    let policy_unmap = Rc::clone(&audio_policy);
    let audio_unmap_weak = audio_btn.downgrade();
    let live_icon_unmap_weak = live_icon.downgrade();
    outer_overlay.connect_unmap(move |_| {
        hover_unmap.set(false);
        policy_unmap.borrow_mut().end_playback();
        stop_media_file(&media_unmap, None, None);
        if let Some(abtn) = audio_unmap_weak.upgrade() {
            abtn.set_visible(false);
        }
        if let Some(licon) = live_icon_unmap_weak.upgrade() {
            set_live_badge_playing(&licon, false);
        }
    });

    // Right-click context menu: Copy Image / Open in Quick Look.
    let copy_cache = Arc::clone(&opts.cache);
    let copy_att = att_id.clone();
    let copy_still = Rc::clone(&still_tex);
    let can_copy_cache = Arc::clone(&opts.cache);
    let can_copy_att = att_id.clone();
    let can_copy_still = Rc::clone(&still_tex);
    let menu_win_weak = window.upcast_ref::<gtk::Widget>().downgrade();
    let menu_btn_weak = button.downgrade();
    let menu_open = Rc::clone(on_open);
    let menu_ids = opts.attachment_ids.clone();
    let menu_cache = Arc::clone(&opts.cache);
    let menu_url = opts.server_url.clone();
    let menu_identity = opts.identity.clone();
    let menu_client = opts.api_client.clone();
    let menu_token = opts.bearer_token.clone();
    let can_open_cache = Arc::clone(&opts.cache);
    let can_open_att = att_id.clone();
    let is_exp_cache = Arc::clone(&opts.cache);
    let is_exp_att = att_id.clone();
    attach_media_context_menu(
        &outer_overlay,
        Rc::new(move || {
            let still = copy_still.borrow().clone();
            load_best_copy_texture(&copy_cache, &copy_att, still)
        }),
        Rc::new(move || {
            let st = can_copy_cache.original_download_state(&can_copy_att);
            !st.is_expired()
                && (matches!(st, OriginalDownloadState::Ready(_))
                    || can_copy_still.borrow().is_some())
        }),
        Rc::new(move || {
            let (bounds, focus_ref) = if let Some(btn) = menu_btn_weak.upgrade() {
                let b = menu_win_weak
                    .upgrade()
                    .and_then(|w| clipped_rect_opt(&btn, &w, vp_single.as_ref()));
                (b, Some(btn.upcast::<gtk::Widget>().downgrade()))
            } else {
                (None, None)
            };
            handle_card_activate(
                &menu_cache,
                &menu_url,
                &menu_identity,
                &menu_ids,
                0,
                &menu_client,
                &menu_token,
                &menu_open,
                bounds,
                false,
                focus_ref,
            );
        }),
        Rc::new(move || {
            !can_open_cache
                .original_download_state(&can_open_att)
                .is_expired()
        }),
        Rc::new(move || {
            is_exp_cache
                .original_download_state(&is_exp_att)
                .is_expired()
        }),
        None,
        opts.on_context_menu.clone(),
    );

    outer_overlay
}

#[derive(Clone)]
struct LayerCardWeak {
    button: glib::WeakRef<gtk::Button>,
    picture: glib::WeakRef<gtk::Picture>,
    spinner: glib::WeakRef<gtk::Spinner>,
    fail_box: glib::WeakRef<gtk::Box>,
    expired_box: glib::WeakRef<gtk::Box>,
}

#[derive(Clone)]
struct GridTileVisuals {
    live_pill: glib::WeakRef<gtk::Box>,
    hdr_pill: glib::WeakRef<gtk::Label>,
    expired_box: glib::WeakRef<gtk::Box>,
    picture: glib::WeakRef<gtk::Picture>,
    spinner: glib::WeakRef<gtk::Spinner>,
    fail_box: glib::WeakRef<gtk::Box>,
}

type GridTileButtonMap = HashMap<String, Vec<(glib::WeakRef<gtk::Button>, String)>>;
type GridTileVisualsMap = HashMap<String, Vec<GridTileVisuals>>;

/// Holds only weak references to GTK widgets so signal closures never form an
/// `Rc` reference cycle that leaks decoded textures after a message rebuild.
struct DeckRuntime {
    state: RefCell<PhotoStackState>,
    attachment_ids: Vec<String>,
    metadata: HashMap<String, AttachmentResponse>,
    texture_cache: SharedTextureCache,
    failed_ids: RefCell<HashMap<String, bool>>,
    drag_dx: Cell<f64>,
    drag_lock: Cell<PhotoStackDragLock>,
    drag_committed: Cell<bool>,
    drag_suppressed: Cell<bool>,
    wheel_accum: RefCell<PhotoStackWheelAccumulator>,
    epoch_start: Instant,
    card_w: i32,
    card_h: i32,
    reduced_motion: bool,
    is_e2ee: bool,
    is_zh_hans: bool,
    server_url: String,
    identity: String,
    cache: Arc<AttachmentCache>,
    api_client: Option<MumboApiClient>,
    bearer_token: Option<String>,
    on_drag_active: Option<Rc<dyn Fn(bool)>>,
    deck_fixed_weak: glib::WeakRef<gtk::Fixed>,
    badge_label_weak: glib::WeakRef<gtk::Label>,
    stack_hdr_pill_weak: glib::WeakRef<gtk::Label>,
    stack_live_pill_weak: glib::WeakRef<gtk::Box>,
    stack_live_icon_weak: glib::WeakRef<gtk::Image>,
    stack_audio_btn_weak: glib::WeakRef<gtk::Button>,
    stack_audio_icon_weak: glib::WeakRef<gtk::Image>,
    active_media: Rc<RefCell<Option<gtk::MediaFile>>>,
    audio_policy: Rc<RefCell<LivePhotoAudioPolicy>>,
    hover_active: Cell<bool>,
    playing_att_id: RefCell<Option<String>>,
    mode_stack_weak: glib::WeakRef<gtk::Stack>,
    stack_root_weak: glib::WeakRef<gtk::Overlay>,
    stack_orig_badge: OriginalBadgeWeak,
    grid_orig_badges: RefCell<HashMap<String, Vec<OriginalBadgeWeak>>>,
    grid_tile_buttons: RefCell<GridTileButtonMap>,
    grid_tile_visuals: RefCell<GridTileVisualsMap>,
    window_weak: glib::WeakRef<gtk::Widget>,
    viewport_weak: Option<glib::WeakRef<gtk::Widget>>,
    bounds_registry: Option<SharedQuickLookBoundsRegistry>,
    stack_bounds_owner_id: Option<u64>,
    last_bound_active_id: RefCell<Option<String>>,
    on_open: OpenGalleryFn,
    layer_cards: RefCell<Vec<LayerCardWeak>>,
}

impl DeckRuntime {
    fn texture_key(&self, att_id: &str) -> DecodedTextureCacheKey {
        DecodedTextureCacheKey::new(
            TextureCacheKind::AttachmentThumb,
            &self.server_url,
            &self.identity,
            att_id,
            "thumb",
        )
    }

    fn get_texture(&self, att_id: &str) -> Option<gdk::Texture> {
        self.texture_cache.get(&self.texture_key(att_id))
    }
}

fn build_multi_image_stack<W: IsA<gtk::Widget>>(
    window: &W,
    opts: PhotoStackOptions,
    on_open: OpenGalleryFn,
) -> gtk::Stack {
    let ids = opts.attachment_ids.clone();
    let count = ids.len();
    let reduced_motion = opts.reduced_motion;
    let on_context_menu = opts.on_context_menu.clone();
    let card_w = PHOTO_STACK_CARD_MAX_WIDTH as i32;
    let card_h = PHOTO_STACK_CARD_MAX_HEIGHT as i32;

    let mode_stack = gtk::Stack::new();
    // Size to the visible page so the taller grid leaves no gap under the deck.
    mode_stack.set_vhomogeneous(false);
    mode_stack.set_hhomogeneous(false);
    mode_stack.set_interpolate_size(!reduced_motion);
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

    // Top-leading cluster: `1 / N` badge + compact `LIVE` pill (zero collision).
    let top_leading = gtk::Box::new(gtk::Orientation::Horizontal, 4);
    top_leading.set_can_target(false);
    top_leading.set_halign(gtk::Align::Start);
    top_leading.set_valign(gtk::Align::Start);
    top_leading.set_margin_start(PHOTO_STACK_H_MARGIN + 8);
    top_leading.set_margin_top(PHOTO_STACK_V_MARGIN + 8);

    let badge_label = gtk::Label::new(Some(&format!("1 / {count}")));
    badge_label.add_css_class("mumbo-stack-glass-pill");
    badge_label.set_can_target(false);
    let (stack_live_pill, stack_live_icon) = build_live_badge_pill(true);
    top_leading.append(&badge_label);
    top_leading.append(&stack_live_pill);
    stack_overlay.add_overlay(&top_leading);
    stack_overlay.set_clip_overlay(&top_leading, false);

    // Top-trailing cluster: compact `HDR` pill + grid toggle button (zero collision).
    let top_trailing = gtk::Box::new(gtk::Orientation::Horizontal, 4);
    top_trailing.set_halign(gtk::Align::End);
    top_trailing.set_valign(gtk::Align::Start);
    top_trailing.set_margin_end(PHOTO_STACK_H_MARGIN + 8);
    top_trailing.set_margin_top(PHOTO_STACK_V_MARGIN + 8);

    let stack_hdr_pill = build_hdr_badge_pill(true);
    let to_grid_btn = gtk::Button::from_icon_name("view-grid-symbolic");
    to_grid_btn.add_css_class("mumbo-stack-glass-pill");
    to_grid_btn.add_css_class("mumbo-stack-icon-btn");
    to_grid_btn.add_css_class("flat");
    to_grid_btn.set_tooltip_text(Some("Show as grid"));
    to_grid_btn.update_property(&[gtk::accessible::Property::Label("Switch to grid view")]);
    top_trailing.append(&stack_hdr_pill);
    top_trailing.append(&to_grid_btn);
    stack_overlay.add_overlay(&top_trailing);
    stack_overlay.set_clip_overlay(&top_trailing, false);

    // Bottom-leading compact audio toggle (visible only while top Live Photo plays).
    let (stack_audio_btn, stack_audio_icon) = build_live_audio_toggle_button(true, opts.is_zh_hans);
    stack_audio_btn.set_halign(gtk::Align::Start);
    stack_audio_btn.set_valign(gtk::Align::End);
    stack_audio_btn.set_margin_start(PHOTO_STACK_H_MARGIN + 8);
    stack_audio_btn.set_margin_bottom(PHOTO_STACK_V_MARGIN + 8);
    stack_overlay.add_overlay(&stack_audio_btn);
    stack_overlay.set_clip_overlay(&stack_audio_btn, false);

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

    let stack_bounds_owner_id = opts
        .bounds_registry
        .as_ref()
        .map(|reg| reg.borrow_mut().allocate_owner_id());
    if let (Some(ref registry), Some(owner_id)) = (&opts.bounds_registry, stack_bounds_owner_id) {
        let reg_destroy = Rc::downgrade(registry);
        stack_overlay.connect_destroy(move |_| {
            if let Some(reg) = reg_destroy.upgrade() {
                reg.borrow_mut().unregister_owner(owner_id);
            }
        });
    }
    let layer_count = count.min(PHOTO_STACK_MAX_VISIBLE_LAYERS);
    let runtime = Rc::new(DeckRuntime {
        state: RefCell::new(PhotoStackState::new(count, 0, PhotoStackMode::Stack)),
        attachment_ids: ids.clone(),
        metadata: opts.metadata.clone(),
        texture_cache: opts.texture_cache.clone(),
        failed_ids: RefCell::new(HashMap::new()),
        drag_dx: Cell::new(0.0),
        drag_lock: Cell::new(PhotoStackDragLock::Undecided),
        drag_committed: Cell::new(false),
        drag_suppressed: Cell::new(false),
        wheel_accum: RefCell::new(PhotoStackWheelAccumulator::default()),
        epoch_start: Instant::now(),
        card_w,
        card_h,
        reduced_motion,
        is_e2ee: opts.is_e2ee,
        is_zh_hans: opts.is_zh_hans,
        server_url: opts.server_url.clone(),
        identity: opts.identity.clone(),
        cache: Arc::clone(&opts.cache),
        api_client: opts.api_client.clone(),
        bearer_token: opts.bearer_token.clone(),
        on_drag_active: opts.on_drag_active.clone(),
        deck_fixed_weak: deck_fixed.downgrade(),
        badge_label_weak: badge_label.downgrade(),
        stack_hdr_pill_weak: stack_hdr_pill.downgrade(),
        stack_live_pill_weak: stack_live_pill.downgrade(),
        stack_live_icon_weak: stack_live_icon.downgrade(),
        stack_audio_btn_weak: stack_audio_btn.downgrade(),
        stack_audio_icon_weak: stack_audio_icon.downgrade(),
        active_media: Rc::new(RefCell::new(None)),
        audio_policy: Rc::new(RefCell::new(LivePhotoAudioPolicy::new(
            opts.is_voice_active,
            opts.is_deafened,
        ))),
        hover_active: Cell::new(false),
        playing_att_id: RefCell::new(None),
        mode_stack_weak: mode_stack.downgrade(),
        stack_root_weak: stack_overlay.downgrade(),
        stack_orig_badge: stack_orig_badges.downgrade(),
        grid_orig_badges: RefCell::new(HashMap::new()),
        grid_tile_buttons: RefCell::new(HashMap::new()),
        grid_tile_visuals: RefCell::new(HashMap::new()),
        window_weak: window.upcast_ref::<gtk::Widget>().downgrade(),
        viewport_weak: opts.viewport_weak.clone(),
        bounds_registry: opts.bounds_registry.clone(),
        stack_bounds_owner_id,
        last_bound_active_id: RefCell::new(None),
        on_open: Rc::clone(&on_open),
        layer_cards: RefCell::new(Vec::with_capacity(layer_count)),
    });

    // Allocate back-to-front card buttons once inside `gtk::Fixed` so z-order stays
    // strictly deterministic (back layers appended first, front layer 0 last).
    let mut created_cards = Vec::with_capacity(layer_count);
    for layer in (0..layer_count).rev() {
        let is_top = layer == 0;
        let (button, card_weak) = build_stack_card_button(
            card_w,
            card_h,
            is_top,
            opts.is_zh_hans,
            opts.attachment_retention_seconds,
            &runtime,
        );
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
    let mut grid_buttons_map: GridTileButtonMap = HashMap::new();
    let mut grid_visuals_map: GridTileVisualsMap = HashMap::new();

    for (idx, att_id) in ids.iter().enumerate() {
        let base_tile_label = format!("Photo {} of {count}", idx + 1);
        // Outer overlay keeps downloading pill, Retry button, and HDR/LIVE badges
        // strictly outside the clickable `tile` button.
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
        // Unmeasured overlay for the same reason as the stack cards.
        tile_overlay.set_child(Some(&gtk::Box::new(gtk::Orientation::Vertical, 0)));
        tile_overlay.add_overlay(&pic);

        let sp = gtk::Spinner::new();
        sp.set_halign(gtk::Align::Center);
        sp.set_valign(gtk::Align::Center);
        sp.start();
        tile_overlay.add_overlay(&sp);

        let fail = build_load_error_placeholder();
        tile_overlay.add_overlay(&fail);

        let tile_expired = build_expired_media_placeholder(opts.is_zh_hans, None, true);
        tile_overlay.add_overlay(&tile_expired);
        tile.set_child(Some(&tile_overlay));
        tile_outer.set_child(Some(&tile));

        let (tile_live, _tile_live_icon) = build_live_badge_pill(true);
        tile_live.set_halign(gtk::Align::Start);
        tile_live.set_valign(gtk::Align::Start);
        tile_live.set_margin_start(6);
        tile_live.set_margin_top(6);
        tile_outer.add_overlay(&tile_live);

        let tile_hdr = build_hdr_badge_pill(true);
        tile_hdr.set_halign(gtk::Align::End);
        tile_hdr.set_valign(gtk::Align::Start);
        tile_hdr.set_margin_end(6);
        tile_hdr.set_margin_top(6);
        tile_outer.add_overlay(&tile_hdr);

        let tile_badges = build_original_status_badges(true, 6, 6);
        tile_outer.add_overlay(&tile_badges.downloading_pill);
        tile_outer.add_overlay(&tile_badges.retry_button);
        let tile_badges_weak = tile_badges.downgrade();

        let init_tile_state = opts.cache.original_download_state(att_id);
        let tile_vis =
            attachment_badge_visibility(opts.metadata.get(att_id), init_tile_state.is_expired());
        tile_live.set_visible(tile_vis.show_live);
        tile_hdr.set_visible(tile_vis.show_hdr);
        if init_tile_state.is_expired() {
            sp.stop();
            sp.set_visible(false);
            fail.set_visible(false);
            pic.set_visible(false);
            tile_expired.set_visible(true);
        }
        apply_original_badge_state(&tile_badges_weak, &init_tile_state);
        apply_card_a11y_for_state(&tile, &base_tile_label, &init_tile_state, opts.is_zh_hans);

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
        grid_visuals_map
            .entry(att_id.clone())
            .or_default()
            .push(GridTileVisuals {
                live_pill: tile_live.downgrade(),
                hdr_pill: tile_hdr.downgrade(),
                expired_box: tile_expired.downgrade(),
                picture: pic.downgrade(),
                spinner: sp.downgrade(),
                fail_box: fail.downgrade(),
            });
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
        let vp_tile = opts.viewport_weak.clone();
        if let Some(ref registry) = opts.bounds_registry {
            let tile_owner_id = registry.borrow_mut().allocate_owner_id();
            let resolver = make_widget_bounds_resolver(
                tile.clone().upcast::<gtk::Widget>().downgrade(),
                win_weak_t.clone(),
                vp_tile.clone(),
            );
            registry.borrow_mut().set_primary_resolver(
                att_id.clone(),
                tile_owner_id,
                true,
                resolver,
            );
            let reg_destroy = Rc::downgrade(registry);
            tile.connect_destroy(move |_| {
                if let Some(reg) = reg_destroy.upgrade() {
                    reg.borrow_mut().unregister_owner(tile_owner_id);
                }
            });
        }
        let open_t = Rc::clone(&on_open);
        let ids_t = ids.clone();
        let cache_t = Arc::clone(&opts.cache);
        let url_t = opts.server_url.clone();
        let identity_t = opts.identity.clone();
        let client_t = opts.api_client.clone();
        let token_t = opts.bearer_token.clone();
        let vp_t_click = vp_tile.clone();
        tile.connect_clicked(move |btn| {
            let bounds = win_weak_t
                .upgrade()
                .and_then(|w| clipped_rect_opt(btn, &w, vp_t_click.as_ref()));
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
                true,
                Some(focus_ref),
            );
        });

        let win_weak_tk = window.upcast_ref::<gtk::Widget>().downgrade();
        let vp_tk = vp_tile.clone();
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
                        .and_then(|w| clipped_rect_opt(&btn, &w, vp_tk.as_ref()));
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
                    true,
                    focus_ref,
                );
                return glib::Propagation::Stop;
            }
            glib::Propagation::Proceed
        });
        tile.add_controller(key_t);

        let rt_tm_copy = Rc::downgrade(&runtime);
        let rt_tm_can_copy = Rc::downgrade(&runtime);
        let rt_tm_open = Rc::downgrade(&runtime);
        let rt_tm_can_open = Rc::downgrade(&runtime);
        let rt_tm_exp = Rc::downgrade(&runtime);
        let rt_tm_mode_get = Rc::downgrade(&runtime);
        let rt_tm_mode_set = Rc::downgrade(&runtime);
        let att_tm_copy = att_id.clone();
        let att_tm_can = att_id.clone();
        let att_tm_open = att_id.clone();
        let att_tm_exp = att_id.clone();
        let tile_weak_ctx = tile.downgrade();
        attach_media_context_menu(
            &tile_outer,
            Rc::new(move || {
                let rt = rt_tm_copy.upgrade()?;
                let still = rt.get_texture(&att_tm_copy);
                load_best_copy_texture(&rt.cache, &att_tm_copy, still)
            }),
            Rc::new(move || {
                let Some(rt) = rt_tm_can_copy.upgrade() else {
                    return false;
                };
                let st = rt.cache.original_download_state(&att_tm_can);
                !st.is_expired()
                    && (matches!(st, OriginalDownloadState::Ready(_))
                        || rt.get_texture(&att_tm_can).is_some())
            }),
            Rc::new(move || {
                let Some(rt) = rt_tm_open.upgrade() else {
                    return;
                };
                let (bounds, focus_ref) = if let Some(btn) = tile_weak_ctx.upgrade() {
                    let b = rt
                        .window_weak
                        .upgrade()
                        .and_then(|w| clipped_rect_opt(&btn, &w, rt.viewport_weak.as_ref()));
                    (b, Some(btn.upcast::<gtk::Widget>().downgrade()))
                } else {
                    (None, None)
                };
                handle_card_activate(
                    &rt.cache,
                    &rt.server_url,
                    &rt.identity,
                    &rt.attachment_ids,
                    idx,
                    &rt.api_client,
                    &rt.bearer_token,
                    &rt.on_open,
                    bounds,
                    true,
                    focus_ref,
                );
            }),
            Rc::new(move || {
                rt_tm_can_open
                    .upgrade()
                    .is_some_and(|rt| !rt.cache.original_download_state(&att_tm_open).is_expired())
            }),
            Rc::new(move || {
                rt_tm_exp
                    .upgrade()
                    .is_some_and(|rt| rt.cache.original_download_state(&att_tm_exp).is_expired())
            }),
            Some((
                Rc::new(move || {
                    rt_tm_mode_get
                        .upgrade()
                        .map(|rt| rt.state.borrow().mode())
                        .unwrap_or(PhotoStackMode::Grid)
                }),
                Rc::new(move || {
                    if let Some(rt) = rt_tm_mode_set.upgrade() {
                        toggle_stack_mode(&rt);
                    }
                }),
            )),
            on_context_menu.clone(),
        );

        let col = (idx % 2) as i32;
        let row = (idx / 2) as i32;
        grid.attach(&tile_outer, col, row, 1, 1);
    }
    *runtime.grid_orig_badges.borrow_mut() = grid_badges_map;
    *runtime.grid_tile_buttons.borrow_mut() = grid_buttons_map;
    *runtime.grid_tile_visuals.borrow_mut() = grid_visuals_map;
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

    let rt_audio = Rc::clone(&runtime);
    stack_audio_btn.connect_clicked(move |btn| {
        let muted = rt_audio.audio_policy.borrow_mut().toggle_audio();
        if let Some(media) = rt_audio.active_media.borrow().as_ref() {
            media.set_muted(muted);
        }
        if let Some(icon) = rt_audio.stack_audio_icon_weak.upgrade() {
            apply_live_audio_button_state(btn, &icon, muted, rt_audio.is_zh_hans);
        }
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

    // Subscribe to `.original` download state changes via coalesced `glib::idle_add_once`.
    let watched_ids: HashSet<String> = ids.iter().cloned().collect();
    let rt_obs_weak = Rc::downgrade(&runtime);
    let (sink_id, observer_id, obs_unsub) = subscribe_original_state_on_main(
        Arc::clone(&opts.cache),
        move |change| watched_ids.contains(&change.attachment_id),
        move |batch| {
            let Some(rt) = rt_obs_weak.upgrade() else {
                return false;
            };
            if rt.stack_root_weak.upgrade().is_none() {
                return false;
            }
            let mut touched_active = false;
            for change in batch {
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
                            apply_card_a11y_for_state(
                                &btn,
                                base_label,
                                &change.state,
                                rt.is_zh_hans,
                            );
                        }
                    }
                }
                if change.state.is_expired() {
                    if rt.playing_att_id.borrow().as_deref() == Some(change.attachment_id.as_str())
                    {
                        stop_deck_live_playback(&rt);
                    }
                    if let Some(vis_list) = rt
                        .grid_tile_visuals
                        .borrow()
                        .get(&change.attachment_id)
                        .cloned()
                    {
                        for vis in vis_list {
                            if let Some(w) = vis.live_pill.upgrade() {
                                w.set_visible(false);
                            }
                            if let Some(w) = vis.hdr_pill.upgrade() {
                                w.set_visible(false);
                            }
                            if let Some(w) = vis.spinner.upgrade() {
                                w.stop();
                                w.set_visible(false);
                            }
                            if let Some(w) = vis.fail_box.upgrade() {
                                w.set_visible(false);
                            }
                            if let Some(w) = vis.picture.upgrade() {
                                w.set_paintable(None::<&gdk::Texture>);
                                w.set_visible(false);
                            }
                            if let Some(w) = vis.expired_box.upgrade() {
                                w.set_visible(true);
                            }
                        }
                    }
                }
                touched_active = true;
            }
            if touched_active {
                render_deck(&rt);
            }
            true
        },
    );
    attach_observer_auto_cleanup(
        &stack_overlay,
        Arc::clone(&opts.cache),
        sink_id,
        observer_id,
        obs_unsub,
    );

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
        rt_enter.hover_active.set(true);
        maybe_start_deck_live_playback(&rt_enter);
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
        rt_leave.hover_active.set(false);
        stop_deck_live_playback(&rt_leave);
    });
    stack_overlay.add_controller(motion);

    let rt_destroy = Rc::clone(&runtime);
    mode_stack.connect_unmap(move |_| {
        rt_destroy.hover_active.set(false);
        stop_deck_live_playback(&rt_destroy);
    });

    // Drag-to-cycle gesture in CAPTURE phase on the fanned deck so drags started
    // directly on the top `gtk::Button` card smoothly flip the deck and cancel
    // child click events (preventing unintended Quick Look opens on release).
    let drag = gtk::GestureDrag::new();
    drag.set_propagation_phase(gtk::PropagationPhase::Capture);
    let rt_drag_begin = Rc::clone(&runtime);
    drag.connect_drag_begin(move |gesture, start_x, start_y| {
        rt_drag_begin.drag_lock.set(PhotoStackDragLock::Undecided);
        rt_drag_begin.drag_committed.set(false);
        rt_drag_begin.drag_suppressed.set(false);
        let hit_overlay_control = rt_drag_begin
            .stack_root_weak
            .upgrade()
            .zip(rt_drag_begin.deck_fixed_weak.upgrade())
            .and_then(|(root, fixed)| {
                let picked = root.pick(start_x, start_y, gtk::PickFlags::DEFAULT)?;
                Some(is_drag_started_on_overlay_control(
                    &picked,
                    fixed.upcast_ref::<gtk::Widget>(),
                    root.upcast_ref::<gtk::Widget>(),
                ))
            })
            .unwrap_or(false);
        if hit_overlay_control {
            rt_drag_begin.drag_suppressed.set(true);
            gesture.set_state(gtk::EventSequenceState::Denied);
            return;
        }
        if let Some(ref cb) = rt_drag_begin.on_drag_active {
            cb(true);
        }
    });
    let rt_drag_upd = Rc::clone(&runtime);
    drag.connect_drag_update(move |gesture, offset_x, offset_y| {
        if rt_drag_upd.drag_suppressed.get() {
            return;
        }
        let mut lock = rt_drag_upd.drag_lock.get();
        if lock == PhotoStackDragLock::Undecided {
            lock = classify_photo_stack_drag(offset_x, offset_y);
            rt_drag_upd.drag_lock.set(lock);
        }
        if lock == PhotoStackDragLock::Horizontal {
            rt_drag_upd.drag_committed.set(true);
            gesture.set_state(gtk::EventSequenceState::Claimed);
            rt_drag_upd.drag_dx.set(offset_x);
            render_deck(&rt_drag_upd);
        }
    });
    let rt_drag_end = Rc::clone(&runtime);
    drag.connect_drag_end(move |_, offset_x, offset_y| {
        let suppressed = rt_drag_end.drag_suppressed.replace(false);
        let lock = rt_drag_end.drag_lock.replace(PhotoStackDragLock::Undecided);
        let committed = rt_drag_end.drag_committed.replace(false);
        rt_drag_end.drag_dx.set(0.0);
        if suppressed {
            return;
        }
        if committed
            || lock == PhotoStackDragLock::Horizontal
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
        rt_drag_cancel.drag_suppressed.set(false);
        rt_drag_cancel.drag_lock.set(PhotoStackDragLock::Undecided);
        rt_drag_cancel.drag_committed.set(false);
        rt_drag_cancel.drag_dx.set(0.0);
        if let Some(ref cb) = rt_drag_cancel.on_drag_active {
            cb(false);
        }
        render_deck(&rt_drag_cancel);
    });
    stack_overlay.add_controller(drag);

    // Horizontal & vertical wheel + smooth trackpad deltas cycle cards with debounce.
    let scroll = gtk::EventControllerScroll::new(
        gtk::EventControllerScrollFlags::HORIZONTAL | gtk::EventControllerScrollFlags::VERTICAL,
    );
    let rt_scroll = Rc::clone(&runtime);
    scroll.connect_scroll(move |ctrl, dx, dy| {
        let is_discrete = ctrl.unit() == gdk::ScrollUnit::Wheel;
        let (norm_dx, norm_dy) = if !is_discrete && dx.abs().max(dy.abs()) > 4.0 {
            (dx / 28.0, dy / 28.0)
        } else {
            (dx, dy)
        };
        let now_ms = rt_scroll.epoch_start.elapsed().as_millis() as u64;
        if let Some(step) =
            rt_scroll
                .wheel_accum
                .borrow_mut()
                .feed(norm_dx, norm_dy, is_discrete, now_ms)
        {
            step_deck(&rt_scroll, step);
            return glib::Propagation::Stop;
        }
        if norm_dx.abs() >= norm_dy.abs() && norm_dx.abs() > 0.01 {
            glib::Propagation::Stop
        } else {
            glib::Propagation::Proceed
        }
    });
    let rt_scroll_end = Rc::clone(&runtime);
    scroll.connect_scroll_end(move |_| {
        rt_scroll_end.wheel_accum.borrow_mut().reset();
    });
    stack_overlay.add_controller(scroll);

    // Right-click context menu on the fanned deck.
    let rt_sc_copy = Rc::downgrade(&runtime);
    let rt_sc_can_copy = Rc::downgrade(&runtime);
    let rt_sc_open = Rc::downgrade(&runtime);
    let rt_sc_can_open = Rc::downgrade(&runtime);
    let rt_sc_exp = Rc::downgrade(&runtime);
    let rt_sc_mode_get = Rc::downgrade(&runtime);
    let rt_sc_mode_set = Rc::downgrade(&runtime);
    attach_media_context_menu(
        &stack_overlay,
        Rc::new(move || {
            let rt = rt_sc_copy.upgrade()?;
            let mut st = rt.state.borrow_mut();
            st.clamp_to(rt.attachment_ids.len());
            let att_id = rt.attachment_ids.get(st.active_index())?.clone();
            drop(st);
            let still = rt.get_texture(&att_id);
            load_best_copy_texture(&rt.cache, &att_id, still)
        }),
        Rc::new(move || {
            let Some(rt) = rt_sc_can_copy.upgrade() else {
                return false;
            };
            let mut st = rt.state.borrow_mut();
            st.clamp_to(rt.attachment_ids.len());
            let Some(att_id) = rt.attachment_ids.get(st.active_index()).cloned() else {
                return false;
            };
            drop(st);
            let dl_st = rt.cache.original_download_state(&att_id);
            !dl_st.is_expired()
                && (matches!(dl_st, OriginalDownloadState::Ready(_))
                    || rt.get_texture(&att_id).is_some())
        }),
        Rc::new(move || {
            if let Some(rt) = rt_sc_open.upgrade() {
                open_active_card_gallery(&rt);
            }
        }),
        Rc::new(move || {
            let Some(rt) = rt_sc_can_open.upgrade() else {
                return false;
            };
            let mut st = rt.state.borrow_mut();
            st.clamp_to(rt.attachment_ids.len());
            let Some(att_id) = rt.attachment_ids.get(st.active_index()).cloned() else {
                return false;
            };
            drop(st);
            !rt.cache.original_download_state(&att_id).is_expired()
        }),
        Rc::new(move || {
            let Some(rt) = rt_sc_exp.upgrade() else {
                return false;
            };
            let mut st = rt.state.borrow_mut();
            st.clamp_to(rt.attachment_ids.len());
            let Some(att_id) = rt.attachment_ids.get(st.active_index()).cloned() else {
                return false;
            };
            drop(st);
            rt.cache.original_download_state(&att_id).is_expired()
        }),
        Some((
            Rc::new(move || {
                rt_sc_mode_get
                    .upgrade()
                    .map(|rt| rt.state.borrow().mode())
                    .unwrap_or(PhotoStackMode::Stack)
            }),
            Rc::new(move || {
                if let Some(rt) = rt_sc_mode_set.upgrade() {
                    toggle_stack_mode(&rt);
                }
            }),
        )),
        on_context_menu,
    );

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
        if opts.is_e2ee || opts.cache.original_download_state(att_id).is_expired() {
            let spins = grid_spinners.remove(att_id).unwrap_or_default();
            let fails = grid_fails.remove(att_id).unwrap_or_default();
            for sw in &spins {
                if let Some(s) = sw.upgrade() {
                    s.stop();
                    s.set_visible(false);
                }
            }
            if opts.is_e2ee && !opts.cache.original_download_state(att_id).is_expired() {
                runtime.failed_ids.borrow_mut().insert(att_id.clone(), true);
                for fw in &fails {
                    if let Some(f) = fw.upgrade() {
                        f.set_visible(true);
                    }
                }
            }
            continue;
        }
        let rt_done = Rc::downgrade(&runtime);
        let cache_cb = Arc::clone(&opts.cache);
        let tex_cache_cb = opts.texture_cache.clone();
        let srv_cb = opts.server_url.clone();
        let user_cb = opts.identity.clone();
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
                match res {
                    Ok((bytes, mime)) => {
                        let key = DecodedTextureCacheKey::new(
                            TextureCacheKind::AttachmentThumb,
                            &srv_cb,
                            &user_cb,
                            &id_done,
                            "thumb",
                        );
                        let cache_dec = Arc::clone(&cache_cb);
                        let rt_dec = rt_done;
                        let id_dec = id_done;
                        let pics_dec = pics;
                        let spins_dec = spins;
                        let fails_dec = fails;
                        decode_texture_async(
                            bytes,
                            Some(mime),
                            tex_cache_cb,
                            key,
                            move |maybe_tex| {
                                if cache_dec.generation() != expected_gen {
                                    return;
                                }
                                for sw in &spins_dec {
                                    if let Some(s) = sw.upgrade() {
                                        s.stop();
                                        s.set_visible(false);
                                    }
                                }
                                let rt_opt = rt_dec.upgrade();
                                if let Some(tex) = maybe_tex {
                                    if let Some(ref rt) = rt_opt {
                                        rt.failed_ids.borrow_mut().remove(&id_dec);
                                    }
                                    for pw in &pics_dec {
                                        if let Some(p) = pw.upgrade() {
                                            p.set_paintable(Some(&tex));
                                            p.set_visible(true);
                                        }
                                    }
                                } else {
                                    if let Some(ref rt) = rt_opt {
                                        rt.failed_ids.borrow_mut().insert(id_dec.clone(), true);
                                    }
                                    for fw in &fails_dec {
                                        if let Some(f) = fw.upgrade() {
                                            f.set_visible(true);
                                        }
                                    }
                                }
                                if let Some(ref rt) = rt_opt {
                                    render_deck(rt);
                                }
                            },
                        );
                    }
                    Err(err) => {
                        for sw in &spins {
                            if let Some(s) = sw.upgrade() {
                                s.stop();
                                s.set_visible(false);
                            }
                        }
                        let rt_opt = rt_done.upgrade();
                        if !is_attachment_expired_message(&err) {
                            if let Some(ref rt) = rt_opt {
                                rt.failed_ids.borrow_mut().insert(id_done.clone(), true);
                            }
                            for fw in &fails {
                                if let Some(f) = fw.upgrade() {
                                    f.set_visible(true);
                                }
                            }
                        }
                        if let Some(ref rt) = rt_opt {
                            render_deck(rt);
                        }
                    }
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
    is_zh_hans: bool,
    retention_seconds: Option<i64>,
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
    // The picture is an unmeasured overlay: as the main child its natural
    // (texture) size would stretch the deck across the whole row.
    overlay.set_child(Some(&gtk::Box::new(gtk::Orientation::Vertical, 0)));
    overlay.add_overlay(&picture);

    let spinner = gtk::Spinner::new();
    spinner.set_halign(gtk::Align::Center);
    spinner.set_valign(gtk::Align::Center);
    spinner.start();
    overlay.add_overlay(&spinner);

    let fail_box = build_load_error_placeholder();
    overlay.add_overlay(&fail_box);

    let expired_box = build_expired_media_placeholder(is_zh_hans, retention_seconds, false);
    overlay.add_overlay(&expired_box);
    button.set_child(Some(&overlay));

    let rt_weak = Rc::downgrade(runtime);
    button.connect_clicked(move |_| {
        let Some(rt) = rt_weak.upgrade() else {
            return;
        };
        if rt.drag_committed.replace(false) {
            return;
        }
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
        expired_box: expired_box.downgrade(),
    };
    (button, weak)
}

fn stop_deck_live_playback(runtime: &Rc<DeckRuntime>) {
    runtime.audio_policy.borrow_mut().end_playback();
    let prev_att = runtime.playing_att_id.borrow_mut().take();
    let still = prev_att.as_deref().and_then(|id| runtime.get_texture(id));
    let top_pic = runtime
        .layer_cards
        .borrow()
        .first()
        .and_then(|c| c.picture.upgrade());
    stop_media_file(&runtime.active_media, top_pic.as_ref(), still.as_ref());
    if let Some(btn) = runtime.stack_audio_btn_weak.upgrade() {
        btn.set_visible(false);
    }
    if let Some(icon) = runtime.stack_live_icon_weak.upgrade() {
        set_live_badge_playing(&icon, false);
    }
}

fn maybe_start_deck_live_playback(runtime: &Rc<DeckRuntime>) {
    if !runtime.hover_active.get() {
        return;
    }
    let active_att = {
        let mut st = runtime.state.borrow_mut();
        st.clamp_to(runtime.attachment_ids.len());
        runtime.attachment_ids.get(st.active_index()).cloned()
    };
    let Some(att_id) = active_att else {
        return;
    };
    let is_expired = runtime.cache.original_download_state(&att_id).is_expired();
    if !is_live_photo_playback_allowed(runtime.is_e2ee, is_expired, runtime.metadata.get(&att_id)) {
        return;
    }
    let Some(top_pic_weak) = runtime
        .layer_cards
        .borrow()
        .first()
        .map(|c| c.picture.clone())
    else {
        return;
    };
    let rt_play = Rc::downgrade(runtime);
    let att_play = att_id.clone();
    let start_with_path = move |path: std::path::PathBuf| {
        let Some(rt) = rt_play.upgrade() else {
            return;
        };
        if !rt.hover_active.get() || rt.cache.original_download_state(&att_play).is_expired() {
            return;
        }
        let cur_top = {
            let st = rt.state.borrow();
            rt.attachment_ids.get(st.active_index()).cloned()
        };
        if cur_top.as_deref() != Some(att_play.as_str()) {
            return;
        }
        rt.audio_policy.borrow_mut().begin_playback(true);
        let muted = rt.audio_policy.borrow().is_effective_muted();
        *rt.playing_att_id.borrow_mut() = Some(att_play.clone());
        if let (Some(btn), Some(icon)) = (
            rt.stack_audio_btn_weak.upgrade(),
            rt.stack_audio_icon_weak.upgrade(),
        ) {
            apply_live_audio_button_state(&btn, &icon, muted, rt.is_zh_hans);
            btn.set_visible(true);
        }
        if let Some(icon) = rt.stack_live_icon_weak.upgrade() {
            set_live_badge_playing(&icon, true);
        }
        let rt_still = Rc::downgrade(&rt);
        let att_still = att_play.clone();
        let rt_err = Rc::downgrade(&rt);
        start_media_file_playback(
            &rt.active_media,
            &path,
            muted,
            &top_pic_weak,
            move || rt_still.upgrade().and_then(|r| r.get_texture(&att_still)),
            move || {
                if let Some(r) = rt_err.upgrade() {
                    stop_deck_live_playback(&r);
                }
            },
        );
    };
    if let Some(path) =
        runtime
            .cache
            .cached_live_video_file_path(&runtime.server_url, &runtime.identity, &att_id)
    {
        start_with_path(path);
    } else {
        fetch_live_video_async(
            runtime.server_url.clone(),
            runtime.identity.clone(),
            att_id,
            Arc::clone(&runtime.cache),
            runtime.api_client.clone(),
            runtime.bearer_token.clone(),
            move |res| {
                if let Ok(path) = res {
                    start_with_path(path);
                }
            },
        );
    }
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
    stop_deck_live_playback(runtime);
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
    stop_deck_live_playback(runtime);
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
    if runtime.hover_active.get() {
        maybe_start_deck_live_playback(runtime);
    }
}

struct StackCardOrigin {
    bounds: Option<(i32, i32, i32, i32)>,
    focus_ref: Option<glib::WeakRef<gtk::Widget>>,
}

fn active_stack_card_bounds(runtime: &DeckRuntime) -> StackCardOrigin {
    let front_card = runtime
        .layer_cards
        .borrow()
        .first()
        .and_then(|c| c.button.upgrade())
        .map(|b| b.upcast::<gtk::Widget>());
    let target = front_card.or_else(|| {
        runtime
            .stack_root_weak
            .upgrade()
            .map(|r| r.upcast::<gtk::Widget>())
    });
    if let Some(widget) = target {
        let bounds = runtime
            .window_weak
            .upgrade()
            .and_then(|w| clipped_rect_opt(&widget, &w, runtime.viewport_weak.as_ref()));
        let focus_ref = runtime
            .stack_root_weak
            .upgrade()
            .map(|r| r.upcast::<gtk::Widget>().downgrade())
            .or_else(|| Some(widget.downgrade()));
        StackCardOrigin { bounds, focus_ref }
    } else {
        StackCardOrigin {
            bounds: None,
            focus_ref: None,
        }
    }
}

fn sync_stack_bounds_resolvers(runtime: &DeckRuntime, active_att_id: Option<&str>) {
    let (Some(ref registry), Some(owner_id)) =
        (&runtime.bounds_registry, runtime.stack_bounds_owner_id)
    else {
        return;
    };
    let active_owned = active_att_id.map(str::to_string);
    if *runtime.last_bound_active_id.borrow() == active_owned {
        return;
    }
    *runtime.last_bound_active_id.borrow_mut() = active_owned.clone();

    let front_weak = runtime
        .layer_cards
        .borrow()
        .first()
        .and_then(|c| c.button.upgrade())
        .map(|b| b.upcast::<gtk::Widget>().downgrade());
    let root_weak = runtime
        .stack_root_weak
        .upgrade()
        .map(|r| r.upcast::<gtk::Widget>().downgrade());
    let Some(widget_weak) = front_weak.or(root_weak) else {
        registry.borrow_mut().unregister_owner(owner_id);
        return;
    };
    let resolver = make_widget_bounds_resolver(
        widget_weak,
        runtime.window_weak.clone(),
        runtime.viewport_weak.clone(),
    );

    let mut reg = registry.borrow_mut();
    reg.unregister_owner(owner_id);
    if let Some(ref primary_id) = active_owned {
        reg.set_primary_resolver(primary_id.clone(), owner_id, true, Rc::clone(&resolver));
        for sibling_id in &runtime.attachment_ids {
            if sibling_id != primary_id {
                reg.set_fallback_resolver(sibling_id.clone(), owner_id, true, Rc::clone(&resolver));
            }
        }
    }
}

fn open_active_card_gallery(runtime: &Rc<DeckRuntime>) {
    let active_idx = {
        let mut st = runtime.state.borrow_mut();
        st.clamp_to(runtime.attachment_ids.len());
        st.active_index()
    };
    let origin = active_stack_card_bounds(runtime);
    handle_card_activate(
        &runtime.cache,
        &runtime.server_url,
        &runtime.identity,
        &runtime.attachment_ids,
        active_idx,
        &runtime.api_client,
        &runtime.bearer_token,
        &runtime.on_open,
        origin.bounds,
        true,
        origin.focus_ref,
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
    sync_stack_bounds_resolvers(runtime, active_att_id.as_deref());
    let active_orig_state = active_att_id
        .as_deref()
        .map(|id| runtime.cache.original_download_state(id))
        .unwrap_or(OriginalDownloadState::Idle);
    apply_original_badge_state(&runtime.stack_orig_badge, &active_orig_state);

    let active_meta = active_att_id
        .as_deref()
        .and_then(|id| runtime.metadata.get(id));
    let active_vis = attachment_badge_visibility(active_meta, active_orig_state.is_expired());
    if let Some(hdr) = runtime.stack_hdr_pill_weak.upgrade() {
        hdr.set_visible(active_vis.show_hdr);
    }
    if let Some(live) = runtime.stack_live_pill_weak.upgrade() {
        live.set_visible(active_vis.show_live);
    }

    let full_a11y = match &active_orig_state {
        OriginalDownloadState::Expired => {
            if runtime.is_zh_hans {
                format!("{a11y}. 图片已过期")
            } else {
                format!("{a11y}. Media expired")
            }
        }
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

        let maybe_tex = runtime.get_texture(att_id);
        let is_failed = runtime
            .failed_ids
            .borrow()
            .get(att_id)
            .copied()
            .unwrap_or(false);

        let is_expired = runtime.cache.original_download_state(att_id).is_expired();
        let is_playing_this = is_top
            && runtime.active_media.borrow().is_some()
            && runtime.playing_att_id.borrow().as_deref() == Some(att_id.as_str());

        if let (Some(pic), Some(spin), Some(fail), Some(exp)) = (
            card.picture.upgrade(),
            card.spinner.upgrade(),
            card.fail_box.upgrade(),
            card.expired_box.upgrade(),
        ) {
            if is_expired {
                pic.set_paintable(None::<&gdk::Texture>);
                pic.set_visible(false);
                spin.stop();
                spin.set_visible(false);
                fail.set_visible(false);
                exp.set_visible(true);
            } else if is_playing_this {
                exp.set_visible(false);
                spin.stop();
                spin.set_visible(false);
                fail.set_visible(false);
                pic.set_visible(true);
            } else if let Some(tex) = maybe_tex {
                exp.set_visible(false);
                pic.set_paintable(Some(&tex));
                pic.set_visible(true);
                spin.stop();
                spin.set_visible(false);
                fail.set_visible(false);
            } else if is_failed {
                exp.set_visible(false);
                pic.set_paintable(None::<&gdk::Texture>);
                pic.set_visible(false);
                spin.stop();
                spin.set_visible(false);
                fail.set_visible(true);
            } else {
                exp.set_visible(false);
                pic.set_paintable(None::<&gdk::Texture>);
                pic.set_visible(false);
                fail.set_visible(false);
                spin.set_visible(true);
                spin.start();
            }
        }
    }
}
