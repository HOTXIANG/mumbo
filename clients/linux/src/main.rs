//! Mumbo Linux GTK4 / libadwaita desktop application entrypoint.
//!
//! Launches the main NeoMumble-styled workspace window with native
//! `StatusNotifierItem` tray integration and close-to-tray lifecycle.

use adw::prelude::*;
use libadwaita as adw;

const APP_ID: &str = "io.github.mumboorg.mumbo.linux";

fn main() -> adw::gtk::glib::ExitCode {
    let app = adw::Application::builder().application_id(APP_ID).build();

    app.connect_activate(|app| {
        if let Some(existing) = app.windows().into_iter().next() {
            existing.set_visible(true);
            existing.present();
            return;
        }
        mumbo_linux::views::build_main_window(app);
    });
    app.run()
}
