fn main() {
    println!("cargo:rerun-if-changed=build.rs");

    // `webrtc-sys` (pulled in by the optional `livekit` feature) compiles
    // Linux `DesktopCapturer` against `glib-2.0`, `gobject-2.0`, and `gio-2.0`
    // headers with `pkg_config::Config::cargo_metadata(false)` without emitting
    // link directives. Standalone `cdylib` builds (`libmumbo_voice.so`) must
    // link these libraries explicitly after `libwebrtc.a` so `dlopen` resolves
    // symbols such as `g_variant_get`.
    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let has_livekit = std::env::var_os("CARGO_FEATURE_LIVEKIT").is_some();
    if target_os == "linux" && has_livekit {
        for lib in ["gio-2.0", "gobject-2.0", "glib-2.0"] {
            println!("cargo:rustc-link-lib=dylib={lib}");
            println!("cargo:rustc-link-arg-cdylib=-l{lib}");
        }
    }
}
