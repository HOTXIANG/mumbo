//! Native GTK4/libadwaita About & Software Update UI (`#766`).
//!
//! Faithfully replicates the Apple-first benchmark documented in
//! `docs/ui-reference/in-app-updates/README.md` (`#763`) per
//! `docs/UI_DESIGN_RULES.md`:
//! - Embedded inside `PreferencesTab::About` (`adw::PreferencesPage`) with the
//!   exact control ordering from the reference spec.
//! - Modal `adw::Window` Update Dialog (`460–480 px` wide, libadwaita 1.4 safe)
//!   with header icon, monospaced version transition, channel capsule badge,
//!   bounded scrollable release notes, active-call orange deferral banner,
//!   progress bar, and graceful package-manager / Flatpak / read-only fallback.
//! - Strict Liquid Glass compliance: zero `GskGLShader`, zero
//!   `gsk::GLShaderNode`, zero `wgpu`, zero per-row shaders in scrolling
//!   release notes.
//! - Bilingual EN / ZH-Hans copy keyed on [`ReaderLocale`].

use std::cell::{Cell, RefCell};
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::mpsc;
use std::time::Duration;

use adw::prelude::*;
use gtk4 as gtk;
use gtk4::{gio, glib};
use libadwaita as adw;

use crate::diagnostics::{
    clear_default_crash_breadcrumb, default_diagnostic_export_path,
    export_redacted_diagnostic_bundle, load_default_redacted_crash_breadcrumb,
    write_redacted_diagnostic_bundle, DiagnosticBundleInput, StartupCrashGuardSnapshot,
    DIAGNOSTIC_BUNDLE_FILE_NAME,
};
use crate::read_receipts::ReaderLocale;
use crate::updater::{
    apply_portable_swap, check_for_updates, copy_verified_archive_to_downloads,
    current_client_version, detect_install_environment, extract_and_validate_tarball,
    format_bytes_human, format_last_checked, format_version_transition, is_manifest_mandatory,
    mandatory_update_notice, mumbo_core_version, now_epoch_secs, plan_portable_swap,
    redacted_update_state_summary, resolve_downloads_dir, sanitize_error_message,
    should_auto_check, spawn_detached_relaunch, stage_and_verify_artifact, updates_staging_root,
    validate_https_url_strict, validated_release_notes_url, CurlHttpTransport, DownloadCancelToken,
    InstallEnvironment, UpdateArtifact, UpdateChannel, UpdateCheckOutcome, UpdateError,
    UpdateManifest, UpdateSettings, UpdateUiState, DEFAULT_AUTO_CHECK_INTERVAL_SECS,
    DEFAULT_REPOSITORY_URL,
};

/// Apple-aligned Light/Dark CSS tokens derived from
/// `docs/ui-reference/in-app-updates/README.md`.
///
/// Zero `GskGLShader` / `wgpu` / per-row scrolling shaders.
pub const UPDATE_VIEW_CSS: &str = r#"
.mumbo-update-channel-badge {
    border-radius: 999px;
    padding: 3px 8px;
    font-size: 11px;
    font-weight: 600;
}
.mumbo-update-channel-badge.stable {
    background-color: rgba(0, 122, 255, 0.14);
    border: 1px solid rgba(0, 122, 255, 0.28);
    color: #007aff;
}
.mumbo-dark .mumbo-update-channel-badge.stable {
    background-color: rgba(10, 132, 255, 0.20);
    border: 1px solid rgba(10, 132, 255, 0.36);
    color: #4da3ff;
}
.mumbo-update-channel-badge.preview {
    background-color: rgba(255, 149, 0, 0.14);
    border: 1px solid rgba(255, 149, 0, 0.28);
    color: #c96a00;
}
.mumbo-dark .mumbo-update-channel-badge.preview {
    background-color: rgba(255, 159, 10, 0.20);
    border: 1px solid rgba(255, 159, 10, 0.36);
    color: #ffb340;
}
.mumbo-update-version-pill {
    border-radius: 999px;
    padding: 3px 10px;
    font-family: monospace;
    font-size: 12px;
    font-weight: 600;
    background-color: rgba(0, 0, 0, 0.05);
    border: 1px solid rgba(0, 0, 0, 0.10);
}
.mumbo-dark .mumbo-update-version-pill {
    background-color: rgba(255, 255, 255, 0.09);
    border: 1px solid rgba(255, 255, 255, 0.16);
}
.mumbo-update-notes-card {
    border-radius: 12px;
    background-color: rgba(0, 0, 0, 0.035);
    border: 1px solid rgba(0, 0, 0, 0.08);
}
.mumbo-dark .mumbo-update-notes-card {
    background-color: rgba(255, 255, 255, 0.06);
    border: 1px solid rgba(255, 255, 255, 0.12);
}
.mumbo-update-notes-view {
    background-color: transparent;
}
.mumbo-update-deferral-banner {
    border-radius: 10px;
    padding: 10px 12px;
    background-color: rgba(255, 149, 0, 0.12);
    border: 1px solid rgba(255, 149, 0, 0.32);
}
.mumbo-dark .mumbo-update-deferral-banner {
    background-color: rgba(255, 159, 10, 0.16);
    border: 1px solid rgba(255, 159, 10, 0.42);
}
.mumbo-update-fallback-box {
    border-radius: 10px;
    padding: 10px 12px;
    background-color: rgba(0, 122, 255, 0.08);
    border: 1px solid rgba(0, 122, 255, 0.22);
}
.mumbo-dark .mumbo-update-fallback-box {
    background-color: rgba(10, 132, 255, 0.14);
    border: 1px solid rgba(10, 132, 255, 0.32);
}
.mumbo-update-status-ok {
    color: #248a3d;
}
.mumbo-dark .mumbo-update-status-ok {
    color: #30d158;
}
.mumbo-update-status-accent {
    color: #007aff;
}
.mumbo-dark .mumbo-update-status-accent {
    color: #4da3ff;
}
.mumbo-update-status-error {
    color: #d70015;
}
.mumbo-dark .mumbo-update-status-error {
    color: #ff6961;
}
.mumbo-update-status-muted {
    opacity: 0.72;
}
.mumbo-update-version-subtitle {
    font-family: monospace;
    font-size: 12px;
    opacity: 0.75;
}
.mumbo-update-inline-error {
    color: #d70015;
    font-size: 12px;
}
.mumbo-dark .mumbo-update-inline-error {
    color: #ff6961;
}
.mumbo-update-required-badge {
    border-radius: 999px;
    padding: 2px 7px;
    font-size: 11px;
    font-weight: 700;
    background-color: rgba(215, 0, 21, 0.14);
    border: 1px solid rgba(215, 0, 21, 0.30);
    color: #d70015;
}
.mumbo-dark .mumbo-update-required-badge {
    background-color: rgba(255, 69, 58, 0.22);
    border: 1px solid rgba(255, 69, 58, 0.42);
    color: #ff6961;
}
.mumbo-update-mandatory-banner {
    border-radius: 10px;
    padding: 10px 12px;
    background-color: rgba(215, 0, 21, 0.10);
    border: 1px solid rgba(215, 0, 21, 0.36);
}
.mumbo-dark .mumbo-update-mandatory-banner {
    background-color: rgba(255, 69, 58, 0.18);
    border: 1px solid rgba(255, 69, 58, 0.46);
}
.mumbo-mandatory-workspace-banner {
    padding: 9px 14px;
    background-color: rgba(215, 0, 21, 0.10);
    border-bottom: 1px solid rgba(215, 0, 21, 0.32);
}
.mumbo-dark .mumbo-mandatory-workspace-banner {
    background-color: rgba(255, 69, 58, 0.18);
    border-bottom: 1px solid rgba(255, 69, 58, 0.42);
}
.mumbo-safe-mode-badge {
    border-radius: 999px;
    padding: 3px 8px;
    font-size: 11px;
    font-weight: 600;
    background-color: rgba(255, 149, 0, 0.14);
    border: 1px solid rgba(255, 149, 0, 0.32);
    color: #c96a00;
}
.mumbo-dark .mumbo-safe-mode-badge {
    background-color: rgba(255, 159, 10, 0.20);
    border: 1px solid rgba(255, 159, 10, 0.42);
    color: #ffb340;
}
.mumbo-safe-mode-reason-card {
    border-radius: 12px;
    padding: 12px;
    background-color: rgba(255, 149, 0, 0.09);
    border: 1px solid rgba(255, 149, 0, 0.30);
}
.mumbo-dark .mumbo-safe-mode-reason-card {
    background-color: rgba(255, 159, 10, 0.14);
    border: 1px solid rgba(255, 159, 10, 0.38);
}
.mumbo-safe-mode-safe-banner {
    border-radius: 10px;
    padding: 10px 12px;
    background-color: rgba(36, 138, 61, 0.09);
    border: 1px solid rgba(36, 138, 61, 0.28);
}
.mumbo-dark .mumbo-safe-mode-safe-banner {
    background-color: rgba(48, 209, 88, 0.14);
    border: 1px solid rgba(48, 209, 88, 0.36);
}
.mumbo-safe-mode-crash-card {
    border-radius: 12px;
    padding: 12px;
    background-color: rgba(0, 0, 0, 0.035);
    border: 1px solid rgba(0, 0, 0, 0.08);
}
.mumbo-dark .mumbo-safe-mode-crash-card {
    background-color: rgba(255, 255, 255, 0.06);
    border: 1px solid rgba(255, 255, 255, 0.12);
}
.mumbo-safe-mode-mono {
    font-family: monospace;
    font-size: 12px;
}
"#;

/// Returns the localized title of the Preferences About tab.
pub fn about_page_title(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::ZhHans => "关于与更新",
        ReaderLocale::En => "About",
    }
}

/// Returns the localized overflow menu label opening the About & Updates tab.
pub fn about_menu_label(locale: ReaderLocale) -> &'static str {
    match locale {
        ReaderLocale::ZhHans => "关于 Mumbo 与更新…",
        ReaderLocale::En => "About Mumbo & Updates…",
    }
}

enum UpdateWorkerEvent {
    CheckFinished {
        manual: bool,
        checked_at: u64,
        result: Result<CheckSummary, UpdateError>,
    },
    DownloadProgress {
        received: u64,
        total: Option<u64>,
    },
    Verifying,
    DownloadFinished {
        manifest: UpdateManifest,
        result: Result<DownloadOutcome, UpdateError>,
    },
}

enum CheckSummary {
    UpToDate,
    UpdateAvailable {
        manifest: UpdateManifest,
        artifact: Option<UpdateArtifact>,
        is_mandatory: bool,
    },
    NoArtifact {
        manifest: UpdateManifest,
    },
    ChannelMismatch {
        manifest_channel: UpdateChannel,
    },
}

enum DownloadOutcome {
    ReadyToInstall {
        archive_path: PathBuf,
        payload_dir: PathBuf,
    },
    SavedToDownloads {
        archive_path: PathBuf,
        downloads_dir: PathBuf,
    },
}

#[derive(Clone)]
struct AboutUiHandles {
    status_label: gtk::Label,
    last_checked_label: gtk::Label,
    check_button: gtk::Button,
    check_spinner: gtk::Spinner,
    view_update_button: gtk::Button,
    auto_check_row: adw::SwitchRow,
    channel_row: adw::ComboRow,
    skipped_row: adw::ActionRow,
    skipped_value_label: gtk::Label,
    syncing_controls: Rc<Cell<bool>>,
}

#[derive(Clone)]
struct DialogUiHandles {
    window: adw::Window,
    subtitle_label: gtk::Label,
    required_badge: gtk::Label,
    badge_label: gtk::Label,
    notes_view: gtk::TextView,
    notes_card: gtk::Box,
    mandatory_banner: gtk::Box,
    mandatory_label: gtk::Label,
    deferral_banner: gtk::Box,
    deferral_label: gtk::Label,
    fallback_box: gtk::Box,
    fallback_label: gtk::Label,
    status_label: gtk::Label,
    progress_bar: gtk::ProgressBar,
    skip_button: gtk::Button,
    secondary_button: gtk::Button,
    primary_button: gtk::Button,
    extra_button: gtk::Button,
}

#[derive(Clone)]
struct MandatoryBannerHandles {
    container: gtk::Box,
    label: gtk::Label,
}

type SessionSnapshotProvider = Rc<dyn Fn() -> Option<serde_json::Value>>;
type DiagnosticsToastCallback = Rc<dyn Fn(&str, bool)>;

/// Shared GTK main-thread controller managing Linux update settings, state,
/// background check/download workers, periodic `4 h` OTA checks, the About tab
/// handles, the persistent mandatory update banner, diagnostic bundle exports,
/// and the modal Update Dialog.
pub struct UpdaterController {
    locale: ReaderLocale,
    install_env: InstallEnvironment,
    settings: RefCell<UpdateSettings>,
    state: RefCell<UpdateUiState>,
    voice_active: Cell<bool>,
    is_dark: Cell<bool>,
    safe_mode_active: Cell<bool>,
    crash_loop_count: Cell<u32>,
    cancel_token: RefCell<Option<DownloadCancelToken>>,
    initial_check_timer: RefCell<Option<glib::SourceId>>,
    periodic_timer: RefCell<Option<glib::SourceId>>,
    about_handles: RefCell<Option<AboutUiHandles>>,
    dialog_handles: RefCell<Option<DialogUiHandles>>,
    mandatory_banner: RefCell<Option<MandatoryBannerHandles>>,
    parent_window: RefCell<Option<glib::WeakRef<gtk::Window>>>,
    on_quit_for_update: RefCell<Option<Rc<dyn Fn()>>>,
    session_snapshot_provider: RefCell<Option<SessionSnapshotProvider>>,
    on_diagnostics_toast: RefCell<Option<DiagnosticsToastCallback>>,
}

impl UpdaterController {
    /// Creates a new controller loading persisted XDG update settings.
    pub fn new(locale: ReaderLocale) -> Rc<Self> {
        let settings = UpdateSettings::load_default();
        let install_env = detect_install_environment();
        Rc::new(Self {
            locale,
            install_env,
            settings: RefCell::new(settings),
            state: RefCell::new(UpdateUiState::Idle),
            voice_active: Cell::new(false),
            is_dark: Cell::new(false),
            safe_mode_active: Cell::new(false),
            crash_loop_count: Cell::new(0),
            cancel_token: RefCell::new(None),
            initial_check_timer: RefCell::new(None),
            periodic_timer: RefCell::new(None),
            about_handles: RefCell::new(None),
            dialog_handles: RefCell::new(None),
            mandatory_banner: RefCell::new(None),
            parent_window: RefCell::new(None),
            on_quit_for_update: RefCell::new(None),
            session_snapshot_provider: RefCell::new(None),
            on_diagnostics_toast: RefCell::new(None),
        })
    }

    /// Sets the default parent window used for transient update/export dialogs.
    pub fn set_parent_window(&self, window: &gtk::Window) {
        *self.parent_window.borrow_mut() = Some(window.downgrade());
    }

    /// Records Safe Mode and crash-loop metadata included in diagnostic exports.
    pub fn set_crash_context(&self, safe_mode_active: bool, crash_loop_count: u32) {
        self.safe_mode_active.set(safe_mode_active);
        self.crash_loop_count.set(crash_loop_count);
    }

    /// Registers a provider returning sanitized MCP-aligned session metadata.
    pub fn set_session_snapshot_provider<F: Fn() -> Option<serde_json::Value> + 'static>(
        &self,
        provider: F,
    ) {
        *self.session_snapshot_provider.borrow_mut() = Some(Rc::new(provider));
    }

    /// Registers a callback invoked after diagnostic export completes or fails.
    pub fn set_diagnostics_toast_callback<F: Fn(&str, bool) + 'static>(&self, cb: F) {
        *self.on_diagnostics_toast.borrow_mut() = Some(Rc::new(cb));
    }

    fn emit_diagnostics_toast(&self, message: &str, is_error: bool) {
        if let Some(cb) = self.on_diagnostics_toast.borrow().clone() {
            cb(message, is_error);
        }
    }

    /// Builds a fresh double-redacted diagnostic bundle reading live crash state.
    pub fn build_diagnostics_bundle(&self) -> crate::diagnostics::RedactedDiagnosticBundle {
        let version = current_client_version();
        let settings = self.settings.borrow().clone();
        let state_summary = redacted_update_state_summary(&self.state.borrow(), version);
        let session_snapshot = self
            .session_snapshot_provider
            .borrow()
            .clone()
            .and_then(|provider| provider());
        export_redacted_diagnostic_bundle(DiagnosticBundleInput {
            app_version: version.to_string(),
            exported_at_epoch_secs: now_epoch_secs(),
            safe_mode_active: self.safe_mode_active.get(),
            crash_loop_count: self.crash_loop_count.get(),
            update_channel: settings.channel,
            last_update_check_epoch_secs: settings.last_checked_epoch_secs,
            update_state_summary: state_summary,
            crash_breadcrumb: load_default_redacted_crash_breadcrumb(),
            session_snapshot,
            entries: Vec::new(),
        })
    }

    /// Starts deferred startup and repeating `4 h` automatic OTA staleness checks.
    pub fn start_periodic_checks(self: &Rc<Self>) {
        self.stop_periodic_checks();

        let ctrl_init = Rc::downgrade(self);
        let init_id = glib::timeout_add_local_once(Duration::from_secs(2), move || {
            if let Some(ctrl) = ctrl_init.upgrade() {
                ctrl.initial_check_timer.borrow_mut().take();
                ctrl.check_for_updates_if_stale();
            }
        });
        *self.initial_check_timer.borrow_mut() = Some(init_id);

        let ctrl_repeat = Rc::downgrade(self);
        let repeat_id = glib::timeout_add_local(
            Duration::from_secs(DEFAULT_AUTO_CHECK_INTERVAL_SECS),
            move || {
                let Some(ctrl) = ctrl_repeat.upgrade() else {
                    return glib::ControlFlow::Break;
                };
                ctrl.check_for_updates_if_stale();
                glib::ControlFlow::Continue
            },
        );
        *self.periodic_timer.borrow_mut() = Some(repeat_id);
    }

    /// Stops any scheduled startup or repeating periodic OTA checks.
    pub fn stop_periodic_checks(&self) {
        if let Some(id) = self.initial_check_timer.borrow_mut().take() {
            id.remove();
        }
        if let Some(id) = self.periodic_timer.borrow_mut().take() {
            id.remove();
        }
    }

    /// Runs an automatic non-disruptive OTA check only when enabled, stale
    /// (`>= 4 h` or never checked), and no check/download/install is in flight.
    pub fn check_for_updates_if_stale(self: &Rc<Self>) {
        let should_run = should_auto_check(
            &self.settings.borrow(),
            now_epoch_secs(),
            DEFAULT_AUTO_CHECK_INTERVAL_SECS,
        );
        if should_run {
            self.start_check(false);
        }
    }

    /// Builds the persistent flat red workspace banner shown whenever a
    /// mandatory (`min_supported_version`) update is active.
    pub fn build_mandatory_banner(self: &Rc<Self>) -> gtk::Box {
        let is_zh = matches!(self.locale, ReaderLocale::ZhHans);
        let container = gtk::Box::new(gtk::Orientation::Horizontal, 10);
        container.add_css_class("mumbo-mandatory-workspace-banner");
        container.set_visible(false);

        let icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
        icon.set_valign(gtk::Align::Center);
        icon.add_css_class("mumbo-update-status-error");

        let label = gtk::Label::new(None);
        label.set_xalign(0.0);
        label.set_wrap(true);
        label.set_hexpand(true);
        label.set_use_markup(false);

        let view_btn = gtk::Button::with_label(if is_zh {
            "查看更新…"
        } else {
            "View Update…"
        });
        view_btn.add_css_class("destructive-action");
        view_btn.set_valign(gtk::Align::Center);
        let ctrl_btn = Rc::downgrade(self);
        view_btn.connect_clicked(move |_| {
            if let Some(ctrl) = ctrl_btn.upgrade() {
                ctrl.present_update_dialog();
            }
        });

        container.append(&icon);
        container.append(&label);
        container.append(&view_btn);

        let handles = MandatoryBannerHandles {
            container: container.clone(),
            label,
        };
        *self.mandatory_banner.borrow_mut() = Some(handles.clone());
        self.refresh_mandatory_banner(&handles);
        container
    }

    /// Registers a callback invoked after portable swap + detached relaunch
    /// succeeds so the app shell can exit cleanly.
    pub fn set_quit_callback<F: Fn() + 'static>(&self, cb: F) {
        *self.on_quit_for_update.borrow_mut() = Some(Rc::new(cb));
    }

    /// Updates dark/light theme parity on any open Update Dialog.
    pub fn sync_appearance_dark(&self, dark: bool) {
        self.is_dark.set(dark);
        if let Some(dh) = self.dialog_handles.borrow().clone() {
            apply_dark_class(&dh.window, dark);
        }
    }

    /// Updates whether a voice call is currently active, refreshing the
    /// active-call deferral banner without interrupting the user.
    pub fn sync_voice_active(self: &Rc<Self>, active: bool) {
        let changed = self.voice_active.replace(active) != active;
        if !changed {
            return;
        }
        {
            let mut st = self.state.borrow_mut();
            if let UpdateUiState::ReadyToInstall {
                deferred_for_voice_call,
                ..
            } = &mut *st
            {
                *deferred_for_voice_call = active;
            }
        }
        self.refresh_all_ui();
    }

    /// Attaches the `About` `adw::PreferencesPage` matching
    /// `docs/ui-reference/in-app-updates/README.md` §3.
    pub fn build_about_page(
        self: &Rc<Self>,
        prefs_window: &adw::PreferencesWindow,
        dark: bool,
    ) -> adw::PreferencesPage {
        self.is_dark.set(dark);
        *self.parent_window.borrow_mut() =
            Some(prefs_window.upcast_ref::<gtk::Window>().downgrade());

        let locale = self.locale;
        let is_zh = matches!(locale, ReaderLocale::ZhHans);
        let settings_snapshot = self.settings.borrow().clone();

        let page = adw::PreferencesPage::builder()
            .name("about")
            .title(about_page_title(locale))
            .icon_name("help-about-symbolic")
            .build();

        // Group 1: App identity, version pill, license & repository link.
        let identity_group = adw::PreferencesGroup::builder()
            .title(if is_zh { "关于 Mumbo" } else { "About Mumbo" })
            .build();

        let app_row = adw::ActionRow::builder()
            .title("Mumbo")
            .subtitle(if is_zh {
                "低延迟原生语音与实时协作客户端"
            } else {
                "Low-latency native voice and real-time collaboration client"
            })
            .build();
        app_row.set_use_markup(false);

        let icon = gtk::Image::from_icon_name("audio-headphones-symbolic");
        icon.set_pixel_size(36);
        app_row.add_prefix(&icon);

        let version_pill = gtk::Label::new(Some(&format!(
            "v{} · core {}",
            current_client_version(),
            mumbo_core_version()
        )));
        version_pill.add_css_class("mumbo-update-version-pill");
        version_pill.set_valign(gtk::Align::Center);
        version_pill.set_selectable(true);
        app_row.add_suffix(&version_pill);
        identity_group.add(&app_row);

        let license_row = adw::ActionRow::builder()
            .title(if is_zh { "开源协议" } else { "License" })
            .subtitle("Apache-2.0")
            .build();
        license_row.set_use_markup(false);
        let repo_btn = gtk::Button::with_label(if is_zh {
            "打开 GitHub 仓库"
        } else {
            "Open Repository"
        });
        repo_btn.set_valign(gtk::Align::Center);
        let locale_repo = locale;
        let win_weak_repo = prefs_window.downgrade();
        repo_btn.connect_clicked(move |_| {
            if let Err(err) = open_validated_https_url(DEFAULT_REPOSITORY_URL) {
                if let Some(w) = win_weak_repo.upgrade() {
                    show_simple_error_dialog(
                        w.upcast_ref::<adw::Window>(),
                        locale_repo,
                        &err.to_string(),
                    );
                }
            }
        });
        license_row.add_suffix(&repo_btn);
        identity_group.add(&license_row);

        if !self.install_env.mode.supports_in_app_replace() {
            let install_row = adw::ActionRow::builder()
                .title(if is_zh {
                    "安装方式"
                } else {
                    "Installation Mode"
                })
                .subtitle(
                    self.install_env
                        .mode
                        .fallback_hint(locale, self.install_env.flatpak_id.as_deref()),
                )
                .build();
            install_row.set_use_markup(false);
            install_row.set_subtitle_lines(0);
            let mode_badge = gtk::Label::new(Some(self.install_env.mode.label(locale)));
            mode_badge.add_css_class("mumbo-update-channel-badge");
            mode_badge.add_css_class("preview");
            mode_badge.set_valign(gtk::Align::Center);
            install_row.add_suffix(&mode_badge);
            identity_group.add(&install_row);
        }

        page.add(&identity_group);

        // Group 2: Updates section — exact order from docs/ui-reference/in-app-updates/README.md §3.
        let updates_group = adw::PreferencesGroup::builder()
            .title(if is_zh { "软件更新" } else { "Updates" })
            .build();

        // 1. Status row
        let status_row = adw::ActionRow::builder()
            .title(if is_zh { "状态" } else { "Status" })
            .build();
        status_row.set_use_markup(false);
        let status_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
        status_box.set_valign(gtk::Align::Center);
        status_box.set_halign(gtk::Align::End);
        let status_label = gtk::Label::new(None);
        status_label.set_halign(gtk::Align::End);
        status_label.set_use_markup(false);
        let last_checked_label = gtk::Label::new(None);
        last_checked_label.set_halign(gtk::Align::End);
        last_checked_label.add_css_class("mumbo-update-status-muted");
        last_checked_label.set_use_markup(false);
        status_box.append(&status_label);
        status_box.append(&last_checked_label);
        status_row.add_suffix(&status_box);
        updates_group.add(&status_row);

        // 2. Primary Action row
        let actions_row = adw::ActionRow::builder()
            .title(if is_zh {
                "检查更新"
            } else {
                "Software Update"
            })
            .build();
        actions_row.set_use_markup(false);
        let actions_box = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        actions_box.set_valign(gtk::Align::Center);

        let view_update_button = gtk::Button::with_label(if is_zh {
            "查看更新…"
        } else {
            "View Update…"
        });
        view_update_button.set_visible(false);

        let check_spinner = gtk::Spinner::new();
        check_spinner.set_visible(false);

        let check_button = gtk::Button::with_label(if is_zh {
            "检查更新…"
        } else {
            "Check for Updates…"
        });
        check_button.add_css_class("suggested-action");

        actions_box.append(&view_update_button);
        actions_box.append(&check_spinner);
        actions_box.append(&check_button);
        actions_row.add_suffix(&actions_box);
        updates_group.add(&actions_row);

        // 3. Automatically check for updates
        let auto_check_row = adw::SwitchRow::builder()
            .title(if is_zh {
                "自动检查更新"
            } else {
                "Automatically check for updates"
            })
            .active(settings_snapshot.auto_check)
            .build();
        updates_group.add(&auto_check_row);

        // 4. Update Channel (Stable / Preview)
        let channel_row = adw::ComboRow::builder()
            .title(if is_zh {
                "更新通道"
            } else {
                "Update Channel"
            })
            .subtitle(if is_zh {
                "稳定版为正式发布；预览版为滚动预发布"
            } else {
                "Stable tracks releases; Preview tracks rolling prereleases"
            })
            .build();
        let channel_model = if is_zh {
            gtk::StringList::new(&["稳定版 (Stable)", "预览版 (Preview)"])
        } else {
            gtk::StringList::new(&["Stable", "Preview"])
        };
        channel_row.set_model(Some(&channel_model));
        channel_row.set_selected(match settings_snapshot.channel {
            UpdateChannel::Stable => 0,
            UpdateChannel::Preview => 1,
        });
        updates_group.add(&channel_row);

        // 5. Custom Manifest or Mirror URL (Optional HTTPS)
        let mirror_row = adw::ActionRow::builder()
            .title(if is_zh {
                "自定义清单或镜像 URL（可选 HTTPS）"
            } else {
                "Custom Manifest or Mirror URL (Optional HTTPS)"
            })
            .build();
        mirror_row.set_use_markup(false);

        let mirror_outer = gtk::Box::new(gtk::Orientation::Vertical, 4);
        mirror_outer.set_valign(gtk::Align::Center);
        mirror_outer.set_hexpand(true);

        let mirror_controls = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        let mirror_entry = gtk::Entry::new();
        mirror_entry.set_hexpand(true);
        mirror_entry
            .set_placeholder_text(Some("https://mirror.example.invalid/update-manifest.json"));
        if let Some(url) = &settings_snapshot.custom_mirror_url {
            mirror_entry.set_text(url);
        }
        let mirror_apply_button = gtk::Button::with_label(if is_zh { "应用" } else { "Apply" });
        let mirror_reset_button = gtk::Button::with_label(if is_zh { "重置" } else { "Reset" });
        mirror_reset_button.set_visible(settings_snapshot.custom_mirror_url.is_some());

        mirror_controls.append(&mirror_entry);
        mirror_controls.append(&mirror_apply_button);
        mirror_controls.append(&mirror_reset_button);

        let mirror_error_label = gtk::Label::new(None);
        mirror_error_label.set_xalign(0.0);
        mirror_error_label.set_wrap(true);
        mirror_error_label.set_use_markup(false);
        mirror_error_label.add_css_class("mumbo-update-inline-error");
        mirror_error_label.set_visible(false);

        mirror_outer.append(&mirror_controls);
        mirror_outer.append(&mirror_error_label);
        mirror_row.add_suffix(&mirror_outer);
        updates_group.add(&mirror_row);

        // 6. Skipped version (conditional)
        let skipped_row = adw::ActionRow::builder()
            .title(if is_zh {
                "已跳过的版本"
            } else {
                "Skipped version"
            })
            .build();
        skipped_row.set_use_markup(false);
        let skipped_box = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        skipped_box.set_valign(gtk::Align::Center);
        let skipped_value_label = gtk::Label::new(None);
        skipped_value_label.add_css_class("mumbo-update-version-subtitle");
        let clear_skip_btn = gtk::Button::with_label(if is_zh { "清除" } else { "Clear" });
        skipped_box.append(&skipped_value_label);
        skipped_box.append(&clear_skip_btn);
        skipped_row.add_suffix(&skipped_box);
        updates_group.add(&skipped_row);

        page.add(&updates_group);

        // Group 3: 1-click double-redacted diagnostic bundle export.
        let diagnostics_group = adw::PreferencesGroup::builder()
            .title(if is_zh { "诊断" } else { "Diagnostics" })
            .build();

        let export_row = adw::ActionRow::builder()
            .title(if is_zh {
                "Mumbo 脱敏诊断包"
            } else {
                "Mumbo Redacted Diagnostics"
            })
            .subtitle(if is_zh {
                "导出双重脱敏诊断包，包含版本、安全模式状态、更新状态、可选崩溃摘要和近期日志。密钥、令牌、查询参数、私信正文与对端 ID 均已移除。"
            } else {
                "Export a double-redacted diagnostic bundle containing version, safe-mode state, update status, optional crash summary, and recent logs. Secrets, tokens, query strings, DM bodies, and peer IDs are removed."
            })
            .build();
        export_row.set_use_markup(false);
        export_row.set_subtitle_lines(0);

        let export_btn = gtk::Button::with_label(if is_zh {
            "导出脱敏诊断包…"
        } else {
            "Export Redacted Diagnostics…"
        });
        export_btn.set_valign(gtk::Align::Center);
        let ctrl_export = Rc::clone(self);
        let win_weak_export = prefs_window.downgrade();
        export_btn.connect_clicked(move |_| {
            if let Some(win) = win_weak_export.upgrade() {
                present_export_diagnostics_dialog(
                    win.upcast_ref::<gtk::Window>(),
                    &ctrl_export,
                    None,
                );
            }
        });
        export_row.add_suffix(&export_btn);
        diagnostics_group.add(&export_row);

        page.add(&diagnostics_group);

        let syncing_controls = Rc::new(Cell::new(false));
        let handles = AboutUiHandles {
            status_label,
            last_checked_label,
            check_button: check_button.clone(),
            check_spinner,
            view_update_button: view_update_button.clone(),
            auto_check_row: auto_check_row.clone(),
            channel_row: channel_row.clone(),
            skipped_row,
            skipped_value_label,
            syncing_controls: Rc::clone(&syncing_controls),
        };
        *self.about_handles.borrow_mut() = Some(handles);

        // Wire signals (never hold RefCell borrows across callbacks).
        let ctrl_check = Rc::clone(self);
        check_button.connect_clicked(move |_| {
            ctrl_check.start_check(true);
        });

        let ctrl_view = Rc::clone(self);
        view_update_button.connect_clicked(move |_| {
            ctrl_view.present_update_dialog();
        });

        let ctrl_auto = Rc::clone(self);
        let sync_auto = Rc::clone(&syncing_controls);
        auto_check_row.connect_active_notify(move |row| {
            if sync_auto.get() {
                return;
            }
            let enabled = row.is_active();
            let updated = {
                let mut s = ctrl_auto.settings.borrow_mut();
                s.auto_check = enabled;
                s.clone()
            };
            let _ = updated.save_default();
        });

        let ctrl_chan = Rc::clone(self);
        let sync_chan = Rc::clone(&syncing_controls);
        channel_row.connect_selected_notify(move |row| {
            if sync_chan.get() {
                return;
            }
            let next_channel = if row.selected() == 1 {
                UpdateChannel::Preview
            } else {
                UpdateChannel::Stable
            };
            let updated = {
                let mut s = ctrl_chan.settings.borrow_mut();
                s.channel = next_channel;
                s.clone()
            };
            let _ = updated.save_default();
            ctrl_chan.refresh_all_ui();
        });

        let apply_mirror: Rc<dyn Fn()> = {
            let ctrl = Rc::clone(self);
            let entry = mirror_entry.clone();
            let err_lbl = mirror_error_label.clone();
            let reset_btn = mirror_reset_button.clone();
            let loc = locale;
            Rc::new(move || {
                let raw = entry.text().trim().to_string();
                if raw.is_empty() {
                    let updated = {
                        let mut s = ctrl.settings.borrow_mut();
                        s.custom_mirror_url = None;
                        s.clone()
                    };
                    let _ = updated.save_default();
                    err_lbl.set_visible(false);
                    reset_btn.set_visible(false);
                    return;
                }
                match validate_https_url_strict(&raw) {
                    Ok(valid_url) => {
                        let updated = {
                            let mut s = ctrl.settings.borrow_mut();
                            s.custom_mirror_url = Some(valid_url);
                            s.clone()
                        };
                        if let Err(err) = updated.save_default() {
                            err_lbl.set_text(&err.to_string());
                            err_lbl.set_visible(true);
                        } else {
                            err_lbl.set_visible(false);
                            reset_btn.set_visible(true);
                        }
                    }
                    Err(_) => {
                        err_lbl.set_text(match loc {
                            ReaderLocale::ZhHans => {
                                "请输入有效的 https:// URL（不含用户名/密码或空格）。"
                            }
                            ReaderLocale::En => {
                                "Enter a valid https:// URL without embedded credentials or whitespace."
                            }
                        });
                        err_lbl.set_visible(true);
                    }
                }
            })
        };

        let apply_mirror_btn = Rc::clone(&apply_mirror);
        mirror_apply_button.connect_clicked(move |_| {
            apply_mirror_btn();
        });
        let apply_mirror_enter = Rc::clone(&apply_mirror);
        mirror_entry.connect_activate(move |_| {
            apply_mirror_enter();
        });

        let ctrl_reset = Rc::clone(self);
        let entry_reset = mirror_entry;
        let err_reset = mirror_error_label;
        let reset_btn_clone = mirror_reset_button.clone();
        mirror_reset_button.connect_clicked(move |_| {
            let updated = {
                let mut s = ctrl_reset.settings.borrow_mut();
                s.custom_mirror_url = None;
                s.clone()
            };
            let _ = updated.save_default();
            entry_reset.set_text("");
            err_reset.set_visible(false);
            reset_btn_clone.set_visible(false);
        });

        let ctrl_skip = Rc::clone(self);
        clear_skip_btn.connect_clicked(move |_| {
            let updated = {
                let mut s = ctrl_skip.settings.borrow_mut();
                s.skipped_version = None;
                s.clone()
            };
            let _ = updated.save_default();
            ctrl_skip.refresh_all_ui();
        });

        self.refresh_all_ui();
        page
    }

    /// Releases references to the About page widgets when Preferences closes.
    pub fn detach_about_page(&self) {
        *self.about_handles.borrow_mut() = None;
    }

    /// Starts a background update check using the system `curl` HTTPS transport.
    pub fn start_check(self: &Rc<Self>, manual: bool) {
        if matches!(
            *self.state.borrow(),
            UpdateUiState::Checking
                | UpdateUiState::Downloading { .. }
                | UpdateUiState::Verifying { .. }
                | UpdateUiState::Installing { .. }
        ) {
            return;
        }
        let settings = self.settings.borrow().clone();
        *self.state.borrow_mut() = UpdateUiState::Checking;
        self.refresh_all_ui();

        let (tx, rx) = mpsc::channel::<UpdateWorkerEvent>();
        std::thread::spawn(move || {
            let transport = CurlHttpTransport::default();
            let checked_at = now_epoch_secs();
            let result = check_for_updates(&transport, &settings, current_client_version(), manual)
                .map(|report| match report.evaluation.outcome {
                    UpdateCheckOutcome::UpdateAvailable | UpdateCheckOutcome::BelowMinSupported => {
                        if report.skipped_by_user {
                            CheckSummary::UpToDate
                        } else {
                            CheckSummary::UpdateAvailable {
                                manifest: report.manifest,
                                artifact: report.evaluation.selected_artifact,
                                is_mandatory: report.is_mandatory,
                            }
                        }
                    }
                    UpdateCheckOutcome::UpToDate => CheckSummary::UpToDate,
                    UpdateCheckOutcome::NoArtifactForTarget => CheckSummary::NoArtifact {
                        manifest: report.manifest,
                    },
                    UpdateCheckOutcome::ChannelMismatch => CheckSummary::ChannelMismatch {
                        manifest_channel: report.manifest.channel,
                    },
                });
            let _ = tx.send(UpdateWorkerEvent::CheckFinished {
                manual,
                checked_at,
                result,
            });
        });

        let ctrl = Rc::clone(self);
        glib::timeout_add_local(Duration::from_millis(50), move || match rx.try_recv() {
            Ok(UpdateWorkerEvent::CheckFinished {
                manual,
                checked_at,
                result,
            }) => {
                ctrl.handle_check_finished(manual, checked_at, result);
                glib::ControlFlow::Break
            }
            Ok(_) => glib::ControlFlow::Continue,
            Err(mpsc::TryRecvError::Empty) => glib::ControlFlow::Continue,
            Err(mpsc::TryRecvError::Disconnected) => glib::ControlFlow::Break,
        });
    }

    fn handle_check_finished(
        self: &Rc<Self>,
        manual: bool,
        checked_at: u64,
        result: Result<CheckSummary, UpdateError>,
    ) {
        {
            let mut s = self.settings.borrow_mut();
            s.last_checked_epoch_secs = Some(checked_at);
            let _ = s.save_default();
        }
        let mut open_dialog = false;
        match result {
            Ok(CheckSummary::UpToDate) => {
                *self.state.borrow_mut() = UpdateUiState::UpToDate {
                    current_version: current_client_version().to_string(),
                    checked_at_epoch_secs: Some(checked_at),
                };
            }
            Ok(CheckSummary::UpdateAvailable {
                manifest,
                artifact,
                is_mandatory,
            }) => {
                *self.state.borrow_mut() = UpdateUiState::UpdateAvailable {
                    manifest,
                    artifact,
                    is_mandatory,
                    install_mode: self.install_env.mode.clone(),
                };
                open_dialog = manual || is_mandatory;
            }
            Ok(CheckSummary::NoArtifact { manifest }) => {
                *self.state.borrow_mut() = UpdateUiState::Failed {
                    message: match self.locale {
                        ReaderLocale::ZhHans => {
                            format!(
                                "版本 {} 未提供适用于当前架构的 Linux 更新包。",
                                manifest.version
                            )
                        }
                        ReaderLocale::En => {
                            format!(
                                "Version {} does not include a Linux package for this architecture.",
                                manifest.version
                            )
                        }
                    },
                    recoverable_manifest: Some(manifest),
                };
                open_dialog = manual;
            }
            Ok(CheckSummary::ChannelMismatch { manifest_channel }) => {
                *self.state.borrow_mut() = UpdateUiState::Failed {
                    message: match self.locale {
                        ReaderLocale::ZhHans => {
                            format!(
                                "清单通道（{}）与当前所选通道不匹配。",
                                manifest_channel.as_str()
                            )
                        }
                        ReaderLocale::En => {
                            format!(
                                "Manifest channel ({}) does not match the selected channel.",
                                manifest_channel.as_str()
                            )
                        }
                    },
                    recoverable_manifest: None,
                };
                open_dialog = manual;
            }
            Err(err) => {
                *self.state.borrow_mut() = UpdateUiState::Failed {
                    message: sanitize_error_message(&err.to_string()),
                    recoverable_manifest: None,
                };
                open_dialog = manual;
            }
        }
        self.refresh_all_ui();
        if open_dialog {
            self.present_update_dialog();
        }
    }

    /// Downloads, SHA-256 verifies, and either extracts (portable) or saves to
    /// Downloads (Flatpak / Snap / AppImage / read-only system).
    fn start_download(self: &Rc<Self>, manifest: UpdateManifest, artifact: UpdateArtifact) {
        let cancel_token = DownloadCancelToken::new();
        *self.cancel_token.borrow_mut() = Some(cancel_token.clone());
        *self.state.borrow_mut() = UpdateUiState::Downloading {
            manifest: manifest.clone(),
            artifact: artifact.clone(),
            received_bytes: 0,
            total_bytes: artifact.size_bytes,
        };
        self.refresh_all_ui();

        let install_mode = self.install_env.mode.clone();
        let (tx, rx) = mpsc::channel::<UpdateWorkerEvent>();
        let tx_progress = tx.clone();

        std::thread::spawn(move || {
            let transport = CurlHttpTransport::default();
            let staging_dir = updates_staging_root().join(&manifest.version);
            let progress_cb = move |received: u64, total: Option<u64>| {
                let _ = tx_progress.send(UpdateWorkerEvent::DownloadProgress { received, total });
            };
            let staged_archive = match stage_and_verify_artifact(
                &transport,
                &artifact,
                &staging_dir,
                Some(&progress_cb),
                Some(cancel_token.flag()),
            ) {
                Ok(p) => p,
                Err(err) => {
                    let _ = tx.send(UpdateWorkerEvent::DownloadFinished {
                        manifest,
                        result: Err(err),
                    });
                    return;
                }
            };

            let _ = tx.send(UpdateWorkerEvent::Verifying);

            if install_mode.supports_in_app_replace() {
                let extract_dir = staging_dir.join("extracted");
                match extract_and_validate_tarball(&staged_archive, &extract_dir) {
                    Ok(payload_dir) => {
                        let _ = tx.send(UpdateWorkerEvent::DownloadFinished {
                            manifest,
                            result: Ok(DownloadOutcome::ReadyToInstall {
                                archive_path: staged_archive,
                                payload_dir,
                            }),
                        });
                    }
                    Err(err) => {
                        let _ = std::fs::remove_file(&staged_archive);
                        let _ = std::fs::remove_dir_all(&extract_dir);
                        let _ = tx.send(UpdateWorkerEvent::DownloadFinished {
                            manifest,
                            result: Err(err),
                        });
                    }
                }
            } else {
                let downloads_dir = resolve_downloads_dir();
                let filename = artifact
                    .filename
                    .as_deref()
                    .unwrap_or("mumbo-linux-x64.tar.gz");
                match copy_verified_archive_to_downloads(&staged_archive, filename, &downloads_dir)
                {
                    Ok(archive_path) => {
                        let _ = std::fs::remove_file(&staged_archive);
                        let _ = tx.send(UpdateWorkerEvent::DownloadFinished {
                            manifest,
                            result: Ok(DownloadOutcome::SavedToDownloads {
                                archive_path,
                                downloads_dir,
                            }),
                        });
                    }
                    Err(err) => {
                        let _ = std::fs::remove_file(&staged_archive);
                        let _ = tx.send(UpdateWorkerEvent::DownloadFinished {
                            manifest,
                            result: Err(err),
                        });
                    }
                }
            }
        });

        let ctrl = Rc::clone(self);
        glib::timeout_add_local(Duration::from_millis(60), move || loop {
            match rx.try_recv() {
                Ok(UpdateWorkerEvent::DownloadProgress { received, total }) => {
                    let mut st = ctrl.state.borrow_mut();
                    if let UpdateUiState::Downloading {
                        received_bytes,
                        total_bytes,
                        ..
                    } = &mut *st
                    {
                        *received_bytes = received;
                        if total.is_some() {
                            *total_bytes = total;
                        }
                    }
                    drop(st);
                    ctrl.refresh_all_ui();
                }
                Ok(UpdateWorkerEvent::Verifying) => {
                    let manifest_opt = match &*ctrl.state.borrow() {
                        UpdateUiState::Downloading { manifest, .. } => Some(manifest.clone()),
                        _ => None,
                    };
                    if let Some(m) = manifest_opt {
                        *ctrl.state.borrow_mut() = UpdateUiState::Verifying { manifest: m };
                        ctrl.refresh_all_ui();
                    }
                }
                Ok(UpdateWorkerEvent::DownloadFinished { manifest, result }) => {
                    *ctrl.cancel_token.borrow_mut() = None;
                    match result {
                        Ok(DownloadOutcome::ReadyToInstall {
                            archive_path,
                            payload_dir,
                        }) => {
                            *ctrl.state.borrow_mut() = UpdateUiState::ReadyToInstall {
                                manifest,
                                archive_path,
                                payload_dir,
                                install_mode: ctrl.install_env.mode.clone(),
                                deferred_for_voice_call: ctrl.voice_active.get(),
                            };
                        }
                        Ok(DownloadOutcome::SavedToDownloads {
                            archive_path,
                            downloads_dir,
                        }) => {
                            *ctrl.state.borrow_mut() = UpdateUiState::SavedToDownloads {
                                manifest,
                                archive_path,
                                downloads_dir,
                                install_mode: ctrl.install_env.mode.clone(),
                            };
                        }
                        Err(UpdateError::Cancelled) => {
                            let artifact = crate::updater::select_artifact(
                                &manifest,
                                crate::updater::UpdatePlatform::Linux,
                                crate::updater::current_update_arch(),
                            )
                            .cloned();
                            let is_mandatory =
                                is_manifest_mandatory(&manifest, current_client_version());
                            *ctrl.state.borrow_mut() = UpdateUiState::UpdateAvailable {
                                manifest,
                                artifact,
                                is_mandatory,
                                install_mode: ctrl.install_env.mode.clone(),
                            };
                        }
                        Err(err) => {
                            *ctrl.state.borrow_mut() = UpdateUiState::Failed {
                                message: sanitize_error_message(&err.to_string()),
                                recoverable_manifest: Some(manifest),
                            };
                        }
                    }
                    ctrl.refresh_all_ui();
                    return glib::ControlFlow::Break;
                }
                Ok(UpdateWorkerEvent::CheckFinished { .. }) => {}
                Err(mpsc::TryRecvError::Empty) => return glib::ControlFlow::Continue,
                Err(mpsc::TryRecvError::Disconnected) => return glib::ControlFlow::Break,
            }
        });
    }

    fn apply_prepared_update(
        self: &Rc<Self>,
        payload_dir: &Path,
        manifest: &UpdateManifest,
        user_confirmed_interrupt: bool,
    ) {
        if self.voice_active.get() && !user_confirmed_interrupt {
            self.refresh_all_ui();
            return;
        }
        let backup_dir = updates_staging_root()
            .join(&manifest.version)
            .join("backup");
        let plan = match plan_portable_swap(
            &self.install_env.install_dir,
            payload_dir,
            &backup_dir,
            &self.install_env.mode,
        ) {
            Ok(p) => p,
            Err(err) => {
                *self.state.borrow_mut() = UpdateUiState::Failed {
                    message: sanitize_error_message(&err.to_string()),
                    recoverable_manifest: Some(manifest.clone()),
                };
                self.refresh_all_ui();
                return;
            }
        };

        *self.state.borrow_mut() = UpdateUiState::Installing {
            version: manifest.version.clone(),
        };
        self.refresh_all_ui();

        if let Err(err) = apply_portable_swap(&plan) {
            *self.state.borrow_mut() = UpdateUiState::Failed {
                message: sanitize_error_message(&err.to_string()),
                recoverable_manifest: Some(manifest.clone()),
            };
            self.refresh_all_ui();
            return;
        }

        if let Err(err) = spawn_detached_relaunch(&self.install_env.exe_path, std::process::id()) {
            *self.state.borrow_mut() = UpdateUiState::Failed {
                message: sanitize_error_message(&err.to_string()),
                recoverable_manifest: None,
            };
            self.refresh_all_ui();
            return;
        }

        if let Some(cb) = self.on_quit_for_update.borrow().clone() {
            cb();
        }
    }

    /// Opens or focuses the modal Update Dialog matching
    /// `docs/ui-reference/in-app-updates/README.md` §3.
    pub fn present_update_dialog(self: &Rc<Self>) {
        if let Some(existing) = self.dialog_handles.borrow().clone() {
            apply_dark_class(&existing.window, self.is_dark.get());
            self.refresh_dialog_ui(&existing);
            existing.window.present();
            return;
        }

        let locale = self.locale;
        let is_zh = matches!(locale, ReaderLocale::ZhHans);

        let header = adw::HeaderBar::new();
        header.set_title_widget(Some(&adw::WindowTitle::new(
            if is_zh {
                "软件更新"
            } else {
                "Software Update"
            },
            "",
        )));

        let body = gtk::Box::new(gtk::Orientation::Vertical, 16);
        body.set_margin_start(20);
        body.set_margin_end(20);
        body.set_margin_top(20);
        body.set_margin_bottom(20);

        // Header slot: 52x52 icon + title + monospaced version subtitle + channel badge.
        let hero_row = gtk::Box::new(gtk::Orientation::Horizontal, 14);
        let hero_icon = gtk::Image::from_icon_name("system-software-update-symbolic");
        hero_icon.set_pixel_size(52);
        hero_row.append(&hero_icon);

        let hero_text = gtk::Box::new(gtk::Orientation::Vertical, 4);
        hero_text.set_hexpand(true);
        hero_text.set_valign(gtk::Align::Center);
        let hero_title_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let hero_title = gtk::Label::new(Some(if is_zh {
            "软件更新"
        } else {
            "Software Update"
        }));
        hero_title.set_xalign(0.0);
        hero_title.add_css_class("title-3");
        let required_badge = gtk::Label::new(Some(if is_zh { "必需" } else { "Required" }));
        required_badge.add_css_class("mumbo-update-required-badge");
        required_badge.set_valign(gtk::Align::Center);
        required_badge.set_visible(false);
        hero_title_row.append(&hero_title);
        hero_title_row.append(&required_badge);
        let subtitle_label = gtk::Label::new(None);
        subtitle_label.set_xalign(0.0);
        subtitle_label.add_css_class("mumbo-update-version-subtitle");
        hero_text.append(&hero_title_row);
        hero_text.append(&subtitle_label);
        hero_row.append(&hero_text);

        let badge_label = gtk::Label::new(Some("Stable"));
        badge_label.add_css_class("mumbo-update-channel-badge");
        badge_label.add_css_class("stable");
        badge_label.set_valign(gtk::Align::Center);
        hero_row.append(&badge_label);
        body.append(&hero_row);

        body.append(&gtk::Separator::new(gtk::Orientation::Horizontal));

        // Bounded scrollable release notes container (88..200px, zero per-row shaders).
        let notes_view = gtk::TextView::new();
        notes_view.set_editable(false);
        notes_view.set_cursor_visible(false);
        notes_view.set_wrap_mode(gtk::WrapMode::WordChar);
        notes_view.set_left_margin(12);
        notes_view.set_right_margin(12);
        notes_view.set_top_margin(10);
        notes_view.set_bottom_margin(10);
        notes_view.add_css_class("mumbo-update-notes-view");

        let notes_scroller = gtk::ScrolledWindow::builder()
            .min_content_height(88)
            .max_content_height(200)
            .propagate_natural_height(true)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vscrollbar_policy(gtk::PolicyType::Automatic)
            .child(&notes_view)
            .build();
        let notes_card = gtk::Box::new(gtk::Orientation::Vertical, 0);
        notes_card.add_css_class("mumbo-update-notes-card");
        notes_card.append(&notes_scroller);
        body.append(&notes_card);

        // Mandatory security / compatibility update banner (red).
        let mandatory_banner = gtk::Box::new(gtk::Orientation::Horizontal, 10);
        mandatory_banner.add_css_class("mumbo-update-mandatory-banner");
        let mandatory_icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
        mandatory_icon.set_valign(gtk::Align::Center);
        mandatory_icon.add_css_class("mumbo-update-status-error");
        let mandatory_label = gtk::Label::new(None);
        mandatory_label.set_xalign(0.0);
        mandatory_label.set_wrap(true);
        mandatory_label.set_hexpand(true);
        mandatory_label.set_use_markup(false);
        mandatory_banner.append(&mandatory_icon);
        mandatory_banner.append(&mandatory_label);
        mandatory_banner.set_visible(false);
        body.append(&mandatory_banner);

        // Active voice call deferral banner (orange).
        let deferral_banner = gtk::Box::new(gtk::Orientation::Horizontal, 10);
        deferral_banner.add_css_class("mumbo-update-deferral-banner");
        let deferral_icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
        deferral_icon.set_valign(gtk::Align::Center);
        let deferral_label = gtk::Label::new(Some(if is_zh {
            "通话进行中 — 更新不会自动重启。"
        } else {
            "Voice call in progress — update will not restart automatically."
        }));
        deferral_label.set_xalign(0.0);
        deferral_label.set_wrap(true);
        deferral_label.set_hexpand(true);
        deferral_banner.append(&deferral_icon);
        deferral_banner.append(&deferral_label);
        deferral_banner.set_visible(false);
        body.append(&deferral_banner);

        // Fallback package-manager / Flatpak / read-only hint box.
        let fallback_box = gtk::Box::new(gtk::Orientation::Horizontal, 10);
        fallback_box.add_css_class("mumbo-update-fallback-box");
        let fallback_icon = gtk::Image::from_icon_name("dialog-information-symbolic");
        fallback_icon.set_valign(gtk::Align::Center);
        let fallback_label = gtk::Label::new(None);
        fallback_label.set_xalign(0.0);
        fallback_label.set_wrap(true);
        fallback_label.set_hexpand(true);
        fallback_box.append(&fallback_icon);
        fallback_box.append(&fallback_label);
        fallback_box.set_visible(false);
        body.append(&fallback_box);

        // Progress + status line.
        let status_label = gtk::Label::new(None);
        status_label.set_xalign(0.0);
        status_label.set_wrap(true);
        status_label.set_use_markup(false);
        body.append(&status_label);

        let progress_bar = gtk::ProgressBar::new();
        progress_bar.set_show_text(true);
        progress_bar.set_visible(false);
        body.append(&progress_bar);

        body.append(&gtk::Separator::new(gtk::Orientation::Horizontal));

        // Footer buttons.
        let footer = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let skip_button = gtk::Button::with_label(if is_zh {
            "跳过此版本"
        } else {
            "Skip This Version"
        });
        let spacer = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        spacer.set_hexpand(true);
        let extra_button = gtk::Button::new();
        extra_button.set_visible(false);
        let secondary_button = gtk::Button::new();
        let primary_button = gtk::Button::new();
        primary_button.add_css_class("suggested-action");

        footer.append(&skip_button);
        footer.append(&spacer);
        footer.append(&extra_button);
        footer.append(&secondary_button);
        footer.append(&primary_button);
        body.append(&footer);

        let toolbar = adw::ToolbarView::new();
        toolbar.add_top_bar(&header);
        toolbar.set_content(Some(&body));

        let win = adw::Window::builder()
            .title(if is_zh {
                "软件更新"
            } else {
                "Software Update"
            })
            .modal(true)
            .default_width(480)
            .content(&toolbar)
            .build();
        win.set_size_request(460, 300);
        win.add_css_class("mumbo-glass-dialog");
        apply_dark_class(&win, self.is_dark.get());
        if let Some(parent) = self
            .parent_window
            .borrow()
            .as_ref()
            .and_then(|w| w.upgrade())
        {
            win.set_transient_for(Some(&parent));
        }

        let dh = DialogUiHandles {
            window: win.clone(),
            subtitle_label,
            required_badge,
            badge_label,
            notes_view,
            notes_card,
            mandatory_banner,
            mandatory_label,
            deferral_banner,
            deferral_label,
            fallback_box,
            fallback_label,
            status_label,
            progress_bar,
            skip_button: skip_button.clone(),
            secondary_button: secondary_button.clone(),
            primary_button: primary_button.clone(),
            extra_button: extra_button.clone(),
        };
        *self.dialog_handles.borrow_mut() = Some(dh.clone());

        // Wire footer button actions reading fresh state snapshot cleanly.
        let ctrl_skip = Rc::clone(self);
        let win_skip = win.clone();
        skip_button.connect_clicked(move |_| {
            let skip_ver = match &*ctrl_skip.state.borrow() {
                UpdateUiState::UpdateAvailable {
                    manifest,
                    is_mandatory: false,
                    ..
                } => Some(manifest.version.clone()),
                _ => None,
            };
            if let Some(ver) = skip_ver {
                let updated = {
                    let mut s = ctrl_skip.settings.borrow_mut();
                    s.skipped_version = Some(ver);
                    s.clone()
                };
                let _ = updated.save_default();
                *ctrl_skip.state.borrow_mut() = UpdateUiState::Idle;
                ctrl_skip.refresh_all_ui();
                win_skip.close();
            }
        });

        let ctrl_extra = Rc::clone(self);
        let win_extra = win.clone();
        extra_button.connect_clicked(move |_| {
            let snapshot = ctrl_extra.state.borrow().clone();
            match snapshot {
                UpdateUiState::SavedToDownloads { manifest, .. } => {
                    if let Some(url) =
                        validated_release_notes_url(manifest.release_notes_url.as_deref())
                    {
                        if let Err(err) = open_validated_https_url(&url) {
                            show_simple_error_dialog(
                                &win_extra,
                                ctrl_extra.locale,
                                &err.to_string(),
                            );
                        }
                    }
                }
                UpdateUiState::ReadyToInstall {
                    manifest,
                    payload_dir,
                    ..
                } => {
                    // Explicit destructive confirmation before interrupting an active call.
                    let ctrl_confirm = Rc::clone(&ctrl_extra);
                    let manifest_c = manifest.clone();
                    let payload_c = payload_dir.clone();
                    show_interrupt_call_confirmation(&win_extra, ctrl_extra.locale, move || {
                        ctrl_confirm.apply_prepared_update(&payload_c, &manifest_c, true);
                    });
                }
                _ => {}
            }
        });

        let ctrl_sec = Rc::clone(self);
        let win_sec = win.clone();
        secondary_button.connect_clicked(move |_| {
            let snapshot = ctrl_sec.state.borrow().clone();
            match snapshot {
                UpdateUiState::Downloading { .. } => {
                    if let Some(token) = ctrl_sec.cancel_token.borrow().clone() {
                        token.cancel();
                    }
                }
                _ => {
                    win_sec.close();
                }
            }
        });

        let ctrl_pri = Rc::clone(self);
        let win_pri = win.clone();
        primary_button.connect_clicked(move |_| {
            let snapshot = ctrl_pri.state.borrow().clone();
            match snapshot {
                UpdateUiState::UpdateAvailable {
                    manifest,
                    artifact: Some(artifact),
                    ..
                } => {
                    ctrl_pri.start_download(manifest, artifact);
                }
                UpdateUiState::UpdateAvailable {
                    manifest,
                    artifact: None,
                    ..
                } => {
                    if let Some(url) =
                        validated_release_notes_url(manifest.release_notes_url.as_deref())
                    {
                        if let Err(err) = open_validated_https_url(&url) {
                            show_simple_error_dialog(&win_pri, ctrl_pri.locale, &err.to_string());
                        }
                    }
                }
                UpdateUiState::ReadyToInstall {
                    manifest,
                    payload_dir,
                    ..
                } => {
                    if ctrl_pri.voice_active.get() {
                        // Safe default when voice is active: defer until call ends.
                        win_pri.close();
                    } else {
                        ctrl_pri.apply_prepared_update(&payload_dir, &manifest, false);
                    }
                }
                UpdateUiState::SavedToDownloads { downloads_dir, .. } => {
                    if let Err(err) = open_local_folder(&downloads_dir) {
                        show_simple_error_dialog(&win_pri, ctrl_pri.locale, &err.to_string());
                    }
                }
                UpdateUiState::Failed { .. } => {
                    ctrl_pri.start_check(true);
                }
                _ => {
                    win_pri.close();
                }
            }
        });

        let ctrl_close = Rc::clone(self);
        win.connect_close_request(move |_| {
            *ctrl_close.dialog_handles.borrow_mut() = None;
            glib::Propagation::Proceed
        });

        self.refresh_dialog_ui(&dh);
        win.present();
    }

    fn refresh_all_ui(&self) {
        if let Some(ah) = self.about_handles.borrow().clone() {
            self.refresh_about_ui(&ah);
        }
        if let Some(dh) = self.dialog_handles.borrow().clone() {
            self.refresh_dialog_ui(&dh);
        }
        if let Some(bh) = self.mandatory_banner.borrow().clone() {
            self.refresh_mandatory_banner(&bh);
        }
    }

    fn refresh_mandatory_banner(&self, bh: &MandatoryBannerHandles) {
        let is_zh = matches!(self.locale, ReaderLocale::ZhHans);
        let state = self.state.borrow().clone();
        if let Some(notice) =
            mandatory_update_notice(&state, current_client_version(), self.voice_active.get())
        {
            let text = match (notice.min_supported_version.as_deref(), is_zh) {
                (Some(min_v), true) => format!(
                    "必需的安全或兼容性更新 ({})：当前版本低于最低支持版本 {}。",
                    notice.version, min_v
                ),
                (Some(min_v), false) => format!(
                    "Required Security or Compatibility Update ({}): installed version is below minimum supported version {min_v}.",
                    notice.version
                ),
                (None, true) => format!(
                    "必需的安全或兼容性更新 ({})：此更新无法跳过。",
                    notice.version
                ),
                (None, false) => format!(
                    "Required Security or Compatibility Update ({}): this update cannot be skipped.",
                    notice.version
                ),
            };
            bh.label.set_text(&text);
            bh.container.set_visible(true);
        } else {
            bh.container.set_visible(false);
        }
    }

    fn refresh_about_ui(&self, ah: &AboutUiHandles) {
        let locale = self.locale;
        let is_zh = matches!(locale, ReaderLocale::ZhHans);
        let settings = self.settings.borrow().clone();
        let state = self.state.borrow().clone();

        ah.syncing_controls.set(true);
        if ah.auto_check_row.is_active() != settings.auto_check {
            ah.auto_check_row.set_active(settings.auto_check);
        }
        let chan_idx = match settings.channel {
            UpdateChannel::Stable => 0,
            UpdateChannel::Preview => 1,
        };
        if ah.channel_row.selected() != chan_idx {
            ah.channel_row.set_selected(chan_idx);
        }
        if let Some(skipped) = &settings.skipped_version {
            ah.skipped_value_label.set_text(skipped);
            ah.skipped_row.set_visible(true);
        } else {
            ah.skipped_row.set_visible(false);
        }
        ah.syncing_controls.set(false);

        ah.last_checked_label.set_text(&format_last_checked(
            settings.last_checked_epoch_secs,
            now_epoch_secs(),
            locale,
        ));

        for cls in [
            "mumbo-update-status-ok",
            "mumbo-update-status-accent",
            "mumbo-update-status-error",
            "mumbo-update-status-muted",
        ] {
            ah.status_label.remove_css_class(cls);
        }

        let (text, cls, busy, show_view) = match &state {
            UpdateUiState::Idle => (
                if is_zh {
                    "尚未检查"
                } else {
                    "Not checked yet"
                }
                .to_string(),
                "mumbo-update-status-muted",
                false,
                false,
            ),
            UpdateUiState::Checking => (
                if is_zh {
                    "正在检查更新…"
                } else {
                    "Checking for updates…"
                }
                .to_string(),
                "mumbo-update-status-muted",
                true,
                false,
            ),
            UpdateUiState::UpToDate {
                current_version, ..
            } => (
                if is_zh {
                    format!("已是最新版本 ({current_version})")
                } else {
                    format!("Up to date ({current_version})")
                },
                "mumbo-update-status-ok",
                false,
                false,
            ),
            UpdateUiState::UpdateAvailable { manifest, .. } => (
                if is_zh {
                    format!("有可用更新：{}", manifest.version)
                } else {
                    format!("Update available: {}", manifest.version)
                },
                "mumbo-update-status-accent",
                false,
                true,
            ),
            UpdateUiState::Downloading {
                manifest,
                received_bytes,
                total_bytes,
                ..
            } => {
                let msg = match total_bytes {
                    Some(t) if *t > 0 => format!(
                        "{} {} ({} / {})",
                        if is_zh { "正在下载" } else { "Downloading" },
                        manifest.version,
                        format_bytes_human(*received_bytes),
                        format_bytes_human(*t)
                    ),
                    _ => format!(
                        "{} {} ({})",
                        if is_zh { "正在下载" } else { "Downloading" },
                        manifest.version,
                        format_bytes_human(*received_bytes)
                    ),
                };
                (msg, "mumbo-update-status-accent", true, true)
            }
            UpdateUiState::Verifying { manifest } => (
                if is_zh {
                    format!("正在校验 {} 的 SHA-256…", manifest.version)
                } else {
                    format!("Verifying SHA-256 for {}…", manifest.version)
                },
                "mumbo-update-status-accent",
                true,
                true,
            ),
            UpdateUiState::ReadyToInstall {
                manifest,
                deferred_for_voice_call,
                ..
            } => (
                if *deferred_for_voice_call {
                    if is_zh {
                        format!("{} 已就绪 — 通话结束后重启", manifest.version)
                    } else {
                        format!("{} ready — restart when your call ends", manifest.version)
                    }
                } else if is_zh {
                    format!("{} 已准备好安装", manifest.version)
                } else {
                    format!("{} ready to install", manifest.version)
                },
                "mumbo-update-status-accent",
                false,
                true,
            ),
            UpdateUiState::SavedToDownloads { manifest, .. } => (
                if is_zh {
                    format!("{} 已保存至下载文件夹", manifest.version)
                } else {
                    format!("{} saved to Downloads", manifest.version)
                },
                "mumbo-update-status-ok",
                false,
                true,
            ),
            UpdateUiState::Installing { version } => (
                if is_zh {
                    format!("正在安装 {version}…")
                } else {
                    format!("Installing {version}…")
                },
                "mumbo-update-status-accent",
                true,
                true,
            ),
            UpdateUiState::Failed { message, .. } => {
                (message.clone(), "mumbo-update-status-error", false, true)
            }
        };

        ah.status_label.set_text(&text);
        ah.status_label.add_css_class(cls);
        ah.check_button.set_sensitive(!busy);
        ah.check_spinner.set_visible(busy);
        ah.check_spinner.set_spinning(busy);
        ah.view_update_button.set_visible(show_view);
    }

    fn refresh_dialog_ui(&self, dh: &DialogUiHandles) {
        let locale = self.locale;
        let is_zh = matches!(locale, ReaderLocale::ZhHans);
        let voice_active = self.voice_active.get();
        let state = self.state.borrow().clone();

        let client_version = current_client_version();
        dh.badge_label.remove_css_class("stable");
        dh.badge_label.remove_css_class("preview");
        dh.primary_button.remove_css_class("suggested-action");
        dh.primary_button.remove_css_class("destructive-action");
        dh.extra_button.remove_css_class("destructive-action");
        dh.extra_button.set_visible(false);
        dh.skip_button.set_visible(false);
        dh.required_badge.set_visible(false);
        dh.mandatory_banner.set_visible(false);
        dh.progress_bar.set_visible(false);
        dh.deferral_banner.set_visible(false);
        dh.fallback_box.set_visible(false);
        dh.primary_button.set_sensitive(true);
        dh.secondary_button.set_sensitive(true);
        dh.secondary_button.set_visible(true);

        let show_mandatory = |manifest: &UpdateManifest| {
            dh.required_badge.set_visible(true);
            let msg = match (manifest.min_supported_version.as_deref(), is_zh) {
                (Some(min_v), true) => format!(
                    "必需的安全或兼容性更新：您当前安装的版本 ({client_version}) 低于最低支持版本 ({min_v})。此更新为必需更新，无法跳过。"
                ),
                (Some(min_v), false) => format!(
                    "Required Security or Compatibility Update: Your installed version ({client_version}) is below the minimum supported version ({min_v}). This update is required and cannot be skipped."
                ),
                (None, true) => {
                    "必需的安全或兼容性更新：此更新为必需更新，无法跳过。".to_string()
                }
                (None, false) => {
                    "Required Security or Compatibility Update: This update is required and cannot be skipped."
                        .to_string()
                }
            };
            dh.mandatory_label.set_text(&msg);
            dh.mandatory_banner.set_visible(true);
        };

        let set_badge = |channel: UpdateChannel| match channel {
            UpdateChannel::Stable => {
                dh.badge_label.set_text("Stable");
                dh.badge_label.add_css_class("stable");
            }
            UpdateChannel::Preview => {
                dh.badge_label.set_text("Preview");
                dh.badge_label.add_css_class("preview");
            }
        };

        let set_notes = |manifest: &UpdateManifest| {
            let text = manifest
                .release_notes_markdown
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(if is_zh {
                    "此版本未提供发行说明。"
                } else {
                    "No release notes were provided for this version."
                });
            dh.notes_view.buffer().set_text(text);
            dh.notes_card.set_visible(true);
        };

        match state {
            UpdateUiState::UpdateAvailable {
                manifest,
                artifact,
                is_mandatory,
                install_mode,
            } => {
                let effective_mandatory =
                    is_mandatory || is_manifest_mandatory(&manifest, client_version);
                dh.subtitle_label.set_text(&format_version_transition(
                    client_version,
                    &manifest.version,
                ));
                set_badge(manifest.channel);
                set_notes(&manifest);
                if effective_mandatory {
                    show_mandatory(&manifest);
                }
                if !install_mode.supports_in_app_replace() {
                    dh.fallback_label.set_text(
                        &install_mode.fallback_hint(locale, self.install_env.flatpak_id.as_deref()),
                    );
                    dh.fallback_box.set_visible(true);
                }
                if voice_active {
                    dh.deferral_label.set_text(if is_zh {
                        "语音通话进行中 — 您可以立即下载；未经您确认，通话不会被中断。"
                    } else {
                        "Voice call in progress — you can download now. Your call will not be interrupted without your confirmation."
                    });
                    dh.deferral_banner.set_visible(true);
                }
                let size_text = artifact
                    .as_ref()
                    .and_then(|a| a.size_bytes)
                    .map(|b| format!(" ({})", format_bytes_human(b)))
                    .unwrap_or_default();
                dh.status_label.set_text(&if effective_mandatory {
                    if is_zh {
                        format!("此更新为必选安全/兼容性更新{size_text}。")
                    } else {
                        format!("This update is required for compatibility{size_text}.")
                    }
                } else if is_zh {
                    format!("下载后将校验 SHA-256 摘要{size_text}。")
                } else {
                    format!("Archive SHA-256 will be verified before install{size_text}.")
                });
                dh.skip_button.set_visible(!effective_mandatory);
                dh.secondary_button
                    .set_label(if effective_mandatory && voice_active {
                        if is_zh {
                            "通话后提醒"
                        } else {
                            "Remind After Call"
                        }
                    } else if is_zh {
                        "稍后"
                    } else {
                        "Later"
                    });
                dh.primary_button.set_label(if artifact.is_none() {
                    if is_zh {
                        "打开发行说明"
                    } else {
                        "Open Release Notes"
                    }
                } else if !install_mode.supports_in_app_replace() {
                    if is_zh {
                        "下载到下载文件夹"
                    } else {
                        "Download to Downloads"
                    }
                } else if voice_active {
                    if is_zh {
                        "下载更新"
                    } else {
                        "Download Update"
                    }
                } else if is_zh {
                    "下载并安装"
                } else {
                    "Download & Install"
                });
                dh.primary_button.add_css_class("suggested-action");
            }
            UpdateUiState::Downloading {
                manifest,
                received_bytes,
                total_bytes,
                ..
            } => {
                dh.subtitle_label.set_text(&format_version_transition(
                    client_version,
                    &manifest.version,
                ));
                set_badge(manifest.channel);
                set_notes(&manifest);
                if is_manifest_mandatory(&manifest, client_version) {
                    show_mandatory(&manifest);
                }
                dh.status_label.set_text(if is_zh {
                    "正在通过 HTTPS 下载更新包…"
                } else {
                    "Downloading verified archive over HTTPS…"
                });
                dh.progress_bar.set_visible(true);
                match total_bytes {
                    Some(t) if t > 0 => {
                        let frac = (received_bytes as f64 / t as f64).clamp(0.0, 1.0);
                        dh.progress_bar.set_fraction(frac);
                        dh.progress_bar.set_text(Some(&format!(
                            "{} / {}",
                            format_bytes_human(received_bytes),
                            format_bytes_human(t)
                        )));
                    }
                    _ => {
                        dh.progress_bar.pulse();
                        dh.progress_bar
                            .set_text(Some(&format_bytes_human(received_bytes)));
                    }
                }
                dh.secondary_button
                    .set_label(if is_zh { "取消" } else { "Cancel" });
                dh.primary_button.set_label(if is_zh {
                    "下载中…"
                } else {
                    "Downloading…"
                });
                dh.primary_button.set_sensitive(false);
            }
            UpdateUiState::Verifying { manifest } => {
                dh.subtitle_label.set_text(&format_version_transition(
                    client_version,
                    &manifest.version,
                ));
                set_badge(manifest.channel);
                set_notes(&manifest);
                if is_manifest_mandatory(&manifest, client_version) {
                    show_mandatory(&manifest);
                }
                dh.status_label.set_text(if is_zh {
                    "正在校验 SHA-256 与压缩包安全性…"
                } else {
                    "Verifying SHA-256 digest and archive safety…"
                });
                dh.progress_bar.set_visible(true);
                dh.progress_bar.pulse();
                dh.progress_bar.set_text(Some("SHA-256"));
                dh.secondary_button
                    .set_label(if is_zh { "取消" } else { "Cancel" });
                dh.secondary_button.set_sensitive(false);
                dh.primary_button.set_label(if is_zh {
                    "校验中…"
                } else {
                    "Verifying SHA-256…"
                });
                dh.primary_button.set_sensitive(false);
            }
            UpdateUiState::ReadyToInstall {
                manifest,
                deferred_for_voice_call,
                ..
            } => {
                dh.subtitle_label.set_text(&format_version_transition(
                    client_version,
                    &manifest.version,
                ));
                set_badge(manifest.channel);
                set_notes(&manifest);
                if is_manifest_mandatory(&manifest, client_version) {
                    show_mandatory(&manifest);
                }
                if deferred_for_voice_call || voice_active {
                    dh.deferral_banner.set_visible(true);
                    dh.deferral_label.set_text(if is_zh {
                        "通话进行中 — 更新不会自动重启。"
                    } else {
                        "Voice call in progress — update will not restart automatically."
                    });
                    dh.status_label.set_text(if is_zh {
                        "更新已就绪 — 通话结束后重启。"
                    } else {
                        "Update ready — restart when your call ends."
                    });
                    dh.extra_button.set_label(if is_zh {
                        "中断通话并重启"
                    } else {
                        "Restart & Interrupt Call"
                    });
                    dh.extra_button.add_css_class("destructive-action");
                    dh.extra_button.set_visible(true);
                    dh.secondary_button
                        .set_label(if is_zh { "关闭" } else { "Close" });
                    dh.primary_button.set_label(if is_zh {
                        "通话结束后安装"
                    } else {
                        "Install After Call"
                    });
                    dh.primary_button.add_css_class("suggested-action");
                } else {
                    dh.status_label.set_text(if is_zh {
                        "校验完成，可原子替换并重启应用（保留本地配置和数据）。"
                    } else {
                        "Verified and ready to replace atomically and restart (local config & data preserved)."
                    });
                    dh.secondary_button
                        .set_label(if is_zh { "稍后" } else { "Later" });
                    dh.primary_button.set_label(if is_zh {
                        "重启以更新"
                    } else {
                        "Restart to Update"
                    });
                    dh.primary_button.add_css_class("suggested-action");
                }
            }
            UpdateUiState::SavedToDownloads {
                manifest,
                archive_path,
                install_mode,
                ..
            } => {
                dh.subtitle_label.set_text(&format_version_transition(
                    client_version,
                    &manifest.version,
                ));
                set_badge(manifest.channel);
                set_notes(&manifest);
                if is_manifest_mandatory(&manifest, client_version) {
                    show_mandatory(&manifest);
                }
                dh.fallback_label.set_text(
                    &install_mode.fallback_hint(locale, self.install_env.flatpak_id.as_deref()),
                );
                dh.fallback_box.set_visible(true);
                dh.status_label.set_text(&if is_zh {
                    format!("已校验压缩包已保存至：{}", archive_path.display())
                } else {
                    format!("Verified archive saved to: {}", archive_path.display())
                });
                if validated_release_notes_url(manifest.release_notes_url.as_deref()).is_some() {
                    dh.extra_button.set_label(if is_zh {
                        "打开发行说明"
                    } else {
                        "Open Release Notes"
                    });
                    dh.extra_button.set_visible(true);
                }
                dh.secondary_button
                    .set_label(if is_zh { "关闭" } else { "Close" });
                dh.primary_button.set_label(if is_zh {
                    "打开下载文件夹"
                } else {
                    "Open Download Folder"
                });
                dh.primary_button.add_css_class("suggested-action");
            }
            UpdateUiState::Installing { version } => {
                dh.subtitle_label
                    .set_text(&format_version_transition(client_version, &version));
                dh.notes_card.set_visible(false);
                dh.status_label.set_text(if is_zh {
                    "正在应用更新并重启…"
                } else {
                    "Applying update and relaunching…"
                });
                dh.progress_bar.set_visible(true);
                dh.progress_bar.pulse();
                dh.secondary_button.set_visible(false);
                dh.primary_button.set_label(if is_zh {
                    "安装中…"
                } else {
                    "Installing…"
                });
                dh.primary_button.set_sensitive(false);
            }
            UpdateUiState::Failed {
                message,
                recoverable_manifest,
            } => {
                dh.subtitle_label.set_text(&if is_zh {
                    format!("当前版本：{client_version}")
                } else {
                    format!("Current version: {client_version}")
                });
                set_badge(self.settings.borrow().channel);
                if let Some(m) = recoverable_manifest {
                    set_notes(&m);
                } else {
                    dh.notes_card.set_visible(false);
                }
                dh.status_label.set_text(&message);
                dh.secondary_button
                    .set_label(if is_zh { "关闭" } else { "Close" });
                dh.primary_button
                    .set_label(if is_zh { "重试" } else { "Retry" });
                dh.primary_button.add_css_class("suggested-action");
            }
            UpdateUiState::Idle | UpdateUiState::Checking | UpdateUiState::UpToDate { .. } => {
                dh.subtitle_label.set_text(&if is_zh {
                    format!("当前版本：{client_version}")
                } else {
                    format!("Current version: {client_version}")
                });
                set_badge(self.settings.borrow().channel);
                dh.notes_card.set_visible(false);
                dh.status_label.set_text(if is_zh {
                    "当前已是最新版本。"
                } else {
                    "You are running the latest version."
                });
                dh.secondary_button.set_visible(false);
                dh.primary_button
                    .set_label(if is_zh { "确定" } else { "OK" });
                dh.primary_button.add_css_class("suggested-action");
            }
        }
    }
}

fn apply_dark_class(window: &adw::Window, dark: bool) {
    if dark {
        window.remove_css_class("mumbo-light");
        window.add_css_class("mumbo-dark");
    } else {
        window.remove_css_class("mumbo-dark");
        window.add_css_class("mumbo-light");
    }
}

fn open_validated_https_url(raw: &str) -> Result<(), UpdateError> {
    let valid = validate_https_url_strict(raw)?;
    gio::AppInfo::launch_default_for_uri(&valid, None::<&gio::AppLaunchContext>)
        .map_err(|err| UpdateError::Io(format!("failed opening browser: {err}")))
}

fn open_local_folder(path: &Path) -> Result<(), UpdateError> {
    if !path.is_dir() {
        return Err(UpdateError::Io(
            "download folder does not exist".to_string(),
        ));
    }
    let uri = gio::File::for_path(path).uri();
    gio::AppInfo::launch_default_for_uri(uri.as_str(), None::<&gio::AppLaunchContext>)
        .map_err(|err| UpdateError::Io(format!("failed opening folder: {err}")))
}

fn show_simple_error_dialog(parent: &impl IsA<gtk::Window>, locale: ReaderLocale, message: &str) {
    let is_zh = matches!(locale, ReaderLocale::ZhHans);
    let body = gtk::Box::new(gtk::Orientation::Vertical, 12);
    body.set_margin_start(20);
    body.set_margin_end(20);
    body.set_margin_top(16);
    body.set_margin_bottom(16);

    let label = gtk::Label::new(Some(message));
    label.set_xalign(0.0);
    label.set_wrap(true);
    label.set_use_markup(false);
    body.append(&label);

    let ok = gtk::Button::with_label(if is_zh { "确定" } else { "OK" });
    ok.set_halign(gtk::Align::End);
    ok.add_css_class("suggested-action");
    body.append(&ok);

    let header = adw::HeaderBar::new();
    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&header);
    toolbar.set_content(Some(&body));

    let win = adw::Window::builder()
        .title(if is_zh {
            "操作失败"
        } else {
            "Action Failed"
        })
        .modal(true)
        .default_width(380)
        .content(&toolbar)
        .build();
    win.set_transient_for(Some(parent));
    let w_ok = win.clone();
    ok.connect_clicked(move |_| w_ok.close());
    win.present();
}

fn show_interrupt_call_confirmation<F: Fn() + 'static>(
    parent: &adw::Window,
    locale: ReaderLocale,
    on_confirm: F,
) {
    let is_zh = matches!(locale, ReaderLocale::ZhHans);
    let body = gtk::Box::new(gtk::Orientation::Vertical, 14);
    body.set_margin_start(20);
    body.set_margin_end(20);
    body.set_margin_top(16);
    body.set_margin_bottom(16);

    let label = gtk::Label::new(Some(if is_zh {
        "当前正在语音通话中。确定要立即中断通话并重启以应用更新吗？"
    } else {
        "A voice call is currently active. Are you sure you want to interrupt the call and restart to apply this update?"
    }));
    label.set_xalign(0.0);
    label.set_wrap(true);
    label.set_use_markup(false);
    body.append(&label);

    let buttons = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    buttons.set_halign(gtk::Align::End);
    let cancel = gtk::Button::with_label(if is_zh { "取消" } else { "Cancel" });
    let confirm = gtk::Button::with_label(if is_zh {
        "中断并重启"
    } else {
        "Interrupt & Restart"
    });
    confirm.add_css_class("destructive-action");
    buttons.append(&cancel);
    buttons.append(&confirm);
    body.append(&buttons);

    let header = adw::HeaderBar::new();
    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&header);
    toolbar.set_content(Some(&body));

    let dialog = adw::Window::builder()
        .title(if is_zh {
            "中断通话以更新？"
        } else {
            "Interrupt Call to Update?"
        })
        .modal(true)
        .default_width(380)
        .content(&toolbar)
        .build();
    dialog.set_transient_for(Some(parent));

    let d_cancel = dialog.clone();
    cancel.connect_clicked(move |_| d_cancel.close());

    let d_confirm = dialog.clone();
    let on_confirm = Rc::new(on_confirm);
    confirm.connect_clicked(move |_| {
        d_confirm.close();
        on_confirm();
    });

    dialog.present();
}

/// Opens a native `gtk::FileDialog` save picker for the 1-click double-redacted
/// diagnostic bundle, falling back safely to `default_diagnostic_export_path()`
/// when the file portal is unsupported.
pub fn present_export_diagnostics_dialog(
    parent: &gtk::Window,
    updater: &Rc<UpdaterController>,
    inline_status: Option<gtk::Label>,
) {
    let locale = updater.locale;
    let is_zh = matches!(locale, ReaderLocale::ZhHans);
    let filter = gtk::FileFilter::new();
    filter.set_name(Some("JSON (*.json)"));
    filter.add_mime_type("application/json");
    filter.add_suffix("json");
    let filters = gio::ListStore::new::<gtk::FileFilter>();
    filters.append(&filter);

    let dialog = gtk::FileDialog::new();
    dialog.set_title(if is_zh {
        "导出脱敏诊断包"
    } else {
        "Export Redacted Diagnostics"
    });
    dialog.set_initial_name(Some(DIAGNOSTIC_BUNDLE_FILE_NAME));
    dialog.set_filters(Some(&filters));
    dialog.set_default_filter(Some(&filter));

    let ctrl = Rc::clone(updater);
    let parent_weak = parent.downgrade();
    let status_lbl = inline_status;
    let report = move |message: String, is_error: bool| {
        if let Some(lbl) = &status_lbl {
            lbl.remove_css_class("mumbo-update-status-ok");
            lbl.remove_css_class("mumbo-update-status-error");
            lbl.add_css_class(if is_error {
                "mumbo-update-status-error"
            } else {
                "mumbo-update-status-ok"
            });
            lbl.set_text(&message);
            lbl.set_visible(true);
        }
        ctrl.emit_diagnostics_toast(&message, is_error);
        if is_error {
            if let Some(p) = parent_weak.upgrade() {
                show_simple_error_dialog(&p, locale, &message);
            }
        }
    };

    let ctrl_save = Rc::clone(updater);
    dialog.save(Some(parent), None::<&gio::Cancellable>, move |res| {
        let bundle = ctrl_save.build_diagnostics_bundle();
        let target_path = match res {
            Ok(file) => file.path().unwrap_or_else(default_diagnostic_export_path),
            Err(err) => {
                if err.matches(gtk::DialogError::Dismissed)
                    || err.matches(gtk::DialogError::Cancelled)
                {
                    let msg = if is_zh {
                        "已取消导出脱敏诊断包。".to_string()
                    } else {
                        "Redacted diagnostic export cancelled.".to_string()
                    };
                    report(msg, false);
                    return;
                }
                default_diagnostic_export_path()
            }
        };

        match write_redacted_diagnostic_bundle(&target_path, &bundle) {
            Ok(()) => {
                let msg = if is_zh {
                    format!("已保存脱敏诊断包至：{}", target_path.display())
                } else {
                    format!("Saved redacted diagnostics to: {}", target_path.display())
                };
                report(msg, false);
            }
            Err(err) => {
                let msg = sanitize_error_message(&err);
                report(msg, true);
            }
        }
    });
}

/// Presents the native GTK4/libadwaita Safe Mode Recovery dialog faithfully
/// replicating `docs/ui-reference/reliability-and-ota-diagnostics/README.md`.
pub fn present_safe_mode_recovery_dialog<F1, F2>(
    parent: &gtk::Window,
    updater: &Rc<UpdaterController>,
    snapshot: &StartupCrashGuardSnapshot,
    locale: ReaderLocale,
    dark: bool,
    on_start_safe_mode: F1,
    on_continue_normally: F2,
) where
    F1: Fn() + 'static,
    F2: Fn() + 'static,
{
    let is_zh = matches!(locale, ReaderLocale::ZhHans);

    let header = adw::HeaderBar::new();
    header.set_title_widget(Some(&adw::WindowTitle::new(
        if is_zh {
            "安全模式恢复"
        } else {
            "Safe Mode Recovery"
        },
        "",
    )));

    let body = gtk::Box::new(gtk::Orientation::Vertical, 16);
    body.set_margin_start(20);
    body.set_margin_end(20);
    body.set_margin_top(20);
    body.set_margin_bottom(20);

    // Header slot: 52px icon + title + Recovery badge.
    let hero_row = gtk::Box::new(gtk::Orientation::Horizontal, 14);
    let hero_icon = gtk::Image::from_icon_name("audio-headphones-symbolic");
    hero_icon.set_pixel_size(52);
    hero_row.append(&hero_icon);

    let hero_text = gtk::Box::new(gtk::Orientation::Vertical, 4);
    hero_text.set_hexpand(true);
    hero_text.set_valign(gtk::Align::Center);
    let title_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let title_lbl = gtk::Label::new(Some(if is_zh {
        "安全模式恢复"
    } else {
        "Safe Mode Recovery"
    }));
    title_lbl.add_css_class("title-3");
    title_lbl.set_xalign(0.0);
    let recovery_badge = gtk::Label::new(Some(if is_zh { "恢复" } else { "Recovery" }));
    recovery_badge.add_css_class("mumbo-safe-mode-badge");
    recovery_badge.set_valign(gtk::Align::Center);
    title_row.append(&title_lbl);
    title_row.append(&recovery_badge);
    let subtitle_lbl = gtk::Label::new(Some(if is_zh {
        "Mumbo 检测到启动过程发生意外中断。"
    } else {
        "Mumbo detected an unexpected startup interruption."
    }));
    subtitle_lbl.set_xalign(0.0);
    subtitle_lbl.set_wrap(true);
    subtitle_lbl.add_css_class("mumbo-update-status-muted");
    hero_text.append(&title_row);
    hero_text.append(&subtitle_lbl);
    hero_row.append(&hero_text);
    body.append(&hero_row);

    // Recovery reason card (orange).
    let reason_card = gtk::Box::new(gtk::Orientation::Vertical, 6);
    reason_card.add_css_class("mumbo-safe-mode-reason-card");
    let count = snapshot.unclean_exit_count;
    let window_secs = snapshot.stability_window_secs;
    let reason_title = gtk::Label::new(Some(&if is_zh {
        format!("Mumbo 在启动后 {window_secs} 秒内连续意外退出 {count} 次。")
    } else {
        format!("Mumbo exited unexpectedly {count} times within {window_secs} seconds of launch.")
    }));
    reason_title.set_xalign(0.0);
    reason_title.set_wrap(true);
    reason_title.set_use_markup(false);
    let reason_detail = gtk::Label::new(Some(if is_zh {
        "以安全模式启动将禁用可选插件，同时保留您已保存的预设与偏好设置。"
    } else {
        "Starting in Safe Mode disables optional plugins while preserving your saved racks, presets, and preferences."
    }));
    reason_detail.set_xalign(0.0);
    reason_detail.set_wrap(true);
    reason_detail.set_use_markup(false);
    reason_card.append(&reason_title);
    reason_card.append(&reason_detail);
    body.append(&reason_card);

    // Secret Service keyring preservation banner (green).
    let safe_banner = gtk::Box::new(gtk::Orientation::Horizontal, 10);
    safe_banner.add_css_class("mumbo-safe-mode-safe-banner");
    let safe_icon = gtk::Image::from_icon_name("security-high-symbolic");
    safe_icon.set_valign(gtk::Align::Center);
    safe_icon.add_css_class("mumbo-update-status-ok");
    let safe_label = gtk::Label::new(Some(if is_zh {
        "您在 Secret Service 密钥环中保存的账号凭据将被完整保留，不会被清除。"
    } else {
        "Your saved account credentials in Secret Service keyring are preserved and will not be cleared."
    }));
    safe_label.set_xalign(0.0);
    safe_label.set_wrap(true);
    safe_label.set_hexpand(true);
    safe_label.set_use_markup(false);
    safe_banner.append(&safe_icon);
    safe_banner.append(&safe_label);
    body.append(&safe_banner);

    // Optional redacted last-crash summary card.
    if let Some(breadcrumb) = load_default_redacted_crash_breadcrumb() {
        let crash_card = gtk::Box::new(gtk::Orientation::Vertical, 8);
        crash_card.add_css_class("mumbo-safe-mode-crash-card");

        let crash_header = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let crash_title = gtk::Label::new(Some(if is_zh {
            "上次崩溃摘要（已脱敏）"
        } else {
            "Last Crash Summary (Redacted)"
        }));
        crash_title.add_css_class("heading");
        crash_title.set_xalign(0.0);
        crash_title.set_hexpand(true);
        let clear_btn = gtk::Button::with_label(if is_zh { "清除" } else { "Clear" });
        clear_btn.set_valign(gtk::Align::Center);
        crash_header.append(&crash_title);
        crash_header.append(&clear_btn);
        crash_card.append(&crash_header);

        let mut summary_lines = vec![breadcrumb.summary_line()];
        for frame in breadcrumb.call_stack_symbols.iter().take(4) {
            summary_lines.push(frame.clone());
        }
        let crash_text = gtk::Label::new(Some(&summary_lines.join("\n")));
        crash_text.add_css_class("mumbo-safe-mode-mono");
        crash_text.set_xalign(0.0);
        crash_text.set_wrap(true);
        crash_text.set_selectable(true);
        crash_text.set_use_markup(false);
        crash_card.append(&crash_text);

        let card_weak = crash_card.downgrade();
        clear_btn.connect_clicked(move |_| {
            clear_default_crash_breadcrumb();
            if let Some(card) = card_weak.upgrade() {
                card.set_visible(false);
            }
        });
        body.append(&crash_card);
    }

    let export_status_label = gtk::Label::new(None);
    export_status_label.set_xalign(0.0);
    export_status_label.set_wrap(true);
    export_status_label.set_use_markup(false);
    export_status_label.set_visible(false);
    body.append(&export_status_label);

    // Utility actions row (dialog stays open).
    let utility_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let export_btn = gtk::Button::with_label(if is_zh {
        "导出脱敏诊断包…"
    } else {
        "Export Redacted Diagnostics…"
    });
    let update_btn = gtk::Button::with_label(if is_zh {
        "检查更新…"
    } else {
        "Check for Updates…"
    });
    utility_row.append(&export_btn);
    utility_row.append(&update_btn);
    body.append(&utility_row);

    body.append(&gtk::Separator::new(gtk::Orientation::Horizontal));

    // Decision footer row.
    let footer = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let continue_btn = gtk::Button::with_label(if is_zh {
        "正常继续"
    } else {
        "Continue Normally"
    });
    let spacer = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    spacer.set_hexpand(true);
    let safe_mode_btn = gtk::Button::with_label(if is_zh {
        "禁用可选插件 / 安全模式"
    } else {
        "Disable Optional Plugins / Safe Mode"
    });
    safe_mode_btn.add_css_class("suggested-action");
    footer.append(&continue_btn);
    footer.append(&spacer);
    footer.append(&safe_mode_btn);
    body.append(&footer);

    let scroller = gtk::ScrolledWindow::builder()
        .max_content_height(580)
        .propagate_natural_height(true)
        .hscrollbar_policy(gtk::PolicyType::Never)
        .vscrollbar_policy(gtk::PolicyType::Automatic)
        .child(&body)
        .build();

    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&header);
    toolbar.set_content(Some(&scroller));

    let win = adw::Window::builder()
        .title(if is_zh {
            "安全模式恢复"
        } else {
            "Safe Mode Recovery"
        })
        .modal(true)
        .default_width(560)
        .content(&toolbar)
        .build();
    win.set_size_request(520, 390);
    win.add_css_class("mumbo-glass-dialog");
    apply_dark_class(&win, dark);
    win.set_transient_for(Some(parent));

    let decision_made = Rc::new(Cell::new(false));

    let ctrl_export = Rc::clone(updater);
    let win_export = win.clone();
    let status_lbl = export_status_label;
    export_btn.connect_clicked(move |_| {
        present_export_diagnostics_dialog(
            win_export.upcast_ref::<gtk::Window>(),
            &ctrl_export,
            Some(status_lbl.clone()),
        );
    });

    let ctrl_update = Rc::clone(updater);
    update_btn.connect_clicked(move |_| {
        ctrl_update.start_check(true);
    });

    let dec_safe = Rc::clone(&decision_made);
    let win_safe = win.clone();
    let on_safe = Rc::new(on_start_safe_mode);
    safe_mode_btn.connect_clicked(move |_| {
        dec_safe.set(true);
        win_safe.close();
        on_safe();
    });

    let dec_cont = Rc::clone(&decision_made);
    let win_cont = win.clone();
    let on_cont = Rc::new(on_continue_normally);
    continue_btn.connect_clicked(move |_| {
        dec_cont.set(true);
        win_cont.close();
        on_cont();
    });

    let dec_close = Rc::clone(&decision_made);
    win.connect_close_request(move |_| {
        if dec_close.get() {
            glib::Propagation::Proceed
        } else {
            glib::Propagation::Stop
        }
    });

    win.present();
}
