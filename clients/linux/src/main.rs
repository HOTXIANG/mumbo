//! Mumbo Linux GTK4 / libadwaita desktop application entrypoint.

use adw::prelude::*;
use libadwaita as adw;

const APP_ID: &str = "cn.hotxiang.mumbo.linux";

fn main() -> adw::gtk::glib::ExitCode {
    let app = adw::Application::builder().application_id(APP_ID).build();

    app.connect_activate(mumbo_linux::views::build_main_window);
    app.run()
}
