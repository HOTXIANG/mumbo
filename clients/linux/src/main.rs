//! Mumbo Linux GTK4 / libadwaita desktop application entrypoint.
//!
//! Launches the main NeoMumble-styled workspace window with native
//! `StatusNotifierItem` tray integration and close-to-tray lifecycle.

use std::rc::Rc;

use adw::prelude::*;
use libadwaita as adw;

const APP_ID: &str = "io.github.mumboorg.mumbo.linux";

fn main() -> adw::gtk::glib::ExitCode {
    mumbo_linux::diagnostics::install_panic_hook();

    let crash_guard = Rc::new(mumbo_linux::diagnostics::StartupCrashGuard::default_xdg());
    let launch_snapshot = crash_guard.record_launch();

    let app = adw::Application::builder().application_id(APP_ID).build();

    let guard_activate = Rc::clone(&crash_guard);
    let snapshot_activate = launch_snapshot.clone();
    app.connect_activate(move |app| {
        if let Some(existing) = app.windows().into_iter().next() {
            existing.set_visible(true);
            existing.present();
            return;
        }
        mumbo_linux::views::build_main_window_with_startup_guard(
            app,
            Rc::clone(&guard_activate),
            snapshot_activate.clone(),
        );
    });

    let exit_code = app.run();
    let final_snapshot = crash_guard.current_snapshot();
    if final_snapshot.safe_mode_active || !final_snapshot.should_enter_safe_mode {
        crash_guard.record_clean_shutdown();
    }
    exit_code
}
