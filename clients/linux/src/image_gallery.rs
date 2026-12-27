//! GTK4 / gdk-pixbuf image compression helper and modal lightbox gallery
//! replicating Apple's `FullScreenImageGalleryView`
//! (`docs/ui-reference/neomumble/README.md` §9 and
//! `docs/ui-reference/neomumble/screenshots/macos-image-gallery-{light,dark}.png`).
//!
//! All network downloads and `gdk-pixbuf` decoding/resizing/JPEG re-encoding
//! execute off the GTK main thread. Because `gdk_pixbuf::Pixbuf` is not `Send`,
//! worker threads exchange only owned `Vec<u8>` payloads and typed metadata
//! back to the main thread via `std::sync::mpsc` polled on `glib::timeout_add_local`.

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::Duration;

use gtk4 as gtk;
use gtk4::prelude::*;
use gtk4::{cairo, gdk, gdk_pixbuf, gio, glib};

use crate::api::{is_attachment_expired_error, MumboApiClient};
use crate::attachments::{
    attachment_badge_visibility, compute_scaled_dimensions, estimate_decoded_rgba_bytes,
    fetch_attachment_with_cache, format_byte_size, is_animated_gif, is_attachment_expired_message,
    is_live_photo_playback_allowed, is_valid_attachment_id, normalize_image_mime_type,
    resolve_image_dimensions_from_bytes, sanitize_filename_with_ext,
    sanitize_original_download_error, sniff_image_mime, AttachmentCache, AttachmentDownloadResult,
    AttachmentResponse, AttachmentVariant, BoundedLruCache, CompressedImage,
    DecodedTextureCacheKey, LivePhotoAudioPolicy, OriginalDownloadState,
    ATTACHMENT_EXPIRED_SENTINEL, DEFAULT_JPEG_QUALITY, MAX_IMAGE_DIMENSION, MAX_UPLOAD_BYTES,
    MIN_JPEG_QUALITY,
};
use crate::chat_presentation::{
    compute_proportional_quick_look_size, compute_scroll_edge_fade, decide_quick_look_key_action,
    gallery_stage_origin_rect, gallery_transition_frame, logical_image_dimension,
    resolve_quick_look_bounds, transition_source_rect, GalleryStageGeometry, QuickLookKeyAction,
    SharedQuickLookBoundsRegistry, ThumbnailBoundsEntry, GALLERY_TRANSITION_DURATION_MS,
    QUICK_LOOK_CHROME_HEIGHT, QUICK_LOOK_MIN_HEIGHT, QUICK_LOOK_MIN_WIDTH,
    REDUCED_MOTION_FADE_DURATION_MS, SCROLL_EDGE_FADE_BAND_PX, SCROLL_EDGE_HORIZONTAL_FADE_BAND_PX,
};
use crate::photo_stack::{
    apply_live_audio_button_state, build_expired_media_placeholder, build_hdr_badge_pill,
    build_live_audio_toggle_button, build_live_badge_pill, set_live_badge_playing,
    start_media_file_playback, stop_media_file, widget_bounds_in_window,
};

static GALLERY_INSTANCE_SEQ: AtomicU64 = AtomicU64::new(1);
static MAIN_CALLBACK_SEQ: AtomicU64 = AtomicU64::new(1);

type BoxedMainCallback = Box<dyn FnOnce(Box<dyn std::any::Any>)>;

thread_local! {
    static MAIN_CALLBACKS: RefCell<HashMap<u64, BoxedMainCallback>> = RefCell::new(HashMap::new());
}

/// Runs `work` on a worker thread and invokes `on_done` on the GTK main loop
/// via one-shot `glib::idle_add_once` with zero timer polling.
pub(crate) fn spawn_to_main<T, W, F>(work: W, on_done: F)
where
    T: Send + 'static,
    W: FnOnce() -> T + Send + 'static,
    F: FnOnce(T) + 'static,
{
    let id = MAIN_CALLBACK_SEQ.fetch_add(1, Ordering::Relaxed);
    let boxed: BoxedMainCallback = Box::new(move |val| {
        if let Ok(typed) = val.downcast::<T>() {
            on_done(*typed);
        }
    });
    MAIN_CALLBACKS.with(|map| {
        map.borrow_mut().insert(id, boxed);
    });
    std::thread::spawn(move || {
        let res = work();
        glib::idle_add_once(move || {
            let cb = MAIN_CALLBACKS.with(|map| map.borrow_mut().remove(&id));
            if let Some(cb) = cb {
                cb(Box::new(res));
            }
        });
    });
}

/// Shared bounded `gdk::Texture` LRU cache with entry-count and estimated byte caps
/// plus session/channel generation invalidation to prevent cross-session leakage.
#[derive(Clone, Default)]
pub struct SharedTextureCache {
    inner: Arc<Mutex<BoundedLruCache<gdk::Texture>>>,
}

impl SharedTextureCache {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn generations(&self) -> (u64, u64) {
        match self.inner.lock() {
            Ok(guard) => (guard.session_generation(), guard.channel_generation()),
            Err(_) => (0, 0),
        }
    }

    pub fn get(&self, key: &DecodedTextureCacheKey) -> Option<gdk::Texture> {
        self.inner.lock().ok()?.get(key).cloned()
    }

    pub fn insert_if_current(
        &self,
        key: DecodedTextureCacheKey,
        texture: gdk::Texture,
        expected_session_gen: u64,
        expected_channel_gen: u64,
    ) -> bool {
        let estimated_bytes = estimate_decoded_rgba_bytes(
            texture.width().max(1) as u32,
            texture.height().max(1) as u32,
        );
        self.inner
            .lock()
            .map(|mut guard| {
                guard.insert_if_current(
                    key,
                    texture,
                    estimated_bytes,
                    expected_session_gen,
                    expected_channel_gen,
                )
            })
            .unwrap_or(false)
    }

    pub fn clear_for_channel_switch(&self) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.clear_for_channel_switch();
        }
    }

    pub fn clear_for_server_switch(&self) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.clear_for_server_switch();
        }
    }

    pub fn clear_for_disconnect(&self) {
        if let Ok(mut guard) = self.inner.lock() {
            guard.clear_for_disconnect();
        }
    }
}

/// Checks `cache` synchronously on hit; on miss decodes `bytes` off the GTK main thread,
/// inserts the resulting `gdk::Texture` if the session/channel generation is still current,
/// and delivers it via one-shot `glib::idle_add_once`.
pub fn decode_texture_async<F>(
    bytes: Vec<u8>,
    mime_type: Option<String>,
    cache: SharedTextureCache,
    key: DecodedTextureCacheKey,
    on_done: F,
) where
    F: FnOnce(Option<gdk::Texture>) + 'static,
{
    if let Some(hit) = cache.get(&key) {
        on_done(Some(hit));
        return;
    }
    let (expected_session_gen, expected_channel_gen) = cache.generations();
    spawn_to_main(
        move || {
            let tex = texture_from_bytes(&bytes, mime_type.as_deref());
            if let Some(ref decoded) = tex {
                let _ = cache.insert_if_current(
                    key,
                    decoded.clone(),
                    expected_session_gen,
                    expected_channel_gen,
                );
            }
            tex
        },
        on_done,
    );
}

const MIN_ZOOM: f64 = 1.0;
const MAX_ZOOM: f64 = 4.0;
const DOUBLE_CLICK_ZOOM: f64 = 2.0;

fn active_monitor_geometry(parent: &gtk::Window) -> (i32, i32) {
    if let Some(surface) = parent.surface() {
        let display = surface.display();
        if let Some(monitor) = display.monitor_at_surface(&surface) {
            let geo = monitor.geometry();
            if geo.width() > 0 && geo.height() > 0 {
                return (geo.width(), geo.height());
            }
        }
    }
    (1440, 900)
}

fn wrap_gallery_scroll_edge_fade(scroller: &gtk::ScrolledWindow) -> gtk::Overlay {
    let overlay = gtk::Overlay::new();
    overlay.set_hexpand(true);
    overlay.set_vexpand(true);
    overlay.set_child(Some(scroller));

    let make_edge = |is_top: bool, is_bottom: bool, is_start: bool, _is_end: bool| {
        let area = gtk::DrawingArea::new();
        area.set_can_target(false);
        area.set_focusable(false);
        if is_top || is_bottom {
            area.set_content_height(SCROLL_EDGE_FADE_BAND_PX as i32);
            area.set_hexpand(true);
            area.set_valign(if is_top {
                gtk::Align::Start
            } else {
                gtk::Align::End
            });
        } else {
            area.set_content_width(SCROLL_EDGE_HORIZONTAL_FADE_BAND_PX as i32);
            area.set_vexpand(true);
            area.set_halign(if is_start {
                gtk::Align::Start
            } else {
                gtk::Align::End
            });
        }
        let sc_weak = scroller.downgrade();
        area.set_draw_func(move |_a, cr, w, h| {
            let Some(sc) = sc_weak.upgrade() else {
                return;
            };
            let adj = if is_top || is_bottom {
                sc.vadjustment()
            } else {
                sc.hadjustment()
            };
            let band = if is_top || is_bottom {
                SCROLL_EDGE_FADE_BAND_PX
            } else {
                SCROLL_EDGE_HORIZONTAL_FADE_BAND_PX
            };
            let opacities = compute_scroll_edge_fade(
                adj.value(),
                adj.lower(),
                adj.upper(),
                adj.page_size(),
                band,
                true,
            );
            let strength = if is_top || is_start {
                opacities.start
            } else {
                opacities.end
            };
            if strength <= 0.0 {
                return;
            }
            let wf = f64::from(w);
            let hf = f64::from(h);
            let grad = if is_top {
                cairo::LinearGradient::new(0.0, 0.0, 0.0, hf)
            } else if is_bottom {
                cairo::LinearGradient::new(0.0, hf, 0.0, 0.0)
            } else if is_start {
                cairo::LinearGradient::new(0.0, 0.0, wf, 0.0)
            } else {
                cairo::LinearGradient::new(wf, 0.0, 0.0, 0.0)
            };
            grad.add_color_stop_rgba(0.0, 0.0, 0.0, 0.0, 0.72 * strength);
            grad.add_color_stop_rgba(1.0, 0.0, 0.0, 0.0, 0.0);
            let _ = cr.set_source(&grad);
            cr.rectangle(0.0, 0.0, wf, hf);
            let _ = cr.fill();
        });
        area
    };

    let top = make_edge(true, false, false, false);
    let bottom = make_edge(false, true, false, false);
    let start = make_edge(false, false, true, false);
    let end = make_edge(false, false, false, true);
    overlay.add_overlay(&top);
    overlay.add_overlay(&bottom);
    overlay.add_overlay(&start);
    overlay.add_overlay(&end);

    let vadj = scroller.vadjustment();
    let tw = top.downgrade();
    let bw = bottom.downgrade();
    let queue_v = move || {
        if let Some(a) = tw.upgrade() {
            a.queue_draw();
        }
        if let Some(a) = bw.upgrade() {
            a.queue_draw();
        }
    };
    let qv1 = queue_v.clone();
    vadj.connect_value_changed(move |_| qv1());
    vadj.connect_changed(move |_| queue_v());

    let hadj = scroller.hadjustment();
    let sw = start.downgrade();
    let ew = end.downgrade();
    let queue_h = move || {
        if let Some(a) = sw.upgrade() {
            a.queue_draw();
        }
        if let Some(a) = ew.upgrade() {
            a.queue_draw();
        }
    };
    let qh1 = queue_h.clone();
    hadj.connect_value_changed(move |_| qh1());
    hadj.connect_changed(move |_| queue_h());

    overlay
}

/// Compresses, EXIF-orients, downscales (`<= 2048 px`), and strips metadata
/// from raw raster image bytes using `gdk-pixbuf`.
///
/// Gain-Map JPEG inputs decode gracefully to their primary SDR image and
/// re-encode without panicking. Animated GIFs within [`MAX_UPLOAD_BYTES`] pass
/// through untouched. SVG, HTML, and non-image payloads are strictly rejected.
pub fn compress_image_bytes(bytes: &[u8], filename: &str) -> Result<CompressedImage, String> {
    if bytes.is_empty() {
        return Err("Selected image file is empty.".to_string());
    }
    let mime = sniff_image_mime(bytes).ok_or_else(|| {
        "Selected file is not a supported image (PNG, JPEG, WebP, GIF).".to_string()
    })?;

    if mime == "image/gif" && is_animated_gif(bytes) && bytes.len() <= MAX_UPLOAD_BYTES {
        let (width, height) = probe_dimensions(bytes, mime).unwrap_or((1, 1));
        return Ok(CompressedImage {
            bytes: bytes.to_vec(),
            mime_type: "image/gif".to_string(),
            filename: sanitize_filename_with_ext(filename, "gif"),
            width,
            height,
        });
    }

    let pixbuf = decode_pixbuf(bytes, Some(mime))?;
    let oriented = pixbuf.apply_embedded_orientation().unwrap_or(pixbuf);
    let orig_w = oriented.width().max(1) as u32;
    let orig_h = oriented.height().max(1) as u32;
    let (target_w, target_h) = compute_scaled_dimensions(orig_w, orig_h, MAX_IMAGE_DIMENSION);

    let scaled = if (target_w, target_h) != (orig_w, orig_h) {
        oriented
            .scale_simple(
                target_w as i32,
                target_h as i32,
                gdk_pixbuf::InterpType::Bilinear,
            )
            .ok_or_else(|| "Failed to resize image.".to_string())?
    } else {
        oriented
    };

    let out_w = scaled.width().max(1) as u32;
    let out_h = scaled.height().max(1) as u32;
    let mut quality = DEFAULT_JPEG_QUALITY;
    let mut encoded: Option<Vec<u8>> = None;

    // Step JPEG quality downward from 82 toward 35 if needed to stay <= 10 MiB.
    for _ in 0..4 {
        let quality_str = quality.to_string();
        let out = scaled
            .save_to_bufferv("jpeg", &[("quality", quality_str.as_str())])
            .map_err(|err| format!("Failed to encode image as JPEG: {err}"))?;
        let fits = out.len() <= MAX_UPLOAD_BYTES;
        encoded = Some(out);
        if fits {
            break;
        }
        quality = quality.saturating_sub(15).max(MIN_JPEG_QUALITY);
    }

    let final_bytes = encoded.ok_or_else(|| "Failed to encode image as JPEG.".to_string())?;
    if final_bytes.len() > MAX_UPLOAD_BYTES {
        return Err(format!(
            "Image is too large ({}; max {}).",
            format_byte_size(final_bytes.len() as u64),
            format_byte_size(MAX_UPLOAD_BYTES as u64)
        ));
    }

    Ok(CompressedImage {
        bytes: final_bytes,
        mime_type: "image/jpeg".to_string(),
        filename: sanitize_filename_with_ext(filename, "jpg"),
        width: out_w,
        height: out_h,
    })
}

/// Runs [`compress_image_bytes`] on a background thread and invokes `on_done`
/// on the GTK main loop without blocking UI rendering.
pub fn compress_image_async<F>(bytes: Vec<u8>, filename: String, on_done: F)
where
    F: FnOnce(Result<CompressedImage, String>) + 'static,
{
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let result = compress_image_bytes(&bytes, &filename);
        let _ = tx.send(result);
    });
    let mut callback = Some(on_done);
    glib::timeout_add_local(Duration::from_millis(16), move || match rx.try_recv() {
        Ok(res) => {
            if let Some(cb) = callback.take() {
                cb(res);
            }
            glib::ControlFlow::Break
        }
        Err(mpsc::TryRecvError::Empty) => glib::ControlFlow::Continue,
        Err(mpsc::TryRecvError::Disconnected) => glib::ControlFlow::Break,
    });
}

/// Decodes raw sanitized image bytes into a [`gdk::Texture`] on the GTK thread.
pub fn texture_from_bytes(bytes: &[u8], mime_type: Option<&str>) -> Option<gdk::Texture> {
    if bytes.is_empty() {
        return None;
    }
    let gbytes = glib::Bytes::from_owned(bytes.to_vec());
    if let Ok(tex) = gdk::Texture::from_bytes(&gbytes) {
        return Some(tex);
    }
    let pixbuf = decode_pixbuf(bytes, mime_type).ok()?;
    Some(gdk::Texture::for_pixbuf(&pixbuf))
}

fn decode_pixbuf(bytes: &[u8], mime_type: Option<&str>) -> Result<gdk_pixbuf::Pixbuf, String> {
    let loader = match mime_type {
        Some(mime) => gdk_pixbuf::PixbufLoader::with_mime_type(mime)
            .unwrap_or_else(|_| gdk_pixbuf::PixbufLoader::new()),
        None => gdk_pixbuf::PixbufLoader::new(),
    };
    loader
        .write(bytes)
        .map_err(|err| format!("Failed to decode image bytes: {err}"))?;
    loader
        .close()
        .map_err(|err| format!("Failed to finalize image decode: {err}"))?;
    loader
        .pixbuf()
        .ok_or_else(|| "Image decoder returned no pixel data.".to_string())
}

fn probe_dimensions(bytes: &[u8], mime_type: &str) -> Option<(u32, u32)> {
    let pixbuf = decode_pixbuf(bytes, Some(mime_type)).ok()?;
    Some((pixbuf.width().max(1) as u32, pixbuf.height().max(1) as u32))
}

/// Fetches an attachment variant off the main thread using `cache` (scoped by
/// `(server_url, identity, attachment_id, variant)` and guarded by cache generation)
/// with `ETag` revalidation and one unconditional retry on a `304` eviction race.
#[allow(clippy::too_many_arguments)]
pub fn fetch_attachment_async<F>(
    server_url: String,
    identity: String,
    attachment_id: String,
    variant: AttachmentVariant,
    cache: Arc<AttachmentCache>,
    api_client: Option<MumboApiClient>,
    bearer_token: Option<String>,
    on_done: F,
) where
    F: FnOnce(Result<(Vec<u8>, String), String>) + 'static,
{
    let expected_gen = cache.generation();
    if let Some(cached) = cache.get(&server_url, &identity, &attachment_id, variant) {
        on_done(Ok((cached.bytes, cached.mime_type)));
        return;
    }

    spawn_to_main(
        move || {
            let client = api_client
                .as_ref()
                .ok_or_else(|| "Not connected to a server.".to_string())?;
            let token = bearer_token
                .as_deref()
                .ok_or_else(|| "Join a channel to view authenticated images.".to_string())?;
            fetch_attachment_with_cache(
                &cache,
                expected_gen,
                &server_url,
                &identity,
                &attachment_id,
                variant,
                |if_none_match| {
                    client
                        .download_attachment(token, &attachment_id, variant, if_none_match)
                        .map_err(|err| {
                            if is_attachment_expired_error(&err) {
                                ATTACHMENT_EXPIRED_SENTINEL.to_string()
                            } else {
                                sanitize_original_download_error(&err.to_string())
                            }
                        })
                },
            )
        },
        on_done,
    );
}

/// Fetches a Live Photo companion video (`variant=live_video`) off the main thread
/// into the `0700`/`0600` temp-disk cache scoped by `(server_url, identity, attachment_id)`.
/// Marks `attachment_id` terminally expired on HTTP `410 Gone`.
#[allow(clippy::too_many_arguments)]
pub(crate) fn fetch_live_video_async<F>(
    server_url: String,
    identity: String,
    attachment_id: String,
    cache: Arc<AttachmentCache>,
    api_client: Option<MumboApiClient>,
    bearer_token: Option<String>,
    on_done: F,
) where
    F: FnOnce(Result<std::path::PathBuf, String>) + 'static,
{
    if !is_valid_attachment_id(&attachment_id) {
        on_done(Err("Invalid attachment identifier.".to_string()));
        return;
    }
    if cache.original_download_state(&attachment_id).is_expired() {
        on_done(Err("Media expired".to_string()));
        return;
    }
    if let Some(path) = cache.cached_live_video_file_path(&server_url, &identity, &attachment_id) {
        on_done(Ok(path));
        return;
    }
    let expected_gen = cache.generation();
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let res = (|| -> Result<std::path::PathBuf, String> {
            let client = api_client
                .as_ref()
                .ok_or_else(|| "Not connected to a server.".to_string())?;
            let token = bearer_token
                .as_deref()
                .ok_or_else(|| "Join a channel to view authenticated media.".to_string())?;
            match client.download_attachment_with_range(
                token,
                &attachment_id,
                AttachmentVariant::LiveVideo,
                None,
                None,
            ) {
                Ok(AttachmentDownloadResult::Data {
                    bytes, mime_type, ..
                }) => cache
                    .store_live_video_file(
                        &server_url,
                        &identity,
                        &attachment_id,
                        &bytes,
                        &mime_type,
                        expected_gen,
                    )
                    .map_err(|_| "Could not cache Live Photo video locally.".to_string())?
                    .ok_or_else(|| "Live Photo video unavailable.".to_string()),
                Ok(AttachmentDownloadResult::NotModified) => cache
                    .cached_live_video_file_path(&server_url, &identity, &attachment_id)
                    .ok_or_else(|| "Live Photo video unavailable.".to_string()),
                Err(err) => {
                    if is_attachment_expired_error(&err) {
                        cache.mark_expired(&attachment_id);
                        Err("Media expired".to_string())
                    } else {
                        Err(sanitize_original_download_error(&err.to_string()))
                    }
                }
            }
        })();
        let _ = tx.send(res);
    });

    let mut callback = Some(on_done);
    glib::timeout_add_local(Duration::from_millis(16), move || match rx.try_recv() {
        Ok(res) => {
            if let Some(cb) = callback.take() {
                cb(res);
            }
            glib::ControlFlow::Break
        }
        Err(mpsc::TryRecvError::Empty) => glib::ControlFlow::Continue,
        Err(mpsc::TryRecvError::Disconnected) => glib::ControlFlow::Break,
    });
}

/// Configuration for presenting the modal lightbox image gallery.
pub struct GalleryOptions {
    pub server_url: String,
    pub identity: String,
    pub attachment_ids: Vec<String>,
    pub initial_index: usize,
    pub metadata: HashMap<String, AttachmentResponse>,
    pub cache: Arc<AttachmentCache>,
    pub api_client: Option<MumboApiClient>,
    pub bearer_token: Option<String>,
    pub origin_rect: Option<(i32, i32, i32, i32)>,
    pub origin_fills_bounds: bool,
    pub bounds_registry: Option<SharedQuickLookBoundsRegistry>,
    pub reduced_motion: bool,
    pub is_voice_active: bool,
    pub is_deafened: bool,
    pub is_e2ee: bool,
    pub is_zh_hans: bool,
    pub attachment_retention_seconds: Option<i64>,
    pub return_focus_widget: Option<glib::WeakRef<gtk::Widget>>,
}

struct GalleryState {
    server_url: String,
    identity: String,
    expected_cache_gen: u64,
    attachment_ids: Vec<String>,
    current_index: Cell<usize>,
    zoom: Cell<f64>,
    pinch_base_zoom: Cell<f64>,
    metadata: HashMap<String, AttachmentResponse>,
    textures: RefCell<HashMap<String, gdk::Texture>>,
    failed_ids: RefCell<HashSet<String>>,
    loading_ids: RefCell<HashSet<String>>,
    active_media: Rc<RefCell<Option<gtk::MediaFile>>>,
    audio_policy: Rc<RefCell<LivePhotoAudioPolicy>>,
    closed: Cell<bool>,
    closing: Cell<bool>,
    transition_gen: Cell<u64>,
    transition_tick_id: RefCell<Option<gtk::TickCallbackId>>,
    origin_rect: Option<(i32, i32, i32, i32)>,
    origin_fills_bounds: bool,
    bounds_registry: Option<SharedQuickLookBoundsRegistry>,
    initial_index: usize,
    target_win_w: i32,
    target_win_h: i32,
    initial_img_dims: Option<(u32, u32)>,
    reduced_motion: bool,
    is_e2ee: bool,
    is_zh_hans: bool,
    return_focus_widget: Option<glib::WeakRef<gtk::Widget>>,
    anim_class: String,
    anim_provider: RefCell<Option<gtk::CssProvider>>,
    cache: Arc<AttachmentCache>,
    api_client: Option<MumboApiClient>,
    bearer_token: Option<String>,
    window: gtk::Window,
    root: gtk::Box,
    stage_overlay: gtk::Overlay,
    counter_label: gtk::Label,
    hdr_pill: gtk::Label,
    live_pill: gtk::Box,
    live_icon: gtk::Image,
    replay_button: gtk::Button,
    audio_button: gtk::Button,
    audio_icon: gtk::Image,
    meta_label: gtk::Label,
    picture: gtk::Picture,
    scroller: gtk::ScrolledWindow,
    spinner: gtk::Spinner,
    error_box: gtk::Box,
    expired_box: gtk::Box,
    prev_button: gtk::Button,
    next_button: gtk::Button,
}

/// Prefetches `AttachmentVariant::Original` into the bounded `AttachmentCache`
/// without mutating any UI widget, so opening Quick Look is instantaneous.
#[allow(clippy::too_many_arguments)]
pub fn prefetch_original_async(
    server_url: String,
    identity: String,
    attachment_id: String,
    cache: Arc<AttachmentCache>,
    api_client: Option<MumboApiClient>,
    bearer_token: Option<String>,
) {
    if !is_valid_attachment_id(&attachment_id)
        || cache.contains(
            &server_url,
            &identity,
            &attachment_id,
            AttachmentVariant::Original,
        )
    {
        return;
    }
    fetch_attachment_async(
        server_url,
        identity,
        attachment_id,
        AttachmentVariant::Original,
        cache,
        api_client,
        bearer_token,
        |_| {},
    );
}

fn load_cached_original_from_disk(
    cache: &AttachmentCache,
    attachment_id: &str,
    metadata: &HashMap<String, AttachmentResponse>,
) -> Option<(Vec<u8>, String)> {
    let path = match cache.original_download_state(attachment_id) {
        OriginalDownloadState::Ready(path) => path,
        _ => return None,
    };
    let bytes = std::fs::read(&path).ok()?;
    if bytes.is_empty() {
        return None;
    }
    let mime = sniff_image_mime(&bytes)
        .or_else(|| {
            metadata
                .get(attachment_id)
                .and_then(|m| normalize_image_mime_type(&m.mime_type))
        })
        .unwrap_or("image/png")
        .to_string();
    Some((bytes, mime))
}

/// Opens a modal lightbox gallery window replicating Apple's
/// `FullScreenImageGalleryView` (`macos-image-gallery-{light,dark}.png`).
///
/// Opens instantaneously from the local `0600` eager disk cache when `Ready`
/// (with zero reload flicker or resize jump) and preloads already-cached
/// siblings without blocking on unready siblings.
pub fn present_gallery<W, F>(parent: &W, opts: GalleryOptions, on_cleanup: F)
where
    W: IsA<gtk::Window>,
    F: Fn() + 'static,
{
    let valid_ids: Vec<String> = opts
        .attachment_ids
        .iter()
        .filter(|id| is_valid_attachment_id(id))
        .cloned()
        .collect();
    if valid_ids.is_empty() {
        return;
    }
    let start_index = opts.initial_index.min(valid_ids.len() - 1);
    let initial_id = valid_ids[start_index].clone();

    // Prefer ready eager local disk cache for zero-wait instant open.
    if opts.is_e2ee || opts.cache.original_download_state(&initial_id).is_expired() {
        let parent_win = parent.clone().upcast::<gtk::Window>();
        present_gallery_with_preloaded(&parent_win, opts, None, on_cleanup);
        return;
    }
    if let Some((bytes, mime)) =
        load_cached_original_from_disk(&opts.cache, &initial_id, &opts.metadata)
    {
        let parent_win = parent.clone().upcast::<gtk::Window>();
        present_gallery_with_preloaded(&parent_win, opts, Some((bytes, mime)), on_cleanup);
        return;
    }

    if let Some(cached) = opts.cache.get(
        &opts.server_url,
        &opts.identity,
        &initial_id,
        AttachmentVariant::Original,
    ) {
        let parent_win = parent.clone().upcast::<gtk::Window>();
        present_gallery_with_preloaded(
            &parent_win,
            opts,
            Some((cached.bytes, cached.mime_type)),
            on_cleanup,
        );
        return;
    }

    let expected_gen = opts.cache.generation();
    let cache_cb = Arc::clone(&opts.cache);
    let parent_weak = parent.upcast_ref::<gtk::Window>().downgrade();
    let server_url = opts.server_url.clone();
    let identity = opts.identity.clone();
    let api_client = opts.api_client.clone();
    let bearer_token = opts.bearer_token.clone();

    fetch_attachment_async(
        server_url,
        identity,
        initial_id,
        AttachmentVariant::Original,
        Arc::clone(&opts.cache),
        api_client,
        bearer_token,
        move |res| {
            if cache_cb.generation() != expected_gen {
                return;
            }
            let Some(parent_win) = parent_weak.upgrade() else {
                return;
            };
            present_gallery_with_preloaded(&parent_win, opts, res.ok(), on_cleanup);
        },
    );
}

fn present_gallery_with_preloaded<F>(
    parent: &gtk::Window,
    opts: GalleryOptions,
    initial_preload: Option<(Vec<u8>, String)>,
    on_cleanup: F,
) where
    F: Fn() + 'static,
{
    let valid_ids: Vec<String> = opts
        .attachment_ids
        .into_iter()
        .filter(|id| is_valid_attachment_id(id))
        .collect();
    if valid_ids.is_empty() {
        return;
    }
    let start_index = opts.initial_index.min(valid_ids.len() - 1);
    let initial_id = valid_ids[start_index].clone();
    let preloaded_dims = initial_preload
        .as_ref()
        .and_then(|(bytes, _)| resolve_image_dimensions_from_bytes(bytes))
        .or_else(|| opts.metadata.get(&initial_id).map(|m| (m.width, m.height)));
    // 100% scale means one image pixel per device pixel, not per logical pixel.
    let scale_factor = parent.scale_factor();
    let preloaded_dims = preloaded_dims.map(|(w, h)| {
        (
            logical_image_dimension(w, scale_factor),
            logical_image_dimension(h, scale_factor),
        )
    });
    let (monitor_w, monitor_h) = active_monitor_geometry(parent);
    let (init_win_w, init_win_h) = compute_proportional_quick_look_size(
        preloaded_dims.map(|(w, _)| w),
        preloaded_dims.map(|(_, h)| h),
        monitor_w,
        monitor_h,
    );

    let window = gtk::Window::new();
    window.set_title(Some("Image Gallery"));
    window.set_modal(true);
    window.set_transient_for(Some(parent));
    window.set_default_size(init_win_w, init_win_h);
    window.set_size_request(QUICK_LOOK_MIN_WIDTH, QUICK_LOOK_MIN_HEIGHT);
    // The window itself stays transparent so only `root` fades: no black flash.
    window.add_css_class("mumbo-gallery-window");

    // Top bar: `N / M` capsule pill + `LIVE` / `HDR` badges + replay / audio + `32×32` close button.
    let counter_label = gtk::Label::new(None);
    counter_label.add_css_class("mumbo-gallery-pill");
    counter_label.set_halign(gtk::Align::Start);

    let (live_pill, live_icon) = build_live_badge_pill(false);
    let hdr_pill = build_hdr_badge_pill(false);

    let replay_button = gtk::Button::from_icon_name("view-refresh-symbolic");
    replay_button.add_css_class("mumbo-gallery-close-btn");
    replay_button.add_css_class("flat");
    replay_button.set_size_request(32, 32);
    replay_button.set_tooltip_text(Some(if opts.is_zh_hans {
        "重播实况照片"
    } else {
        "Replay Live Photo"
    }));
    replay_button.set_visible(false);

    let (audio_button, audio_icon) = build_live_audio_toggle_button(false, opts.is_zh_hans);
    audio_button.set_valign(gtk::Align::Center);

    let close_button = gtk::Button::from_icon_name("window-close-symbolic");
    close_button.add_css_class("mumbo-gallery-close-btn");
    close_button.set_size_request(32, 32);
    close_button.set_tooltip_text(Some("Close gallery (Esc)"));
    close_button.set_halign(gtk::Align::End);

    let top_spacer = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    top_spacer.set_hexpand(true);

    let top_bar = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    top_bar.set_margin_start(16);
    top_bar.set_margin_end(16);
    top_bar.set_margin_top(16);
    top_bar.set_margin_bottom(8);
    top_bar.append(&counter_label);
    top_bar.append(&live_pill);
    top_bar.append(&hdr_pill);
    top_bar.append(&top_spacer);
    top_bar.append(&replay_button);
    top_bar.append(&audio_button);
    top_bar.append(&close_button);

    // Center stage: scrollable zoomable image + spinner + error/retry + prev/next pills.
    let picture = gtk::Picture::new();
    picture.set_content_fit(gtk::ContentFit::Contain);
    picture.set_can_shrink(true);
    picture.set_hexpand(true);
    picture.set_vexpand(true);
    picture.set_halign(gtk::Align::Center);
    picture.set_valign(gtk::Align::Center);
    picture.set_alternative_text(Some("Image attachment"));

    let scroller = gtk::ScrolledWindow::new();
    scroller.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Never);
    scroller.set_hexpand(true);
    scroller.set_vexpand(true);
    scroller.set_child(Some(&picture));

    let spinner = gtk::Spinner::new();
    spinner.set_halign(gtk::Align::Center);
    spinner.set_valign(gtk::Align::Center);
    spinner.set_size_request(36, 36);
    spinner.set_visible(false);

    let err_icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
    err_icon.set_pixel_size(40);
    err_icon.add_css_class("mumbo-gallery-muted");

    let err_label = gtk::Label::new(Some("Unable to load full-resolution image"));
    err_label.add_css_class("mumbo-gallery-meta");

    let retry_button = gtk::Button::with_label("Retry");
    retry_button.add_css_class("suggested-action");

    let error_box = gtk::Box::new(gtk::Orientation::Vertical, 10);
    error_box.set_halign(gtk::Align::Center);
    error_box.set_valign(gtk::Align::Center);
    error_box.set_visible(false);
    error_box.append(&err_icon);
    error_box.append(&err_label);
    error_box.append(&retry_button);

    let expired_box =
        build_expired_media_placeholder(opts.is_zh_hans, opts.attachment_retention_seconds, false);
    expired_box.set_halign(gtk::Align::Center);
    expired_box.set_valign(gtk::Align::Center);
    expired_box.set_size_request(280, 220);

    let prev_button = gtk::Button::from_icon_name("go-previous-symbolic");
    prev_button.add_css_class("mumbo-gallery-nav-btn");
    prev_button.set_size_request(40, 40);
    prev_button.set_halign(gtk::Align::Start);
    prev_button.set_valign(gtk::Align::Center);
    prev_button.set_margin_start(16);
    prev_button.set_tooltip_text(Some("Previous image (Left)"));

    let next_button = gtk::Button::from_icon_name("go-next-symbolic");
    next_button.add_css_class("mumbo-gallery-nav-btn");
    next_button.set_size_request(40, 40);
    next_button.set_halign(gtk::Align::End);
    next_button.set_valign(gtk::Align::Center);
    next_button.set_margin_end(16);
    next_button.set_tooltip_text(Some("Next image (Right)"));

    let has_multiple = valid_ids.len() > 1;
    prev_button.set_visible(has_multiple);
    next_button.set_visible(has_multiple);

    let scroller_fade = wrap_gallery_scroll_edge_fade(&scroller);

    let stage_overlay = gtk::Overlay::new();
    stage_overlay.set_vexpand(true);
    stage_overlay.set_hexpand(true);
    stage_overlay.set_child(Some(&scroller_fade));
    stage_overlay.add_overlay(&spinner);
    stage_overlay.add_overlay(&error_box);
    stage_overlay.add_overlay(&expired_box);
    stage_overlay.add_overlay(&prev_button);
    stage_overlay.add_overlay(&next_button);

    // Bottom bar: `<width> × <height> · <size>` + hint.
    let meta_label = gtk::Label::new(None);
    meta_label.add_css_class("mumbo-gallery-meta");
    meta_label.set_halign(gtk::Align::Start);

    let bottom_spacer = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    bottom_spacer.set_hexpand(true);

    let hint_label = gtk::Label::new(Some("Double-click to zoom · Space / Esc to close"));
    hint_label.add_css_class("mumbo-gallery-hint");
    hint_label.set_halign(gtk::Align::End);

    let bottom_bar = gtk::Box::new(gtk::Orientation::Horizontal, 12);
    bottom_bar.set_margin_start(16);
    bottom_bar.set_margin_end(16);
    bottom_bar.set_margin_top(10);
    bottom_bar.set_margin_bottom(12);
    bottom_bar.append(&meta_label);
    bottom_bar.append(&bottom_spacer);
    bottom_bar.append(&hint_label);

    let anim_seq = GALLERY_INSTANCE_SEQ.fetch_add(1, Ordering::Relaxed);
    let anim_class = format!("mumbo-gallery-stage-{anim_seq}");
    stage_overlay.add_css_class(&anim_class);

    let anim_provider = if opts.reduced_motion {
        None
    } else {
        let provider = gtk::CssProvider::new();
        if let Some(display) = gdk::Display::default() {
            gtk::style_context_add_provider_for_display(
                &display,
                &provider,
                gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
            );
        }
        Some(provider)
    };

    let root = gtk::Box::new(gtk::Orientation::Vertical, 0);
    root.add_css_class("mumbo-gallery-backdrop");
    root.append(&top_bar);
    root.append(&stage_overlay);
    root.append(&bottom_bar);
    window.set_child(Some(&root));

    let expected_cache_gen = opts.cache.generation();
    let state = Rc::new(GalleryState {
        server_url: opts.server_url,
        identity: opts.identity,
        expected_cache_gen,
        attachment_ids: valid_ids,
        current_index: Cell::new(start_index),
        zoom: Cell::new(MIN_ZOOM),
        pinch_base_zoom: Cell::new(MIN_ZOOM),
        metadata: opts.metadata,
        textures: RefCell::new(HashMap::new()),
        failed_ids: RefCell::new(HashSet::new()),
        loading_ids: RefCell::new(HashSet::new()),
        active_media: Rc::new(RefCell::new(None)),
        audio_policy: Rc::new(RefCell::new(LivePhotoAudioPolicy::new(
            opts.is_voice_active,
            opts.is_deafened,
        ))),
        closed: Cell::new(false),
        closing: Cell::new(false),
        transition_gen: Cell::new(0),
        transition_tick_id: RefCell::new(None),
        origin_rect: opts.origin_rect,
        origin_fills_bounds: opts.origin_fills_bounds,
        bounds_registry: opts.bounds_registry,
        initial_index: start_index,
        target_win_w: init_win_w,
        target_win_h: init_win_h,
        initial_img_dims: preloaded_dims,
        reduced_motion: opts.reduced_motion,
        is_e2ee: opts.is_e2ee,
        is_zh_hans: opts.is_zh_hans,
        return_focus_widget: opts.return_focus_widget,
        anim_class,
        anim_provider: RefCell::new(anim_provider),
        cache: opts.cache,
        api_client: opts.api_client,
        bearer_token: opts.bearer_token,
        window: window.clone(),
        root: root.clone(),
        stage_overlay: stage_overlay.clone(),
        counter_label,
        hdr_pill,
        live_pill,
        live_icon,
        replay_button: replay_button.clone(),
        audio_button: audio_button.clone(),
        audio_icon,
        meta_label,
        picture: picture.clone(),
        scroller: scroller.clone(),
        spinner,
        error_box,
        expired_box,
        prev_button: prev_button.clone(),
        next_button: next_button.clone(),
    });

    attach_gallery_context_menu(&state);

    // Close button & cleanup handler.
    let cleanup = Rc::new(on_cleanup);
    let st_btn_close = Rc::clone(&state);
    close_button.connect_clicked(move |_| {
        begin_close_gallery(&st_btn_close);
    });

    let st_close = Rc::clone(&state);
    let cleanup_close = Rc::clone(&cleanup);
    window.connect_close_request(move |_| {
        if !st_close.closed.replace(true) {
            cleanup_gallery_resources(&st_close);
            cleanup_close();
        }
        glib::Propagation::Proceed
    });

    // Prev / Next navigation.
    let st_prev = Rc::clone(&state);
    prev_button.connect_clicked(move |_| {
        step_gallery(&st_prev, -1);
    });
    let st_next = Rc::clone(&state);
    next_button.connect_clicked(move |_| {
        step_gallery(&st_next, 1);
    });

    // Retry button.
    let st_retry = Rc::clone(&state);
    retry_button.connect_clicked(move |_| {
        if let Some(id) = current_id(&st_retry) {
            if st_retry.cache.original_download_state(&id).is_expired() {
                refresh_gallery_view(&st_retry);
                return;
            }
            st_retry.failed_ids.borrow_mut().remove(&id);
            ensure_current_loaded(&st_retry);
        }
    });

    // Live Photo replay & audio toggle buttons (audio isolated from voice transport).
    let st_replay = Rc::clone(&state);
    replay_button.connect_clicked(move |_| {
        start_gallery_live_playback(&st_replay);
    });
    let st_audio = Rc::clone(&state);
    audio_button.connect_clicked(move |btn| {
        let muted = st_audio.audio_policy.borrow_mut().toggle_audio();
        if let Some(media) = st_audio.active_media.borrow().as_ref() {
            media.set_muted(muted);
        }
        apply_live_audio_button_state(btn, &st_audio.audio_icon, muted, st_audio.is_zh_hans);
    });

    // Double-click toggles 1× / 2× zoom.
    let click = gtk::GestureClick::new();
    let st_click = Rc::clone(&state);
    click.connect_pressed(move |_, n_press, _, _| {
        if n_press == 2 {
            let next_zoom = if st_click.zoom.get() > 1.05 {
                MIN_ZOOM
            } else {
                DOUBLE_CLICK_ZOOM
            };
            apply_zoom(&st_click, next_zoom);
        }
    });
    picture.add_controller(click);

    // Pinch-to-zoom (`1×–4×`).
    let pinch = gtk::GestureZoom::new();
    let st_pinch_begin = Rc::clone(&state);
    pinch.connect_begin(move |_, _| {
        st_pinch_begin
            .pinch_base_zoom
            .set(st_pinch_begin.zoom.get());
    });
    let st_pinch = Rc::clone(&state);
    pinch.connect_scale_changed(move |_, scale| {
        let target = (st_pinch.pinch_base_zoom.get() * scale).clamp(MIN_ZOOM, MAX_ZOOM);
        apply_zoom(&st_pinch, target);
    });
    scroller.add_controller(pinch);

    // Ctrl + scroll wheel zoom (`1×–4×`).
    let scroll_ctrl = gtk::EventControllerScroll::new(
        gtk::EventControllerScrollFlags::VERTICAL | gtk::EventControllerScrollFlags::DISCRETE,
    );
    let st_scroll = Rc::clone(&state);
    scroll_ctrl.connect_scroll(move |ctrl, _dx, dy| {
        if !ctrl
            .current_event_state()
            .contains(gdk::ModifierType::CONTROL_MASK)
        {
            return glib::Propagation::Proceed;
        }
        let delta = if dy < 0.0 { 0.25 } else { -0.25 };
        let next = (st_scroll.zoom.get() + delta).clamp(MIN_ZOOM, MAX_ZOOM);
        apply_zoom(&st_scroll, next);
        glib::Propagation::Stop
    });
    scroller.add_controller(scroll_ctrl);

    // Keyboard shortcuts: Left / Right / Space / Esc.
    let key_ctrl = gtk::EventControllerKey::new();
    key_ctrl.set_propagation_phase(gtk::PropagationPhase::Capture);
    let st_key = Rc::clone(&state);
    key_ctrl.connect_key_pressed(move |_, key, _, mods| {
        let Some(name) = key.name() else {
            return glib::Propagation::Proceed;
        };
        let has_mods = mods.contains(gdk::ModifierType::CONTROL_MASK)
            || mods.contains(gdk::ModifierType::ALT_MASK)
            || mods.contains(gdk::ModifierType::SUPER_MASK);
        if mods.contains(gdk::ModifierType::CONTROL_MASK) && matches!(name.as_str(), "c" | "C") {
            copy_current_image(&st_key);
            return glib::Propagation::Stop;
        }
        match decide_quick_look_key_action(name.as_str(), false, true, false, has_mods) {
            QuickLookKeyAction::Prev => {
                step_gallery(&st_key, -1);
                glib::Propagation::Stop
            }
            QuickLookKeyAction::Next => {
                step_gallery(&st_key, 1);
                glib::Propagation::Stop
            }
            QuickLookKeyAction::Close => {
                if name.as_str() == "space" {
                    if let Some(focused) = gtk::prelude::GtkWindowExt::focus(&st_key.window) {
                        if focused.is::<gtk::Button>() {
                            return glib::Propagation::Proceed;
                        }
                    }
                }
                begin_close_gallery(&st_key);
                glib::Propagation::Stop
            }
            _ => glib::Propagation::Proceed,
        }
    });
    window.add_controller(key_ctrl);

    if let Some((bytes, mime)) = initial_preload {
        if let Some(tex) = texture_from_bytes(&bytes, Some(&mime)) {
            state.textures.borrow_mut().insert(initial_id.clone(), tex);
        } else {
            state.failed_ids.borrow_mut().insert(initial_id.clone());
        }
    }

    // Preload any already-cached sibling images without blocking on unready siblings.
    for sibling_id in &state.attachment_ids {
        if sibling_id == &initial_id || state.textures.borrow().contains_key(sibling_id) {
            continue;
        }
        let cached = load_cached_original_from_disk(&state.cache, sibling_id, &state.metadata)
            .or_else(|| {
                state
                    .cache
                    .get(
                        &state.server_url,
                        &state.identity,
                        sibling_id,
                        AttachmentVariant::Original,
                    )
                    .map(|entry| (entry.bytes, entry.mime_type))
            });
        if let Some((bytes, mime)) = cached {
            if let Some(tex) = texture_from_bytes(&bytes, Some(&mime)) {
                state.textures.borrow_mut().insert(sibling_id.clone(), tex);
            }
        }
    }

    refresh_gallery_view(&state);
    let initial_settled = {
        let loaded = state.textures.borrow().contains_key(&initial_id);
        let failed = state.failed_ids.borrow().contains(&initial_id);
        loaded || failed
    };
    if !initial_settled {
        ensure_current_loaded(&state);
    } else {
        start_gallery_live_playback(&state);
    }
    window.present();
    run_gallery_transition(&state, false);
}

fn stop_gallery_live_playback(state: &GalleryState) {
    state.audio_policy.borrow_mut().end_playback();
    let still = current_id(state).and_then(|id| state.textures.borrow().get(&id).cloned());
    stop_media_file(&state.active_media, Some(&state.picture), still.as_ref());
    state.audio_button.set_visible(false);
    set_live_badge_playing(&state.live_icon, false);
}

fn start_gallery_live_playback(state: &Rc<GalleryState>) {
    if state.closed.get() {
        return;
    }
    let Some(id) = current_id(state) else {
        return;
    };
    let is_expired = state.cache.original_download_state(&id).is_expired();
    if !is_live_photo_playback_allowed(state.is_e2ee, is_expired, state.metadata.get(&id)) {
        return;
    }
    let st_weak = Rc::downgrade(state);
    let play_id = id.clone();
    fetch_live_video_async(
        state.server_url.clone(),
        state.identity.clone(),
        id,
        Arc::clone(&state.cache),
        state.api_client.clone(),
        state.bearer_token.clone(),
        move |res| {
            let Some(st) = st_weak.upgrade() else {
                return;
            };
            if st.closed.get() || current_id(&st).as_deref() != Some(play_id.as_str()) {
                return;
            }
            match res {
                Ok(path) => {
                    if st.cache.original_download_state(&play_id).is_expired() {
                        refresh_gallery_view(&st);
                        return;
                    }
                    st.audio_policy.borrow_mut().begin_playback(false);
                    let muted = st.audio_policy.borrow().is_effective_muted();
                    apply_live_audio_button_state(
                        &st.audio_button,
                        &st.audio_icon,
                        muted,
                        st.is_zh_hans,
                    );
                    st.audio_button.set_visible(true);
                    set_live_badge_playing(&st.live_icon, true);
                    let pic_weak = st.picture.downgrade();
                    let st_still = Rc::downgrade(&st);
                    let id_still = play_id.clone();
                    let st_err = Rc::downgrade(&st);
                    start_media_file_playback(
                        &st.active_media,
                        &path,
                        muted,
                        &pic_weak,
                        move || {
                            st_still
                                .upgrade()
                                .and_then(|s| s.textures.borrow().get(&id_still).cloned())
                        },
                        move || {
                            if let Some(s) = st_err.upgrade() {
                                stop_gallery_live_playback(&s);
                            }
                        },
                    );
                }
                Err(err) => {
                    if is_attachment_expired_message(&err) {
                        refresh_gallery_view(&st);
                    }
                }
            }
        },
    );
}

fn cleanup_gallery_resources(state: &GalleryState) {
    stop_gallery_live_playback(state);
    state
        .transition_gen
        .set(state.transition_gen.get().wrapping_add(1));
    let maybe_tick = state.transition_tick_id.borrow_mut().take();
    if let Some(tick_id) = maybe_tick {
        tick_id.remove();
    }
    state.textures.borrow_mut().clear();
    state.loading_ids.borrow_mut().clear();
    state.failed_ids.borrow_mut().clear();
    // Do NOT delete eager `.original` disk cache temp files when merely closing Quick Look;
    // `AttachmentCache` manages eviction and session-scoped cleanup deterministically.
    let maybe_provider = state.anim_provider.borrow_mut().take();
    if let (Some(provider), Some(display)) = (maybe_provider, gdk::Display::default()) {
        gtk::style_context_remove_provider_for_display(&display, &provider);
    }
    if let Some(weak) = state.return_focus_widget.as_ref() {
        if let Some(widget) = weak.upgrade() {
            if widget.is_mapped() && widget.is_focusable() {
                let _ = widget.grab_focus();
            }
        }
    }
}

/// Logical size of the displayed image; `initial_img_dims` is already logical.
fn current_image_dims(state: &GalleryState) -> Option<(u32, u32)> {
    let scale_factor = state.window.scale_factor();
    let logical = |w: u32, h: u32| {
        Some((
            logical_image_dimension(w, scale_factor),
            logical_image_dimension(h, scale_factor),
        ))
    };
    if let Some(id) = current_id(state) {
        if let Some(meta) = state.metadata.get(&id) {
            if meta.width > 0 && meta.height > 0 {
                return logical(meta.width, meta.height);
            }
        }
        if let Some(tex) = state.textures.borrow().get(&id) {
            let w = tex.width();
            let h = tex.height();
            if w > 0 && h > 0 {
                return logical(w as u32, h as u32);
            }
        }
    }
    if state.current_index.get() == state.initial_index {
        state.initial_img_dims
    } else {
        None
    }
}

fn apply_gallery_stage_frame(state: &GalleryState, raw_progress: f64) {
    let allocated_w = state.stage_overlay.width();
    let allocated_h = state.stage_overlay.height();
    let target_w = if allocated_w > 1 {
        allocated_w
    } else {
        state.target_win_w
    };
    let target_h = if allocated_h > 1 {
        allocated_h
    } else {
        (state.target_win_h - QUICK_LOOK_CHROME_HEIGHT).max(1)
    };
    let resolved_entry = match (&state.bounds_registry, current_id(state)) {
        (Some(registry), Some(id)) => resolve_quick_look_bounds(registry, &id),
        (Some(_), None) => None,
        (None, _) => state.origin_rect.map(|rect| ThumbnailBoundsEntry {
            rect,
            fills_bounds: state.origin_fills_bounds,
        }),
    };
    let img_dims = current_image_dims(state);
    let exact_origin = resolved_entry.and_then(|entry| {
        let (x, y, w, h) =
            transition_source_rect(entry, img_dims.map(|(w, _)| w), img_dims.map(|(_, h)| h));
        let thumbnail = (f64::from(x), f64::from(y), f64::from(w), f64::from(h));
        let parent_size = state
            .window
            .transient_for()
            .map(|p| (p.width(), p.height()))?;
        // The stage carries the animated transform, so derive its resting offset
        // from the untransformed root and top bar.
        let root_y = widget_bounds_in_window(&state.root, &state.window).map_or(0, |(_, y, ..)| y);
        let top_bar_h = state.root.first_child().map_or(0, |bar| {
            bar.margin_top() + bar.height() + bar.margin_bottom()
        });
        let stage_rect = (0, root_y + top_bar_h, target_w, target_h);
        gallery_stage_origin_rect(
            thumbnail,
            img_dims,
            GalleryStageGeometry {
                parent_size,
                window_size: (
                    state.window.width().max(state.target_win_w),
                    state.window.height().max(state.target_win_h),
                ),
                stage_rect,
            },
        )
    });
    let frame = gallery_transition_frame(
        exact_origin,
        target_w,
        target_h,
        raw_progress,
        state.reduced_motion,
    );
    state.root.set_opacity(frame.opacity);
    let provider_opt = state.anim_provider.borrow().clone();
    if let Some(provider) = provider_opt {
        if raw_progress >= 0.999 {
            provider.load_from_string(&format!(".{} {{ transform: none; }}", state.anim_class));
        } else {
            provider.load_from_string(&format!(
                ".{} {{ transform: translate({:.1}px, {:.1}px) scale({:.3}, {:.3}); }}",
                state.anim_class, frame.offset_x, frame.offset_y, frame.scale_x, frame.scale_y
            ));
        }
    }
}

fn run_gallery_transition(state: &Rc<GalleryState>, closing: bool) {
    let gen = state.transition_gen.get().wrapping_add(1);
    state.transition_gen.set(gen);
    let prev_tick = state.transition_tick_id.borrow_mut().take();
    if let Some(tick_id) = prev_tick {
        tick_id.remove();
    }

    let duration_us = if state.reduced_motion {
        REDUCED_MOTION_FADE_DURATION_MS * 1000.0
    } else {
        GALLERY_TRANSITION_DURATION_MS * 1000.0
    };
    let start_progress = if closing { 1.0 } else { 0.0 };
    apply_gallery_stage_frame(state, start_progress);

    let st_tick = Rc::clone(state);
    let start_time: Rc<Cell<Option<i64>>> = Rc::new(Cell::new(None));
    let root_for_tick = state.root.clone();
    let tick_id = root_for_tick.add_tick_callback(move |_, clock| {
        if st_tick.closed.get() || st_tick.transition_gen.get() != gen {
            return glib::ControlFlow::Break;
        }
        let now = clock.frame_time();
        let start = match start_time.get() {
            Some(t) => t,
            None => {
                start_time.set(Some(now));
                now
            }
        };
        let t = ((now - start) as f64 / duration_us).clamp(0.0, 1.0);
        let progress = if closing { 1.0 - t } else { t };
        apply_gallery_stage_frame(&st_tick, progress);
        if t >= 1.0 {
            let _ = st_tick.transition_tick_id.borrow_mut().take();
            if closing {
                st_tick.window.close();
            }
            glib::ControlFlow::Break
        } else {
            glib::ControlFlow::Continue
        }
    });
    *state.transition_tick_id.borrow_mut() = Some(tick_id);
}

fn begin_close_gallery(state: &Rc<GalleryState>) {
    if state.closed.get() || state.closing.replace(true) {
        return;
    }
    if !state.window.is_mapped() {
        state.window.close();
        return;
    }
    run_gallery_transition(state, true);
}

/// Copies the displayed image to the clipboard, if it has loaded.
fn copy_current_image(state: &GalleryState) {
    let texture = current_id(state).and_then(|id| state.textures.borrow().get(&id).cloned());
    if let Some(texture) = texture {
        state.window.clipboard().set_texture(&texture);
    }
}

/// Adds a right-click `Copy Image` menu to the gallery stage.
fn attach_gallery_context_menu(state: &Rc<GalleryState>) {
    let copy_action = gio::SimpleAction::new("copy-image", None);
    let state_copy = Rc::downgrade(state);
    copy_action.connect_activate(move |_, _| {
        if let Some(state) = state_copy.upgrade() {
            copy_current_image(&state);
        }
    });
    let actions = gio::SimpleActionGroup::new();
    actions.add_action(&copy_action);
    state
        .stage_overlay
        .insert_action_group("gallery", Some(&actions));

    let right_click = gtk::GestureClick::new();
    right_click.set_button(gdk::BUTTON_SECONDARY);
    let state_menu = Rc::downgrade(state);
    right_click.connect_pressed(move |gesture, _, x, y| {
        let Some(state) = state_menu.upgrade() else {
            return;
        };
        gesture.set_state(gtk::EventSequenceState::Claimed);
        copy_action.set_enabled(
            current_id(&state).is_some_and(|id| state.textures.borrow().contains_key(&id)),
        );
        let menu = gio::Menu::new();
        menu.append(
            Some(if state.is_zh_hans {
                "复制图片"
            } else {
                "Copy Image"
            }),
            Some("gallery.copy-image"),
        );
        let popover = gtk::PopoverMenu::from_model(Some(&menu));
        popover.set_parent(&state.stage_overlay);
        popover.set_has_arrow(false);
        popover.set_pointing_to(Some(&gdk::Rectangle::new(x as i32, y as i32, 1, 1)));
        popover.connect_closed(|p| {
            // Unparent after the chosen action has run.
            let p = p.clone();
            glib::idle_add_local_once(move || {
                if p.parent().is_some() {
                    p.unparent();
                }
            });
        });
        popover.popup();
    });
    state.stage_overlay.add_controller(right_click);
}

fn current_id(state: &GalleryState) -> Option<String> {
    state.attachment_ids.get(state.current_index.get()).cloned()
}

fn step_gallery(state: &Rc<GalleryState>, delta: isize) {
    let len = state.attachment_ids.len() as isize;
    if len == 0 {
        return;
    }
    let next = state.current_index.get() as isize + delta;
    if next < 0 || next >= len {
        return;
    }
    stop_gallery_live_playback(state);
    state.current_index.set(next as usize);
    state.zoom.set(MIN_ZOOM);
    refresh_gallery_view(state);
    ensure_current_loaded(state);
    start_gallery_live_playback(state);
}

fn apply_zoom(state: &GalleryState, zoom: f64) {
    let clamped = zoom.clamp(MIN_ZOOM, MAX_ZOOM);
    state.zoom.set(clamped);
    if clamped <= 1.01 {
        state
            .scroller
            .set_policy(gtk::PolicyType::Never, gtk::PolicyType::Never);
        state.picture.set_hexpand(true);
        state.picture.set_vexpand(true);
        state.picture.set_size_request(-1, -1);
        return;
    }

    state
        .scroller
        .set_policy(gtk::PolicyType::Automatic, gtk::PolicyType::Automatic);
    state.picture.set_hexpand(false);
    state.picture.set_vexpand(false);

    let view_w = f64::from(state.scroller.width().max(QUICK_LOOK_MIN_WIDTH - 32));
    let view_h = f64::from(state.scroller.height().max(QUICK_LOOK_MIN_HEIGHT - 120));
    let (nat_w, nat_h) = current_id(state)
        .and_then(|id| state.textures.borrow().get(&id).cloned())
        .map(|t| (f64::from(t.width().max(1)), f64::from(t.height().max(1))))
        .unwrap_or((view_w, view_h));

    let fit_scale = (view_w / nat_w).min(view_h / nat_h).min(1.0);
    let target_w = (nat_w * fit_scale * clamped).round().max(1.0) as i32;
    let target_h = (nat_h * fit_scale * clamped).round().max(1.0) as i32;
    state.picture.set_size_request(target_w, target_h);
}

fn refresh_gallery_view(state: &GalleryState) {
    let total = state.attachment_ids.len();
    let idx = state.current_index.get().min(total.saturating_sub(1));
    state
        .counter_label
        .set_text(&format!("{} / {}", idx + 1, total));

    let at_start = idx == 0;
    let at_end = idx + 1 >= total;
    state.prev_button.set_sensitive(!at_start);
    state
        .prev_button
        .set_opacity(if at_start { 0.25 } else { 0.90 });
    state.next_button.set_sensitive(!at_end);
    state
        .next_button
        .set_opacity(if at_end { 0.25 } else { 0.90 });

    let Some(id) = current_id(state) else {
        return;
    };
    let is_expired = state.cache.original_download_state(&id).is_expired();
    let meta = state.metadata.get(&id);
    let badge_vis = attachment_badge_visibility(meta, is_expired);
    state.hdr_pill.set_visible(badge_vis.show_hdr);
    state.live_pill.set_visible(badge_vis.show_live);
    let can_play_live = is_live_photo_playback_allowed(state.is_e2ee, is_expired, meta);
    state.replay_button.set_visible(can_play_live);
    if !can_play_live {
        state.audio_button.set_visible(false);
    }

    if is_expired {
        state.meta_label.set_text("");
        state.picture.set_paintable(None::<&gdk::Texture>);
        state.picture.set_visible(false);
        state.spinner.stop();
        state.spinner.set_visible(false);
        state.error_box.set_visible(false);
        state.expired_box.set_visible(true);
        return;
    }
    state.expired_box.set_visible(false);

    if let Some(meta) = meta {
        state.meta_label.set_text(&format!(
            "{} × {} · {}",
            meta.width,
            meta.height,
            format_byte_size(meta.size_bytes)
        ));
    } else {
        let dims = state
            .textures
            .borrow()
            .get(&id)
            .map(|tex| (tex.width(), tex.height()));
        if let Some((w, h)) = dims {
            state.meta_label.set_text(&format!("{w} × {h}"));
        } else {
            state.meta_label.set_text("");
        }
    }

    if let Some(tex) = state.textures.borrow().get(&id).cloned() {
        state.picture.set_paintable(Some(&tex));
        state.picture.set_visible(true);
        state.spinner.stop();
        state.spinner.set_visible(false);
        state.error_box.set_visible(false);
        apply_zoom(state, state.zoom.get());
    } else if state.failed_ids.borrow().contains(&id) {
        state.picture.set_paintable(None::<&gdk::Texture>);
        state.picture.set_visible(false);
        state.spinner.stop();
        state.spinner.set_visible(false);
        state.error_box.set_visible(true);
    } else {
        state.picture.set_paintable(None::<&gdk::Texture>);
        state.picture.set_visible(false);
        state.error_box.set_visible(false);
        state.spinner.set_visible(true);
        state.spinner.start();
    }
}

fn ensure_current_loaded(state: &Rc<GalleryState>) {
    let Some(id) = current_id(state) else {
        return;
    };
    if state.closed.get() {
        return;
    }
    if state.cache.original_download_state(&id).is_expired() {
        refresh_gallery_view(state);
        return;
    }
    if state.is_e2ee {
        state.failed_ids.borrow_mut().insert(id);
        refresh_gallery_view(state);
        return;
    }
    if !state.textures.borrow().contains_key(&id) {
        if let Some((bytes, mime)) =
            load_cached_original_from_disk(&state.cache, &id, &state.metadata)
        {
            if let Some(tex) = texture_from_bytes(&bytes, Some(&mime)) {
                state.textures.borrow_mut().insert(id.clone(), tex);
                state.failed_ids.borrow_mut().remove(&id);
                refresh_gallery_view(state);
                return;
            }
        }
    }
    if state.textures.borrow().contains_key(&id)
        || state.failed_ids.borrow().contains(&id)
        || !state.loading_ids.borrow_mut().insert(id.clone())
    {
        refresh_gallery_view(state);
        return;
    }

    refresh_gallery_view(state);
    let st_done = Rc::clone(state);
    let loaded_id = id.clone();
    fetch_attachment_async(
        state.server_url.clone(),
        state.identity.clone(),
        id,
        AttachmentVariant::Original,
        Arc::clone(&state.cache),
        state.api_client.clone(),
        state.bearer_token.clone(),
        move |res| {
            if st_done.closed.get() || st_done.cache.generation() != st_done.expected_cache_gen {
                return;
            }
            st_done.loading_ids.borrow_mut().remove(&loaded_id);
            match res {
                Ok((bytes, mime)) => {
                    if let Some(tex) = texture_from_bytes(&bytes, Some(&mime)) {
                        st_done.textures.borrow_mut().insert(loaded_id.clone(), tex);
                        st_done.failed_ids.borrow_mut().remove(&loaded_id);
                    } else {
                        st_done.failed_ids.borrow_mut().insert(loaded_id.clone());
                    }
                }
                Err(err) => {
                    if !is_attachment_expired_message(&err) {
                        st_done.failed_ids.borrow_mut().insert(loaded_id.clone());
                    }
                }
            }
            if current_id(&st_done).as_deref() == Some(loaded_id.as_str()) {
                refresh_gallery_view(&st_done);
            }
        },
    );
}
