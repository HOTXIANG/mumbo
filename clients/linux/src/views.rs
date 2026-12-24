//! Native GTK4 / libadwaita desktop UI for Mumbo.
//!
//! Uses an adaptive `AdwNavigationSplitView` layout:
//! - Sidebar: channel search, hierarchical indented channel tree (`mumbo-core`),
//!   server connect/disconnect & refresh controls, and mute/deafen toggles.
//! - Content: welcome/connect view when disconnected, or selected channel
//!   details, join/leave voice controls, create/delete channel actions, and
//!   participant list when connected.
//!
//! All network calls run off the GTK main thread via `std::thread` and send
//! immutable [`SessionSnapshot`] updates back over `std::sync::mpsc`, polled on
//! the main context with `glib::timeout_add_local`.

use std::cell::RefCell;
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

use adw::prelude::*;
use gtk4 as gtk;
use gtk4::glib;
use libadwaita as adw;
use mumbo_core::mcp::VoiceConnectionState;
use mumbo_core::{CreateChannelRequest, JoinTokenRequest};

use crate::api::{should_clear_last_event_id, DecodedSseEvent, MumboApiClient, StdSseTransport};
use crate::hotkey::{PttReleaseReason, PttSource};
use crate::state::{
    MumboSessionState, ServerBookmark, SessionError, SessionSnapshot, ToastMessage, ToastSeverity,
};
use crate::voice::{default_voice_transport, ReconnectPolicy};

#[derive(Debug)]
struct UiUpdate {
    snapshot: SessionSnapshot,
    toast: Option<ToastMessage>,
}

#[derive(Clone)]
struct Widgets {
    toast_overlay: adw::ToastOverlay,
    sidebar_title: adw::WindowTitle,
    content_title: adw::WindowTitle,
    channel_list: gtk::ListBox,
    content_stack: gtk::Stack,
    server_url_entry: gtk::Entry,
    identity_entry: gtk::Entry,
    channel_name_label: gtk::Label,
    channel_meta_label: gtk::Label,
    channel_badges_box: gtk::Box,
    participants_list: gtk::ListBox,
    new_channel_entry: gtk::Entry,
    join_button: gtk::Button,
    leave_button: gtk::Button,
    delete_button: gtk::Button,
    mute_button: gtk::ToggleButton,
    deafen_button: gtk::ToggleButton,
    audio_bar: gtk::Box,
    disconnect_button: gtk::Button,
    refresh_button: gtk::Button,
}

type SseStopSlot = Arc<Mutex<Option<(u64, Arc<AtomicBool>)>>>;

struct UiContext {
    session: Arc<Mutex<MumboSessionState>>,
    tx: mpsc::Sender<UiUpdate>,
    widgets: Widgets,
    latest_snapshot: RefCell<SessionSnapshot>,
    syncing_audio: RefCell<bool>,
    sse_stop: SseStopSlot,
    #[cfg(debug_assertions)]
    _mcp_bridge: RefCell<Option<mumbo_core::mcp_http::McpHttpBridgeHandle>>,
}

/// Builds and presents the primary Mumbo GTK4 / libadwaita window.
pub fn build_main_window(app: &adw::Application) {
    let initial_session = MumboSessionState::new(default_voice_transport());
    let initial_snapshot = initial_session.snapshot();
    let default_bookmark = initial_session
        .bookmarks()
        .first()
        .cloned()
        .unwrap_or_else(ServerBookmark::default_local);
    let session = Arc::new(Mutex::new(initial_session));
    let (tx, rx) = mpsc::channel::<UiUpdate>();

    #[cfg(debug_assertions)]
    let mcp_bridge = spawn_debug_mcp_bridge();

    // Sidebar widgets.
    let sidebar_title = adw::WindowTitle::new("Mumbo", "Disconnected");
    let sidebar_header = adw::HeaderBar::new();
    sidebar_header.set_title_widget(Some(&sidebar_title));

    let refresh_button = gtk::Button::from_icon_name("view-refresh-symbolic");
    refresh_button.set_tooltip_text(Some("Refresh channels"));
    refresh_button.set_sensitive(false);
    sidebar_header.pack_end(&refresh_button);

    let disconnect_button = gtk::Button::from_icon_name("network-offline-symbolic");
    disconnect_button.set_tooltip_text(Some("Disconnect from server"));
    disconnect_button.set_sensitive(false);
    sidebar_header.pack_start(&disconnect_button);

    let search_entry = gtk::SearchEntry::new();
    search_entry.set_placeholder_text(Some("Filter channels…"));
    search_entry.set_margin_start(12);
    search_entry.set_margin_end(12);
    search_entry.set_margin_top(6);
    search_entry.set_margin_bottom(6);

    let channel_list = gtk::ListBox::new();
    channel_list.set_selection_mode(gtk::SelectionMode::Single);
    channel_list.add_css_class("navigation-sidebar");

    let channel_scroll = gtk::ScrolledWindow::new();
    channel_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
    channel_scroll.set_vexpand(true);
    channel_scroll.set_child(Some(&channel_list));

    let sidebar_body = gtk::Box::new(gtk::Orientation::Vertical, 0);
    sidebar_body.append(&search_entry);
    sidebar_body.append(&channel_scroll);

    // Bottom audio controls.
    let mute_button = gtk::ToggleButton::with_label("Mute");
    mute_button.set_hexpand(true);
    let deafen_button = gtk::ToggleButton::with_label("Deafen");
    deafen_button.set_hexpand(true);

    let audio_bar = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    audio_bar.set_margin_start(12);
    audio_bar.set_margin_end(12);
    audio_bar.set_margin_top(8);
    audio_bar.set_margin_bottom(8);
    audio_bar.append(&mute_button);
    audio_bar.append(&deafen_button);

    let sidebar_toolbar = adw::ToolbarView::new();
    sidebar_toolbar.add_top_bar(&sidebar_header);
    sidebar_toolbar.set_content(Some(&sidebar_body));
    sidebar_toolbar.add_bottom_bar(&audio_bar);

    let sidebar_page = adw::NavigationPage::builder()
        .title("Channels")
        .child(&sidebar_toolbar)
        .build();

    // Content header.
    let content_title = adw::WindowTitle::new("Mumbo", "Welcome");
    let content_header = adw::HeaderBar::new();
    content_header.set_title_widget(Some(&content_title));

    // Welcome / connect view (shown when disconnected).
    let server_url_entry = gtk::Entry::new();
    server_url_entry.set_placeholder_text(Some("http://127.0.0.1:8080"));
    server_url_entry.set_text(&default_bookmark.base_url);

    let identity_entry = gtk::Entry::new();
    identity_entry.set_placeholder_text(Some("Identity (e.g. alice)"));
    identity_entry.set_text(&default_bookmark.identity);

    let connect_button = gtk::Button::with_label("Connect");
    connect_button.add_css_class("suggested-action");
    connect_button.set_halign(gtk::Align::Center);

    let connect_form = gtk::Box::new(gtk::Orientation::Vertical, 12);
    connect_form.set_halign(gtk::Align::Center);
    connect_form.set_width_request(340);
    connect_form.append(&server_url_entry);
    connect_form.append(&identity_entry);
    connect_form.append(&connect_button);

    let welcome_page = adw::StatusPage::builder()
        .icon_name("audio-headphones-symbolic")
        .title("Mumbo Voice")
        .description(
            "Connect to a mumbo-server control plane to browse channels and join voice rooms.",
        )
        .child(&connect_form)
        .build();

    // Connected channel detail view.
    let channel_name_label = gtk::Label::new(Some("Select a channel"));
    channel_name_label.add_css_class("title-2");
    channel_name_label.set_xalign(0.0);

    let channel_meta_label = gtk::Label::new(Some(""));
    channel_meta_label.add_css_class("dim-label");
    channel_meta_label.set_xalign(0.0);
    channel_meta_label.set_wrap(true);

    let channel_badges_box = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    channel_badges_box.set_halign(gtk::Align::Start);
    channel_badges_box.set_visible(false);

    let join_button = gtk::Button::with_label("Join Voice");
    join_button.add_css_class("suggested-action");
    let leave_button = gtk::Button::with_label("Leave Voice");
    leave_button.set_sensitive(false);
    let delete_button = gtk::Button::with_label("Delete Channel");
    delete_button.add_css_class("destructive-action");

    let channel_actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    channel_actions.append(&join_button);
    channel_actions.append(&leave_button);
    channel_actions.append(&delete_button);

    let new_channel_entry = gtk::Entry::new();
    new_channel_entry.set_placeholder_text(Some("New child channel name"));
    new_channel_entry.set_hexpand(true);
    let create_button = gtk::Button::with_label("Create");

    let create_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    create_row.append(&new_channel_entry);
    create_row.append(&create_button);

    let participants_heading = gtk::Label::new(Some("Participants"));
    participants_heading.add_css_class("heading");
    participants_heading.set_xalign(0.0);

    let participants_list = gtk::ListBox::new();
    participants_list.set_selection_mode(gtk::SelectionMode::None);
    participants_list.add_css_class("boxed-list");

    let detail_box = gtk::Box::new(gtk::Orientation::Vertical, 16);
    detail_box.set_margin_start(24);
    detail_box.set_margin_end(24);
    detail_box.set_margin_top(24);
    detail_box.set_margin_bottom(24);
    detail_box.append(&channel_name_label);
    detail_box.append(&channel_meta_label);
    detail_box.append(&channel_badges_box);
    detail_box.append(&channel_actions);
    detail_box.append(&create_row);
    detail_box.append(&participants_heading);
    detail_box.append(&participants_list);

    let detail_scroll = gtk::ScrolledWindow::new();
    detail_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
    detail_scroll.set_vexpand(true);
    detail_scroll.set_child(Some(&detail_box));

    let content_stack = gtk::Stack::new();
    content_stack.add_named(&welcome_page, Some("welcome"));
    content_stack.add_named(&detail_scroll, Some("detail"));
    content_stack.set_visible_child_name("welcome");

    let content_toolbar = adw::ToolbarView::new();
    content_toolbar.add_top_bar(&content_header);
    content_toolbar.set_content(Some(&content_stack));

    let content_page = adw::NavigationPage::builder()
        .title("Channel")
        .child(&content_toolbar)
        .build();

    let split_view = adw::NavigationSplitView::builder()
        .sidebar(&sidebar_page)
        .content(&content_page)
        .min_sidebar_width(240.0)
        .max_sidebar_width(360.0)
        .build();

    let toast_overlay = adw::ToastOverlay::new();
    toast_overlay.set_child(Some(&split_view));

    let widgets = Widgets {
        toast_overlay: toast_overlay.clone(),
        sidebar_title,
        content_title,
        channel_list,
        content_stack,
        server_url_entry,
        identity_entry,
        channel_name_label,
        channel_meta_label,
        channel_badges_box,
        participants_list,
        new_channel_entry,
        join_button,
        leave_button,
        delete_button,
        mute_button,
        deafen_button,
        audio_bar,
        disconnect_button,
        refresh_button,
    };

    let ctx = Rc::new(UiContext {
        session,
        tx,
        widgets,
        latest_snapshot: RefCell::new(initial_snapshot),
        syncing_audio: RefCell::new(false),
        sse_stop: Arc::new(Mutex::new(None)),
        #[cfg(debug_assertions)]
        _mcp_bridge: RefCell::new(mcp_bridge),
    });

    wire_signals(&ctx, &connect_button, &create_button, &search_entry);

    // Probe Wayland GlobalShortcuts portal / X11 fallback off the UI thread so startup never blocks.
    spawn_background_task(&ctx, move |session, tx| {
        let backend = crate::hotkey::probe_current_ptt_backend();
        let snapshot = match session.lock() {
            Ok(mut guard) => {
                guard.set_ptt_backend(backend);
                guard.snapshot()
            }
            Err(_) => return,
        };
        let _ = tx.send(UiUpdate {
            snapshot,
            toast: None,
        });
    });

    // Poll background updates and async voice backend snapshots onto the GTK main thread.
    let ctx_poll = Rc::clone(&ctx);
    glib::timeout_add_local(Duration::from_millis(50), move || {
        while let Ok(update) = rx.try_recv() {
            apply_update(&ctx_poll, update);
        }
        let maybe_voice_snapshot = if let Ok(mut guard) = ctx_poll.session.try_lock() {
            let _ = guard.check_ptt_failsafe();
            if guard.is_connected() {
                guard.sync_voice_state();
                let next = guard.snapshot();
                let prev = ctx_poll.latest_snapshot.borrow();
                if next.voice_state != prev.voice_state
                    || next.active_channel_id != prev.active_channel_id
                    || next.local_participants != prev.local_participants
                    || next.is_transmitting != prev.is_transmitting
                    || next.ptt_backend != prev.ptt_backend
                {
                    Some(next)
                } else {
                    None
                }
            } else {
                None
            }
        } else {
            None
        };
        if let Some(snapshot) = maybe_voice_snapshot {
            apply_snapshot(&ctx_poll, snapshot);
        }
        glib::ControlFlow::Continue
    });

    let window = adw::ApplicationWindow::builder()
        .application(app)
        .title("Mumbo")
        .default_width(1024)
        .default_height(680)
        .content(&toast_overlay)
        .build();

    wire_ptt_window_events(&window, &ctx);
    window.present();
}

fn wire_ptt_window_events(window: &adw::ApplicationWindow, ctx: &Rc<UiContext>) {
    let key_controller = gtk::EventControllerKey::new();

    let ctx_press = Rc::clone(ctx);
    key_controller.connect_key_pressed(move |_, keyval, _, mods| {
        let Some(name) = keyval.name() else {
            return glib::Propagation::Proceed;
        };
        let ctrl = mods.contains(gtk::gdk::ModifierType::CONTROL_MASK);
        let shift = mods.contains(gtk::gdk::ModifierType::SHIFT_MASK);
        let alt = mods.contains(gtk::gdk::ModifierType::ALT_MASK);
        let super_key = mods.contains(gtk::gdk::ModifierType::SUPER_MASK);
        let snapshot = if let Ok(mut state) = ctx_press.session.lock() {
            if state
                .ptt_hotkey()
                .matches_press(name.as_str(), ctrl, shift, alt, super_key)
            {
                let _ = state.handle_ptt_key_event(PttSource::WindowFocus, true);
                Some(state.snapshot())
            } else {
                None
            }
        } else {
            None
        };
        if let Some(snap) = snapshot {
            apply_snapshot(&ctx_press, snap);
        }
        glib::Propagation::Proceed
    });

    let ctx_release = Rc::clone(ctx);
    key_controller.connect_key_released(move |_, keyval, _, _| {
        let Some(name) = keyval.name() else {
            return;
        };
        let snapshot = if let Ok(mut state) = ctx_release.session.lock() {
            if state.ptt_hotkey().matches_release(name.as_str()) {
                let _ = state.handle_ptt_key_event(PttSource::WindowFocus, false);
                Some(state.snapshot())
            } else {
                None
            }
        } else {
            None
        };
        if let Some(snap) = snapshot {
            apply_snapshot(&ctx_release, snap);
        }
    });

    window.add_controller(key_controller);

    // Force PTT release on focus loss when operating in WindowFocusFallback mode.
    let ctx_focus = Rc::clone(ctx);
    window.connect_is_active_notify(move |win| {
        if win.is_active() {
            return;
        }
        let snapshot = if let Ok(mut state) = ctx_focus.session.lock() {
            let _ = state.handle_window_focus_lost();
            Some(state.snapshot())
        } else {
            None
        };
        if let Some(snap) = snapshot {
            apply_snapshot(&ctx_focus, snap);
        }
    });

    // Always release PTT cleanly during window teardown.
    let ctx_close = Rc::clone(ctx);
    window.connect_close_request(move |_| {
        if let Ok(mut state) = ctx_close.session.lock() {
            let _ = state.force_release_ptt(PttReleaseReason::Teardown);
        }
        glib::Propagation::Proceed
    });
}

fn wire_signals(
    ctx: &Rc<UiContext>,
    connect_button: &gtk::Button,
    create_button: &gtk::Button,
    search_entry: &gtk::SearchEntry,
) {
    // Connect button: run HTTP requests completely outside the session mutex.
    let ctx_c = Rc::clone(ctx);
    connect_button.connect_clicked(move |_| {
        let base_url = ctx_c.widgets.server_url_entry.text().to_string();
        let identity = ctx_c.widgets.identity_entry.text().trim().to_string();
        let display_name = if identity.is_empty() {
            "linux-user".to_string()
        } else {
            identity.clone()
        };
        let bookmark = ServerBookmark {
            id: "active".to_string(),
            name: base_url.clone(),
            base_url,
            identity: display_name.clone(),
            display_name,
        };
        let sse_slot = Arc::clone(&ctx_c.sse_stop);
        spawn_background_task(&ctx_c, move |session, tx| {
            let mut connected_sse: Option<(MumboApiClient, u64)> = None;
            let result = (|| -> Result<(), SessionError> {
                let client = MumboApiClient::new(&bookmark.base_url)?;
                let start = Instant::now();
                let _ = client.health()?;
                let elapsed_ms = start.elapsed().as_millis() as u64;
                let info = client.server_info()?;
                let (channels, capabilities) = client.list_channels_with_capabilities()?;
                let presence = client.list_presence().unwrap_or_default();

                let mut guard = match session.lock() {
                    Ok(g) => g,
                    Err(_) => return Ok(()),
                };
                guard.apply_connected(
                    client.clone(),
                    bookmark,
                    info,
                    channels,
                    presence,
                    elapsed_ms,
                )?;
                guard.set_channel_capabilities(capabilities);
                connected_sse = Some((client, guard.connection_epoch()));
                Ok(())
            })();
            send_result(&session, &tx, result);
            if let Some((client, epoch)) = connected_sse {
                start_sse_loop(session, tx, sse_slot, client, epoch);
            }
        });
    });

    // Disconnect button.
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.disconnect_button.connect_clicked(move |_| {
        stop_active_sse(&ctx_c.sse_stop);
        spawn_session_task(&ctx_c, |state| state.disconnect());
    });

    // Refresh button: fetch channels & presence outside the session mutex.
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.refresh_button.connect_clicked(move |_| {
        spawn_background_task(&ctx_c, move |session, tx| {
            let (client, epoch) = match session.lock() {
                Ok(g) => match g.api_client() {
                    Some(c) => (c, g.connection_epoch()),
                    None => {
                        drop(g);
                        send_result(&session, &tx, Err(SessionError::NotConnected));
                        return;
                    }
                },
                Err(_) => return,
            };
            let result = (|| -> Result<(), SessionError> {
                let (channels, capabilities) = client.list_channels_with_capabilities()?;
                let presence = client.list_presence().ok();
                let mut guard = match session.lock() {
                    Ok(g) => g,
                    Err(_) => return Ok(()),
                };
                if guard.connection_epoch() != epoch {
                    return Ok(());
                }
                guard.apply_refreshed_channels(channels);
                guard.set_channel_capabilities(capabilities);
                if let Some(p) = presence {
                    guard.apply_refreshed_presence(p);
                }
                Ok(())
            })();
            send_result(&session, &tx, result);
        });
    });

    // Search filter.
    let ctx_c = Rc::clone(ctx);
    search_entry.connect_search_changed(move |entry| {
        let query = entry.text().to_string();
        if let Ok(mut state) = ctx_c.session.lock() {
            state.set_search_query(query);
            let snapshot = state.snapshot();
            drop(state);
            apply_snapshot(&ctx_c, snapshot);
        }
    });

    // Channel selection.
    let ctx_c = Rc::clone(ctx);
    ctx.widgets
        .channel_list
        .connect_row_activated(move |_, row| {
            let channel_id = row.widget_name().to_string();
            if channel_id.is_empty() {
                return;
            }
            if let Ok(mut state) = ctx_c.session.lock() {
                state.set_selected_channel_id(Some(channel_id));
                let snapshot = state.snapshot();
                drop(state);
                apply_snapshot(&ctx_c, snapshot);
            }
        });

    // Join voice button: mint LiveKit token outside the session mutex.
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.join_button.connect_clicked(move |_| {
        let selected = ctx_c.latest_snapshot.borrow().selected_channel_id.clone();
        if let Some(channel_id) = selected {
            spawn_background_task(&ctx_c, move |session, tx| {
                let (client, bookmark, epoch) = match session.lock() {
                    Ok(g) => match (g.api_client(), g.active_bookmark().cloned()) {
                        (Some(c), Some(b)) => (c, b, g.connection_epoch()),
                        _ => {
                            drop(g);
                            send_result(&session, &tx, Err(SessionError::NotConnected));
                            return;
                        }
                    },
                    Err(_) => return,
                };
                let display_name = if bookmark.display_name.trim().is_empty() {
                    bookmark.identity.clone()
                } else {
                    bookmark.display_name.clone()
                };
                let result = (|| -> Result<(), SessionError> {
                    let token = client.request_join_token(
                        &channel_id,
                        &JoinTokenRequest {
                            identity: bookmark.identity,
                            display_name,
                            metadata: String::new(),
                            password: None,
                            passphrase: None,
                        },
                    )?;
                    let mut guard = match session.lock() {
                        Ok(g) => g,
                        Err(_) => return Ok(()),
                    };
                    if guard.connection_epoch() != epoch {
                        return Ok(());
                    }
                    guard.apply_join_token(&channel_id, &token)
                })();
                send_result(&session, &tx, result);
            });
        }
    });

    // Leave voice button.
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.leave_button.connect_clicked(move |_| {
        spawn_session_task(&ctx_c, |state| state.leave_channel());
    });

    // Create child channel button: run HTTP calls outside the session mutex.
    let ctx_c = Rc::clone(ctx);
    create_button.connect_clicked(move |_| {
        let name = ctx_c.widgets.new_channel_entry.text().trim().to_string();
        if name.is_empty() {
            return;
        }
        let parent_id = {
            let snap = ctx_c.latest_snapshot.borrow();
            snap.selected_channel_id
                .clone()
                .or_else(|| snap.server_info.as_ref().map(|s| s.root_channel_id.clone()))
                .unwrap_or_else(|| "root".to_string())
        };
        ctx_c.widgets.new_channel_entry.set_text("");
        spawn_background_task(&ctx_c, move |session, tx| {
            let (client, epoch) = match session.lock() {
                Ok(g) => match g.api_client() {
                    Some(c) => (c, g.connection_epoch()),
                    None => {
                        drop(g);
                        send_result(&session, &tx, Err(SessionError::NotConnected));
                        return;
                    }
                },
                Err(_) => return,
            };
            let result = (|| -> Result<(), SessionError> {
                let created = client.create_channel(&CreateChannelRequest {
                    parent_id,
                    name,
                    description: String::new(),
                    position: 0,
                    max_users: 0,
                    temporary: false,
                    password: None,
                    allow_screen_share: false,
                    allow_video: false,
                    e2ee_enabled: false,
                    e2ee_mode: "none".to_string(),
                })?;
                let (channels, capabilities) = client.list_channels_with_capabilities()?;
                let mut guard = match session.lock() {
                    Ok(g) => g,
                    Err(_) => return Ok(()),
                };
                if guard.connection_epoch() != epoch {
                    return Ok(());
                }
                guard.apply_created_channel(created, channels);
                guard.set_channel_capabilities(capabilities);
                Ok(())
            })();
            send_result(&session, &tx, result);
        });
    });

    // Delete channel button: run HTTP calls outside the session mutex.
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.delete_button.connect_clicked(move |_| {
        let selected = ctx_c.latest_snapshot.borrow().selected_channel_id.clone();
        if let Some(channel_id) = selected {
            spawn_background_task(&ctx_c, move |session, tx| {
                let (client, epoch) = match session.lock() {
                    Ok(g) => match g.api_client() {
                        Some(c) => (c, g.connection_epoch()),
                        None => {
                            drop(g);
                            send_result(&session, &tx, Err(SessionError::NotConnected));
                            return;
                        }
                    },
                    Err(_) => return,
                };
                let result = (|| -> Result<(), SessionError> {
                    client.delete_channel(&channel_id)?;
                    let (channels, capabilities) = client.list_channels_with_capabilities()?;
                    let mut guard = match session.lock() {
                        Ok(g) => g,
                        Err(_) => return Ok(()),
                    };
                    if guard.connection_epoch() != epoch {
                        return Ok(());
                    }
                    guard.set_channel_capabilities(capabilities);
                    guard.apply_deleted_channel(&channel_id, channels)
                })();
                send_result(&session, &tx, result);
            });
        }
    });

    // Mute toggle.
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.mute_button.connect_toggled(move |_| {
        if *ctx_c.syncing_audio.borrow() {
            return;
        }
        spawn_session_task(&ctx_c, |state| {
            let _ = state.toggle_mute()?;
            Ok(())
        });
    });

    // Deafen toggle.
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.deafen_button.connect_toggled(move |_| {
        if *ctx_c.syncing_audio.borrow() {
            return;
        }
        spawn_session_task(&ctx_c, |state| {
            let _ = state.toggle_deafen()?;
            Ok(())
        });
    });
}

fn spawn_background_task<F>(ctx: &Rc<UiContext>, op: F)
where
    F: FnOnce(Arc<Mutex<MumboSessionState>>, mpsc::Sender<UiUpdate>) + Send + 'static,
{
    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    std::thread::spawn(move || op(session, tx));
}

fn spawn_session_task<F>(ctx: &Rc<UiContext>, op: F)
where
    F: FnOnce(&mut MumboSessionState) -> Result<(), SessionError> + Send + 'static,
{
    spawn_background_task(ctx, move |session, tx| {
        let result = match session.lock() {
            Ok(mut guard) => op(&mut guard),
            Err(_) => return,
        };
        send_result(&session, &tx, result);
    });
}

fn send_result(
    session: &Arc<Mutex<MumboSessionState>>,
    tx: &mpsc::Sender<UiUpdate>,
    result: Result<(), SessionError>,
) {
    let (snapshot, toast) = match session.lock() {
        Ok(mut guard) => {
            let snap = guard.snapshot();
            let toast = match result {
                Ok(()) => guard.take_latest_toast(),
                Err(err) => Some(ToastMessage {
                    title: "Error".to_string(),
                    message: err.to_string(),
                    severity: ToastSeverity::Error,
                }),
            };
            (snap, toast)
        }
        Err(_) => return,
    };
    let _ = tx.send(UiUpdate { snapshot, toast });
}

fn apply_update(ctx: &UiContext, update: UiUpdate) {
    apply_snapshot(ctx, update.snapshot);
    if let Some(toast) = update.toast {
        let text = if toast.message.is_empty() {
            toast.title
        } else {
            format!("{}: {}", toast.title, toast.message)
        };
        let widget = adw::Toast::builder().title(&text).use_markup(false).build();
        ctx.widgets.toast_overlay.add_toast(widget);
    }
}

fn apply_snapshot(ctx: &UiContext, snapshot: SessionSnapshot) {
    *ctx.latest_snapshot.borrow_mut() = snapshot.clone();

    ctx.widgets
        .disconnect_button
        .set_sensitive(snapshot.is_connected);
    ctx.widgets
        .refresh_button
        .set_sensitive(snapshot.is_connected);

    // Update header subtitle.
    let subtitle = if let Some(info) = &snapshot.server_info {
        match snapshot.latency_ms {
            Some(ms) => format!("{} ({ms} ms)", info.name),
            None => info.name.clone(),
        }
    } else {
        "Disconnected".to_string()
    };
    ctx.widgets.sidebar_title.set_subtitle(&subtitle);

    // Rebuild channel tree rows.
    ctx.widgets.channel_list.remove_all();
    for entry in &snapshot.flat_channels {
        let is_active = snapshot.active_channel_id.as_deref() == Some(entry.channel.id.as_str());
        let row = adw::ActionRow::builder()
            .title(&entry.channel.name)
            .subtitle(&entry.channel.room_name)
            .use_markup(false)
            .activatable(true)
            .build();
        row.set_widget_name(&entry.channel.id);
        let indent = (entry.depth.min(8) as i32) * 16;
        row.set_margin_start(indent);

        let icon = gtk::Image::from_icon_name(if is_active {
            "audio-speakers-symbolic"
        } else {
            "folder-symbolic"
        });
        row.add_prefix(&icon);
        for badge in snapshot.channel_badges(&entry.channel.id) {
            let badge_label = gtk::Label::new(Some(&badge.label));
            badge_label.add_css_class("caption");
            badge_label.add_css_class(badge.css_class);
            badge_label.set_valign(gtk::Align::Center);
            row.add_suffix(&badge_label);
        }
        ctx.widgets.channel_list.append(&row);
        if snapshot.selected_channel_id.as_deref() == Some(entry.channel.id.as_str()) {
            ctx.widgets.channel_list.select_row(Some(&row));
        }
    }

    // Update audio toggle buttons without re-entering handlers.
    *ctx.syncing_audio.borrow_mut() = true;
    ctx.widgets.mute_button.set_active(snapshot.is_muted);
    ctx.widgets.deafen_button.set_active(snapshot.is_deafened);
    ctx.widgets.audio_bar.set_tooltip_text(Some(&format!(
        "PTT: {} ({})",
        snapshot.ptt_hotkey.display_label(),
        snapshot.ptt_backend.label()
    )));
    *ctx.syncing_audio.borrow_mut() = false;

    if !snapshot.is_connected {
        ctx.widgets.content_title.set_title("Mumbo");
        ctx.widgets.content_title.set_subtitle("Welcome");
        ctx.widgets.content_stack.set_visible_child_name("welcome");
        return;
    }

    ctx.widgets.content_stack.set_visible_child_name("detail");

    let selected = snapshot.selected_channel_id.as_deref().and_then(|id| {
        snapshot
            .flat_channels
            .iter()
            .find(|e| e.channel.id == id)
            .map(|e| &e.channel)
    });

    if let Some(channel) = selected {
        let is_root = snapshot
            .server_info
            .as_ref()
            .is_some_and(|s| s.root_channel_id == channel.id);
        ctx.widgets.content_title.set_title(&channel.name);
        ctx.widgets.content_title.set_subtitle(&channel.room_name);
        ctx.widgets.channel_name_label.set_text(&channel.name);
        let meta = if channel.description.is_empty() {
            format!("ID: {} · Room: {}", channel.id, channel.room_name)
        } else {
            format!(
                "{} · ID: {} · Room: {}",
                channel.description, channel.id, channel.room_name
            )
        };
        ctx.widgets.channel_meta_label.set_text(&meta);
        while let Some(child) = ctx.widgets.channel_badges_box.first_child() {
            ctx.widgets.channel_badges_box.remove(&child);
        }
        let badges = snapshot.channel_badges(&channel.id);
        for badge in &badges {
            let badge_label = gtk::Label::new(Some(&badge.label));
            badge_label.add_css_class("caption");
            badge_label.add_css_class(badge.css_class);
            ctx.widgets.channel_badges_box.append(&badge_label);
        }
        ctx.widgets
            .channel_badges_box
            .set_visible(!badges.is_empty());
        ctx.widgets.join_button.set_sensitive(true);
        ctx.widgets.delete_button.set_sensitive(!is_root);
    } else {
        ctx.widgets.content_title.set_title("Channel");
        ctx.widgets.content_title.set_subtitle("");
        ctx.widgets.channel_name_label.set_text("Select a channel");
        ctx.widgets.channel_meta_label.set_text("");
        while let Some(child) = ctx.widgets.channel_badges_box.first_child() {
            ctx.widgets.channel_badges_box.remove(&child);
        }
        ctx.widgets.channel_badges_box.set_visible(false);
        ctx.widgets.join_button.set_sensitive(false);
        ctx.widgets.delete_button.set_sensitive(false);
    }

    let in_voice = matches!(snapshot.voice_state, VoiceConnectionState::Connected { .. });
    ctx.widgets.leave_button.set_sensitive(in_voice);

    // Rebuild participants list combining server presence and local voice transport participants.
    ctx.widgets.participants_list.remove_all();
    let selected_id = snapshot.selected_channel_id.as_deref();
    let mut shown = 0usize;

    for p in &snapshot.presence {
        if selected_id.is_some() && Some(p.channel_id.as_str()) != selected_id {
            continue;
        }
        let status = if p.is_muted { "Muted" } else { "Active" };
        let row = adw::ActionRow::builder()
            .title(&p.display_name)
            .subtitle(status)
            .use_markup(false)
            .build();
        ctx.widgets.participants_list.append(&row);
        shown += 1;
    }

    if selected_id == snapshot.active_channel_id.as_deref() && selected_id.is_some() {
        for p in &snapshot.local_participants {
            if snapshot.presence.iter().any(|r| r.identity == p.identity) {
                continue;
            }
            let status = if p.is_deafened {
                "Deafened (Local)"
            } else if p.is_muted {
                "Muted (Local)"
            } else if p.is_speaking {
                "Speaking (Local)"
            } else {
                "Connected (Local)"
            };
            let row = adw::ActionRow::builder()
                .title(&p.display_name)
                .subtitle(status)
                .use_markup(false)
                .build();
            ctx.widgets.participants_list.append(&row);
            shown += 1;
        }
    }

    if shown == 0 {
        let row = adw::ActionRow::builder()
            .title("No active participants")
            .use_markup(false)
            .build();
        ctx.widgets.participants_list.append(&row);
    }
}

fn stop_active_sse(slot: &SseStopSlot) {
    if let Ok(mut guard) = slot.lock() {
        if let Some((_, flag)) = guard.take() {
            flag.store(true, Ordering::Release);
        }
    }
}

fn start_sse_loop(
    session: Arc<Mutex<MumboSessionState>>,
    tx: mpsc::Sender<UiUpdate>,
    slot: SseStopSlot,
    client: MumboApiClient,
    epoch: u64,
) {
    if !epoch_is_current(&session, epoch) {
        return;
    }
    let stop = Arc::new(AtomicBool::new(false));
    if let Ok(mut guard) = slot.lock() {
        if let Some((prev_epoch, _)) = guard.as_ref() {
            if *prev_epoch > epoch {
                return;
            }
        }
        if let Some((_, prev)) = guard.replace((epoch, Arc::clone(&stop))) {
            prev.store(true, Ordering::Release);
        }
    }

    std::thread::spawn(move || {
        let transport = StdSseTransport::new(Duration::from_secs(5), Duration::from_secs(35));
        let policy = ReconnectPolicy::default();
        let mut last_event_id: Option<String> = None;
        let mut attempt: u32 = 0;

        while !stop.load(Ordering::Acquire) {
            if !epoch_is_current(&session, epoch) {
                break;
            }
            match client.open_events_stream_with(&transport, last_event_id.as_deref()) {
                Ok(mut reader) => {
                    attempt = 0;
                    loop {
                        if stop.load(Ordering::Acquire) || !epoch_is_current(&session, epoch) {
                            return;
                        }
                        match reader.next_event() {
                            Ok(Some(event)) => {
                                if matches!(event, DecodedSseEvent::Lag { .. }) {
                                    fallback_poll_sync(&session, &tx, &client, epoch);
                                } else {
                                    apply_sse_event_and_emit(&session, &tx, epoch, &event);
                                }
                            }
                            Ok(None) | Err(_) => {
                                last_event_id = reader.last_event_id().map(str::to_string);
                                break;
                            }
                        }
                    }
                }
                Err(err) => {
                    if should_clear_last_event_id(&err) {
                        last_event_id = None;
                    }
                }
            }

            if stop.load(Ordering::Acquire) || !epoch_is_current(&session, epoch) {
                break;
            }
            // Fall back to REST polling while disconnected before reconnecting SSE.
            fallback_poll_sync(&session, &tx, &client, epoch);

            let delay = policy
                .delay_for_attempt(attempt, 0.0)
                .unwrap_or(policy.max_delay);
            attempt = attempt.saturating_add(1).min(policy.max_attempts);
            let deadline = Instant::now() + delay;
            while Instant::now() < deadline {
                if stop.load(Ordering::Acquire) || !epoch_is_current(&session, epoch) {
                    return;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
        }
    });
}

fn epoch_is_current(session: &Arc<Mutex<MumboSessionState>>, epoch: u64) -> bool {
    session
        .lock()
        .map(|g| g.is_connected() && g.connection_epoch() == epoch)
        .unwrap_or(false)
}

fn apply_sse_event_and_emit(
    session: &Arc<Mutex<MumboSessionState>>,
    tx: &mpsc::Sender<UiUpdate>,
    epoch: u64,
    event: &DecodedSseEvent,
) {
    let snapshot = match session.lock() {
        Ok(mut guard) => {
            if !guard.is_connected() || guard.connection_epoch() != epoch {
                return;
            }
            if !guard.apply_sse_event(event) {
                return;
            }
            guard.snapshot()
        }
        Err(_) => return,
    };
    let _ = tx.send(UiUpdate {
        snapshot,
        toast: None,
    });
}

fn fallback_poll_sync(
    session: &Arc<Mutex<MumboSessionState>>,
    tx: &mpsc::Sender<UiUpdate>,
    client: &MumboApiClient,
    epoch: u64,
) {
    let Ok((channels, capabilities)) = client.list_channels_with_capabilities() else {
        return;
    };
    let presence = client.list_presence().ok();
    let snapshot = match session.lock() {
        Ok(mut guard) => {
            if !guard.is_connected() || guard.connection_epoch() != epoch {
                return;
            }
            guard.apply_refreshed_channels(channels);
            guard.set_channel_capabilities(capabilities);
            if let Some(p) = presence {
                guard.apply_refreshed_presence(p);
            }
            guard.snapshot()
        }
        Err(_) => return,
    };
    let _ = tx.send(UiUpdate {
        snapshot,
        toast: None,
    });
}

#[cfg(debug_assertions)]
fn spawn_debug_mcp_bridge() -> Option<mumbo_core::mcp_http::McpHttpBridgeHandle> {
    let bind_addr =
        std::env::var("MUMBO_CLIENT_MCP_ADDR").unwrap_or_else(|_| "127.0.0.1:8082".to_string());
    let server = Arc::new(Mutex::new(mumbo_core::mcp::ClientMcpServer::new("linux")));
    match mumbo_core::mcp_http::spawn_loopback_http_bridge(&bind_addr, server) {
        Ok(handle) => {
            eprintln!(
                "mumbo-linux: MCP debug bridge listening on http://{}/mcp",
                handle.addr()
            );
            Some(handle)
        }
        Err(err) => {
            eprintln!("mumbo-linux: MCP debug bridge disabled ({bind_addr}): {err}");
            None
        }
    }
}
