//! Linux global push-to-talk (PTT) hotkey probing, fallback selection, and
//! press-and-release state tracking.
//!
//! Zero-new-dependency native strategy:
//! 1. On Wayland sessions, probes the XDG Desktop Portal
//!    `org.freedesktop.portal.GlobalShortcuts` interface over the session D-Bus
//!    (using system `busctl` or `gdbus` if present).
//! 2. Falls back to X11 global hotkey availability when `DISPLAY` points to a
//!    reachable X11/XWayland server.
//! 3. Falls back cleanly to [`PttBackend::WindowFocusFallback`] on headless,
//!    SSH, or unsupported compositors without panicking.

use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

/// Default maximum hold duration before the stuck-key failsafe forces release.
pub const DEFAULT_MAX_HOLD_DURATION: Duration = Duration::from_secs(120);

/// Active PTT hotkey backend selected for the current Linux desktop session.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum PttBackend {
    /// XDG Desktop Portal `GlobalShortcuts` (Wayland native global shortcuts).
    WaylandPortal,
    /// X11 / XWayland global hotkey fallback.
    X11,
    /// In-window keyboard press/release fallback (releases automatically on focus loss).
    #[default]
    WindowFocusFallback,
}

impl PttBackend {
    /// Human-readable label surfaced in UI tooltips and diagnostics.
    pub const fn label(self) -> &'static str {
        match self {
            Self::WaylandPortal => "Wayland GlobalShortcuts Portal",
            Self::X11 => "X11 Global Hotkey",
            Self::WindowFocusFallback => "Window Focus Fallback",
        }
    }

    /// Returns `true` when the backend captures keys outside window focus.
    pub const fn is_global(self) -> bool {
        matches!(self, Self::WaylandPortal | Self::X11)
    }

    /// Returns the preferred [`PttSource`] emitted by this backend.
    pub const fn source(self) -> PttSource {
        match self {
            Self::WaylandPortal => PttSource::GlobalPortal,
            Self::X11 => PttSource::GlobalX11,
            Self::WindowFocusFallback => PttSource::WindowFocus,
        }
    }
}

/// Source of a PTT key press or release event.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PttSource {
    GlobalPortal,
    GlobalX11,
    WindowFocus,
}

/// Diagnostic reason recorded when PTT transmission is released.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PttReleaseReason {
    KeyUp,
    FocusLost,
    Disconnected,
    Teardown,
    StuckKeyTimeout,
    ModeChanged,
    MutedOrDeafened,
    BackendUnavailable,
}

/// Action emitted by [`PttHotkeyController`] after handling an event.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PttAction {
    None,
    StartTransmitting,
    StopTransmitting(PttReleaseReason),
}

/// Platform-agnostic descriptor for a Linux PTT hotkey binding.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GlobalHotkeyBinding {
    pub ctrl: bool,
    pub shift: bool,
    pub alt: bool,
    pub super_key: bool,
    /// Canonical lowercase key name (for example `"space"`, `"f9"`, `"control_r"`).
    pub key: String,
}

impl Default for GlobalHotkeyBinding {
    fn default() -> Self {
        Self::default_ptt()
    }
}

impl GlobalHotkeyBinding {
    /// Default PTT binding matching Windows/Apple desktop defaults: `Ctrl+Shift+Space`.
    pub fn default_ptt() -> Self {
        Self {
            ctrl: true,
            shift: true,
            alt: false,
            super_key: false,
            key: "space".to_string(),
        }
    }

    /// Returns `true` when the binding has a non-empty primary key name.
    pub fn is_valid(&self) -> bool {
        !self.key.trim().is_empty()
    }

    /// Parses a human- or XDG-style hotkey specification (e.g. `"Ctrl+Shift+Space"`).
    pub fn parse(spec: &str) -> Option<Self> {
        let mut binding = Self {
            ctrl: false,
            shift: false,
            alt: false,
            super_key: false,
            key: String::new(),
        };

        for raw in spec.split('+') {
            let token = raw.trim();
            if token.is_empty() {
                return None;
            }
            match token.to_ascii_lowercase().as_str() {
                "ctrl" | "control" => binding.ctrl = true,
                "shift" => binding.shift = true,
                "alt" | "meta" => binding.alt = true,
                "super" | "logo" | "win" => binding.super_key = true,
                other => {
                    if !binding.key.is_empty() {
                        return None;
                    }
                    binding.key = other.to_string();
                }
            }
        }

        binding.is_valid().then_some(binding)
    }

    /// Formats the binding for UI display (e.g. `"Ctrl+Shift+Space"`).
    pub fn display_label(&self) -> String {
        let mut parts = Vec::with_capacity(5);
        if self.ctrl {
            parts.push("Ctrl".to_string());
        }
        if self.shift {
            parts.push("Shift".to_string());
        }
        if self.alt {
            parts.push("Alt".to_string());
        }
        if self.super_key {
            parts.push("Super".to_string());
        }
        parts.push(capitalize_key(&self.key));
        parts.join("+")
    }

    /// Formats the binding using the XDG `GlobalShortcuts` preferred-trigger syntax.
    pub fn to_xdg_trigger(&self) -> String {
        let mut parts = Vec::with_capacity(5);
        if self.ctrl {
            parts.push("CTRL");
        }
        if self.shift {
            parts.push("SHIFT");
        }
        if self.alt {
            parts.push("ALT");
        }
        if self.super_key {
            parts.push("LOGO");
        }
        let key = self.key.trim();
        let mut out = parts.join("+");
        if !out.is_empty() {
            out.push('+');
        }
        out.push_str(key);
        out
    }

    /// Returns `true` if a key-press event matches the configured chord.
    pub fn matches_press(
        &self,
        key_name: &str,
        ctrl: bool,
        shift: bool,
        alt: bool,
        super_key: bool,
    ) -> bool {
        if !self.is_valid() {
            return false;
        }
        if !key_matches(&self.key, key_name) {
            return false;
        }
        let key_lc = self.key.trim().to_ascii_lowercase();
        let primary_is_ctrl = is_ctrl_key(&key_lc);
        let primary_is_shift = is_shift_key(&key_lc);
        let primary_is_alt = is_alt_key(&key_lc);
        let primary_is_super = is_super_key(&key_lc);

        (primary_is_ctrl || ctrl == self.ctrl)
            && (primary_is_shift || shift == self.shift)
            && (primary_is_alt || alt == self.alt)
            && (primary_is_super || super_key == self.super_key)
    }

    /// Returns `true` if releasing `key_name` should release an active PTT hold.
    pub fn matches_release(&self, key_name: &str) -> bool {
        if key_matches(&self.key, key_name) {
            return true;
        }
        let norm = key_name.trim().to_ascii_lowercase();
        (self.ctrl && is_ctrl_key(&norm))
            || (self.shift && is_shift_key(&norm))
            || (self.alt && is_alt_key(&norm))
            || (self.super_key && is_super_key(&norm))
    }
}

/// Snapshot of relevant Linux desktop session environment variables.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct SessionEnv {
    pub wayland_display: Option<String>,
    pub display: Option<String>,
    pub xdg_session_type: Option<String>,
    pub dbus_session_bus_address: Option<String>,
}

impl SessionEnv {
    /// Captures session variables safely from the current process environment.
    pub fn from_process_env() -> Self {
        Self {
            wayland_display: read_non_empty_env("WAYLAND_DISPLAY"),
            display: read_non_empty_env("DISPLAY"),
            xdg_session_type: read_non_empty_env("XDG_SESSION_TYPE"),
            dbus_session_bus_address: read_non_empty_env("DBUS_SESSION_BUS_ADDRESS"),
        }
    }

    /// Returns `true` when running inside a Wayland session.
    pub fn is_wayland(&self) -> bool {
        self.xdg_session_type
            .as_deref()
            .is_some_and(|v| v.eq_ignore_ascii_case("wayland"))
            || self
                .wayland_display
                .as_deref()
                .is_some_and(|v| !v.trim().is_empty())
    }

    /// Returns `true` when an X11/XWayland display variable is configured.
    pub fn has_x11_display(&self) -> bool {
        self.display
            .as_deref()
            .is_some_and(|v| !v.trim().is_empty())
    }

    /// Returns `true` when a user D-Bus session bus address is present.
    pub fn has_session_dbus(&self) -> bool {
        self.dbus_session_bus_address
            .as_deref()
            .is_some_and(|v| !v.trim().is_empty())
    }
}

/// Injectable probe boundary for testing Wayland portal and X11 detection offline.
pub trait PortalProbe {
    fn is_global_shortcuts_portal_available(&self) -> bool;
    fn is_x11_display_available(&self, display: &str) -> bool;
}

/// Default runtime probe using standard Linux tools and Unix socket checks.
#[derive(Debug, Default, Clone, Copy)]
pub struct SystemPortalProbe;

impl PortalProbe for SystemPortalProbe {
    fn is_global_shortcuts_portal_available(&self) -> bool {
        probe_portal_with_busctl() || probe_portal_with_gdbus()
    }

    fn is_x11_display_available(&self, display: &str) -> bool {
        let trimmed = display.trim();
        if trimmed.is_empty() {
            return false;
        }
        if let Some(socket_num) = parse_local_x11_display_number(trimmed) {
            return Path::new(&format!("/tmp/.X11-unix/X{socket_num}")).exists();
        }
        // Accept well-formed TCP displays (e.g. "host:0.0") without blocking on network.
        trimmed.contains(':')
    }
}

/// Selects the best available Linux PTT backend without panicking on headless
/// or unsupported environments.
pub fn select_ptt_backend(env: &SessionEnv, probe: &dyn PortalProbe) -> PttBackend {
    if env.is_wayland() {
        if env.has_session_dbus() && probe.is_global_shortcuts_portal_available() {
            return PttBackend::WaylandPortal;
        }
        if let Some(display) = env.display.as_deref() {
            if probe.is_x11_display_available(display) {
                return PttBackend::X11;
            }
        }
        return PttBackend::WindowFocusFallback;
    }

    if let Some(display) = env.display.as_deref() {
        if probe.is_x11_display_available(display) {
            return PttBackend::X11;
        }
    }

    PttBackend::WindowFocusFallback
}

/// Probes the current process environment using [`SystemPortalProbe`].
pub fn probe_current_ptt_backend() -> PttBackend {
    let env = SessionEnv::from_process_env();
    select_ptt_backend(&env, &SystemPortalProbe)
}

/// Stateful controller coordinating Linux PTT press/release events, focus-loss
/// fallback behavior, and stuck-key timeout failsafes.
#[derive(Debug, Clone)]
pub struct PttHotkeyController {
    backend: PttBackend,
    binding: GlobalHotkeyBinding,
    active_source: Option<PttSource>,
    pressed_at: Option<Instant>,
    max_hold_duration: Duration,
    last_release_reason: Option<PttReleaseReason>,
}

impl Default for PttHotkeyController {
    fn default() -> Self {
        Self::with_backend(
            PttBackend::WindowFocusFallback,
            GlobalHotkeyBinding::default_ptt(),
        )
    }
}

impl PttHotkeyController {
    /// Creates a controller with an explicit backend (ideal for offline unit tests).
    pub fn with_backend(backend: PttBackend, binding: GlobalHotkeyBinding) -> Self {
        Self {
            backend,
            binding,
            active_source: None,
            pressed_at: None,
            max_hold_duration: DEFAULT_MAX_HOLD_DURATION,
            last_release_reason: None,
        }
    }

    /// Probes the current environment and constructs a controller.
    pub fn probe_and_new(binding: GlobalHotkeyBinding) -> Self {
        Self::with_backend(probe_current_ptt_backend(), binding)
    }

    /// Overrides the stuck-key failsafe maximum hold duration (clamped to >= 1 ms).
    pub fn with_max_hold_duration(mut self, duration: Duration) -> Self {
        self.max_hold_duration = duration.max(Duration::from_millis(1));
        self
    }

    pub fn backend(&self) -> PttBackend {
        self.backend
    }

    pub fn set_backend(&mut self, backend: PttBackend) {
        self.backend = backend;
    }

    pub fn binding(&self) -> &GlobalHotkeyBinding {
        &self.binding
    }

    pub fn is_active(&self) -> bool {
        self.active_source.is_some()
    }

    pub fn active_source(&self) -> Option<PttSource> {
        self.active_source
    }

    pub fn last_release_reason(&self) -> Option<PttReleaseReason> {
        self.last_release_reason
    }

    /// Handles a PTT key-down event from `source`. Repeated key-down events
    /// while active are deduplicated.
    pub fn on_key_down(&mut self, source: PttSource, now: Instant) -> PttAction {
        if self.active_source.is_some() {
            return PttAction::None;
        }
        self.active_source = Some(source);
        self.pressed_at = Some(now);
        self.last_release_reason = None;
        PttAction::StartTransmitting
    }

    /// Handles a PTT key-up event from `source`.
    pub fn on_key_up(&mut self, source: PttSource) -> PttAction {
        if self.active_source != Some(source) {
            return PttAction::None;
        }
        self.release_internal(PttReleaseReason::KeyUp)
    }

    /// Handles window focus loss: releases PTT immediately when using the
    /// [`PttSource::WindowFocus`] fallback while preserving global portal/X11 holds.
    pub fn on_focus_lost(&mut self) -> PttAction {
        if self.active_source == Some(PttSource::WindowFocus) {
            return self.release_internal(PttReleaseReason::FocusLost);
        }
        PttAction::None
    }

    /// Forces release if a key appears stuck beyond `max_hold_duration`.
    pub fn evaluate_failsafe(&mut self, now: Instant) -> PttAction {
        if let Some(pressed_at) = self.pressed_at {
            if now.saturating_duration_since(pressed_at) >= self.max_hold_duration {
                return self.release_internal(PttReleaseReason::StuckKeyTimeout);
            }
        }
        PttAction::None
    }

    /// Forces release for disconnect, mode switch, mute/deafen, or window teardown.
    pub fn force_release(&mut self, reason: PttReleaseReason) -> PttAction {
        if self.active_source.is_none() {
            return PttAction::None;
        }
        self.release_internal(reason)
    }

    fn release_internal(&mut self, reason: PttReleaseReason) -> PttAction {
        self.active_source = None;
        self.pressed_at = None;
        self.last_release_reason = Some(reason);
        PttAction::StopTransmitting(reason)
    }
}

fn read_non_empty_env(name: &str) -> Option<String> {
    std::env::var(name)
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

fn probe_portal_with_busctl() -> bool {
    Command::new("busctl")
        .args([
            "--user",
            "introspect",
            "--no-pager",
            "org.freedesktop.portal.Desktop",
            "/org/freedesktop/portal/desktop",
            "org.freedesktop.portal.GlobalShortcuts",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .ok()
        .is_some_and(|out| {
            out.status.success()
                && String::from_utf8_lossy(&out.stdout)
                    .contains("org.freedesktop.portal.GlobalShortcuts")
        })
}

fn probe_portal_with_gdbus() -> bool {
    Command::new("gdbus")
        .args([
            "introspect",
            "--session",
            "--dest",
            "org.freedesktop.portal.Desktop",
            "--object-path",
            "/org/freedesktop/portal/desktop",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .ok()
        .is_some_and(|out| {
            out.status.success()
                && String::from_utf8_lossy(&out.stdout)
                    .contains("interface org.freedesktop.portal.GlobalShortcuts")
        })
}

fn parse_local_x11_display_number(display: &str) -> Option<u32> {
    let rest = display.strip_prefix(':')?;
    let num_part = rest.split('.').next()?;
    if num_part.is_empty() {
        return None;
    }
    num_part.parse::<u32>().ok()
}

fn key_matches(configured: &str, incoming: &str) -> bool {
    let cfg = configured.trim().to_ascii_lowercase();
    let inc = incoming.trim().to_ascii_lowercase();
    if cfg == inc {
        return true;
    }
    matches!(
        (cfg.as_str(), inc.as_str()),
        ("control", "control_l" | "control_r")
            | ("shift", "shift_l" | "shift_r")
            | ("alt", "alt_l" | "alt_r")
            | ("super", "super_l" | "super_r")
    )
}

fn is_ctrl_key(key_lc: &str) -> bool {
    matches!(key_lc, "ctrl" | "control" | "control_l" | "control_r")
}

fn is_shift_key(key_lc: &str) -> bool {
    matches!(key_lc, "shift" | "shift_l" | "shift_r")
}

fn is_alt_key(key_lc: &str) -> bool {
    matches!(
        key_lc,
        "alt" | "meta" | "alt_l" | "alt_r" | "meta_l" | "meta_r"
    )
}

fn is_super_key(key_lc: &str) -> bool {
    matches!(key_lc, "super" | "super_l" | "super_r" | "logo" | "win")
}

fn capitalize_key(key: &str) -> String {
    let mut chars = key.trim().chars();
    match chars.next() {
        Some(first) => first.to_ascii_uppercase().to_string() + chars.as_str(),
        None => String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    struct FakeProbe {
        portal: bool,
        x11: bool,
    }

    impl PortalProbe for FakeProbe {
        fn is_global_shortcuts_portal_available(&self) -> bool {
            self.portal
        }

        fn is_x11_display_available(&self, _display: &str) -> bool {
            self.x11
        }
    }

    #[test]
    fn backend_selection_prefers_wayland_portal_then_x11_then_focus_fallback() {
        let wayland_env = SessionEnv {
            wayland_display: Some("wayland-0".to_string()),
            display: Some(":0".to_string()),
            xdg_session_type: Some("wayland".to_string()),
            dbus_session_bus_address: Some("unix:path=/run/user/1000/bus".to_string()),
        };

        assert_eq!(
            select_ptt_backend(
                &wayland_env,
                &FakeProbe {
                    portal: true,
                    x11: true,
                }
            ),
            PttBackend::WaylandPortal
        );
        assert!(PttBackend::WaylandPortal.is_global());

        // Without GlobalShortcuts portal, falls back to X11/XWayland when reachable.
        assert_eq!(
            select_ptt_backend(
                &wayland_env,
                &FakeProbe {
                    portal: false,
                    x11: true,
                }
            ),
            PttBackend::X11
        );

        // Without portal or reachable X11, falls back gracefully to WindowFocusFallback.
        assert_eq!(
            select_ptt_backend(
                &wayland_env,
                &FakeProbe {
                    portal: false,
                    x11: false,
                }
            ),
            PttBackend::WindowFocusFallback
        );
        assert!(!PttBackend::WindowFocusFallback.is_global());

        // Headless session (no Wayland, no DISPLAY, no D-Bus).
        assert_eq!(
            select_ptt_backend(
                &SessionEnv::default(),
                &FakeProbe {
                    portal: true,
                    x11: true,
                }
            ),
            PttBackend::WindowFocusFallback
        );

        // Wayland without D-Bus skips portal probe and uses X11 or fallback.
        let wayland_no_dbus = SessionEnv {
            wayland_display: Some("wayland-0".to_string()),
            display: None,
            xdg_session_type: Some("wayland".to_string()),
            dbus_session_bus_address: None,
        };
        assert_eq!(
            select_ptt_backend(
                &wayland_no_dbus,
                &FakeProbe {
                    portal: true,
                    x11: false,
                }
            ),
            PttBackend::WindowFocusFallback
        );
    }

    #[test]
    fn hotkey_binding_parse_format_and_match() {
        let binding = GlobalHotkeyBinding::parse("Ctrl+Shift+Space").expect("valid binding");
        assert_eq!(binding, GlobalHotkeyBinding::default_ptt());
        assert_eq!(binding.display_label(), "Ctrl+Shift+Space");
        assert_eq!(binding.to_xdg_trigger(), "CTRL+SHIFT+space");

        assert!(binding.matches_press("space", true, true, false, false));
        assert!(!binding.matches_press("space", true, false, false, false));
        assert!(!binding.matches_press("space", true, true, true, false));
        assert!(binding.matches_release("space"));
        assert!(binding.matches_release("Control_L"));
        assert!(binding.matches_release("Shift_R"));
        assert!(!binding.matches_release("Alt_L"));

        assert!(GlobalHotkeyBinding::parse("Ctrl++").is_none());
        assert!(GlobalHotkeyBinding::parse("Ctrl+A+B").is_none());
    }

    #[test]
    fn controller_handles_global_vs_focus_loss_and_failsafe() {
        let now = Instant::now();
        let mut ctrl = PttHotkeyController::with_backend(
            PttBackend::WaylandPortal,
            GlobalHotkeyBinding::default_ptt(),
        )
        .with_max_hold_duration(Duration::from_secs(5));

        // Repeat key-down is deduplicated.
        assert_eq!(
            ctrl.on_key_down(PttSource::GlobalPortal, now),
            PttAction::StartTransmitting
        );
        assert_eq!(
            ctrl.on_key_down(PttSource::GlobalPortal, now + Duration::from_millis(50)),
            PttAction::None
        );

        // Losing window focus does NOT release an active global portal PTT hold.
        assert_eq!(ctrl.on_focus_lost(), PttAction::None);
        assert!(ctrl.is_active());

        // Stuck-key timeout forces release.
        assert_eq!(
            ctrl.evaluate_failsafe(now + Duration::from_secs(4)),
            PttAction::None
        );
        assert_eq!(
            ctrl.evaluate_failsafe(now + Duration::from_secs(5)),
            PttAction::StopTransmitting(PttReleaseReason::StuckKeyTimeout)
        );
        assert!(!ctrl.is_active());

        // Window-focus fallback MUST release on focus loss.
        ctrl.set_backend(PttBackend::WindowFocusFallback);
        assert_eq!(
            ctrl.on_key_down(PttSource::WindowFocus, now + Duration::from_secs(6)),
            PttAction::StartTransmitting
        );
        assert_eq!(
            ctrl.on_focus_lost(),
            PttAction::StopTransmitting(PttReleaseReason::FocusLost)
        );
        assert_eq!(
            ctrl.last_release_reason(),
            Some(PttReleaseReason::FocusLost)
        );

        // Forced teardown release.
        assert_eq!(
            ctrl.on_key_down(PttSource::GlobalX11, now + Duration::from_secs(7)),
            PttAction::StartTransmitting
        );
        assert_eq!(
            ctrl.force_release(PttReleaseReason::Teardown),
            PttAction::StopTransmitting(PttReleaseReason::Teardown)
        );
        assert!(!ctrl.is_active());
    }

    #[test]
    fn parse_local_display_handles_unix_and_tcp_forms() {
        assert_eq!(parse_local_x11_display_number(":0"), Some(0));
        assert_eq!(parse_local_x11_display_number(":12.0"), Some(12));
        assert_eq!(parse_local_x11_display_number("127.0.0.1:0.0"), None);
        assert_eq!(parse_local_x11_display_number(":"), None);
    }
}
