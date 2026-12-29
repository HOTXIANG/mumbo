# Mumbo Linux Client

Native Linux desktop client built with **Rust**, **GTK4 / libadwaita**, and the shared **`core/crates/mumbo-core`** crate (zero FFI overhead).

## Architecture & Layout

```text
clients/linux/
├── Cargo.toml            # Standalone crate (kept out of core/Cargo.toml so core stays GTK-free)
└── src/
    ├── lib.rs            # Headless exports (api, state, voice) + feature-gated gui module (views)
    ├── api.rs            # HttpTransport, StdHttpTransport, SSE /api/v1/events client & parser
    ├── voice.rs          # VoiceTransport trait, MockVoiceTransport & livekit-voice DesktopVoiceAdapter
    ├── state.rs          # MumboSessionState (mumbo-core tree/flatten, SSE sync, search, bookmarks, toasts)
    ├── message_alerts.rs # Rules and wording for mention / DM system notifications
    ├── mcp_bridge.rs     # Zero-new-dep ClientMcpServer adapter & sanitized voice state snapshot
    ├── views.rs          # GTK4 / libadwaita AdwNavigationSplitView UI + SSE background sync (feature = "gui")
    └── main.rs           # AdwApplication entrypoint (io.github.mumboorg.mumbo.linux)
```

See [ARCHITECTURE.md](ARCHITECTURE.md) for the process diagram, threading model, and roadmap.

## Prerequisites

- **Rust toolchain** (`rustup` stable, edition 2021).
- For the native GUI (`default` feature `gui` / `--features gui`), **GTK >= 4.12** (`gtk4` feature `v4_12`) and **libadwaita >= 1.4** (`libadwaita` feature `v1_4`) are required (see `Cargo.toml`):
  - **Ubuntu 24.04+ / Debian**: `sudo apt-get install libgtk-4-dev libadwaita-1-dev pkg-config`
  - **Fedora**: `sudo dnf install gtk4-devel libadwaita-devel pkgconf-pkg-config`
  - **Arch**: `sudo pacman -S gtk4 libadwaita pkgconf`
  - **Note**: Ubuntu 22.04 LTS ships GTK 4.6 and libadwaita 1.1, which are too old for `--features gui`. Use Ubuntu 24.04+ (or an equivalent newer distro) for GUI builds, or pass `--no-default-features` for headless builds and tests without GTK4/libadwaita.

## Build & Test

### Headless Core & Offline Tests (works on macOS, Linux, and Windows without GTK4)

```bash
cd clients/linux
cargo fmt --check
cargo clippy --no-default-features --all-targets -- -D warnings
cargo test --no-default-features
```

### Full GTK4 / libadwaita Client (Linux)

```bash
cd clients/linux
cargo clippy --all-targets -- -D warnings
cargo build
cargo test
cargo run
```

In debug builds, the app spawns the loopback-only MCP debug bridge (`mumbo_core::mcp_http::spawn_loopback_http_bridge`) on `127.0.0.1:8082` (override via `MUMBO_CLIENT_MCP_ADDR`).

### System Notifications

Mentions and direct messages raise desktop notifications through `gio::Notification` (GLib picks the desktop portal, GNOME Shell, or `org.freedesktop.Notifications`). Without a notification service nothing is shown and nothing fails.

GNOME Shell only shows notifications from apps with an installed desktop entry, so install it once, with `mumbo-linux` on your `PATH`:

```bash
install -Dm644 clients/linux/packaging/io.github.mumboorg.mumbo.linux.desktop \
  ~/.local/share/applications/io.github.mumboorg.mumbo.linux.desktop
install -Dm644 docs/ui-reference/neomumble/assets/logo-purple-glass.png \
  ~/.local/share/icons/hicolor/512x512/apps/io.github.mumboorg.mumbo.linux.png
```

### Optional Real LiveKit Voice Backend (`--features livekit-voice`)

Enabling `--features livekit-voice` switches `DesktopVoiceAdapter` from the offline mock to `mumbo_voice::livekit_adapter::LiveKitVoiceAdapter` (backed by the LiveKit Rust SDK `livekit` crate / `libwebrtc`).

Default builds (`cargo test --no-default-features` and `cargo build` without `livekit-voice`) do **not** pull in `libwebrtc` or audio device libraries.

The rolling preview package is built with this feature, which also enables RNNoise noise suppression. Compiling it needs clang 21 or newer (`CC=clang-21 CXX=clang++-21`).

System prerequisites for Linux builds with `--features livekit-voice`:

- **Audio & TLS/build toolchain (voice-only runtime):**
  - **Ubuntu 24.04+ / Debian**: `sudo apt-get install -y libasound2-dev libpulse-dev libssl-dev cmake clang pkg-config`
  - **Fedora**: `sudo dnf install alsa-lib-devel pulseaudio-libs-devel openssl-devel cmake clang pkgconf-pkg-config`
  - **Arch**: `sudo pacman -S alsa-lib libpulse openssl cmake clang pkgconf`
- **Additional X11/DRM/GBM libraries required by `libwebrtc` desktop capture/rendering paths** (when linking full `livekit`/`libwebrtc` prebuilts or enabling future screen-share features):
  - **Ubuntu 24.04+ / Debian**: `sudo apt-get install -y libxfixes-dev libxdamage-dev libxrandr-dev libxcomposite-dev libgbm-dev libdrm-dev`
  - **Fedora**: `sudo dnf install libXfixes-devel libXdamage-devel libXrandr-devel libXcomposite-devel mesa-libgbm-devel libdrm-devel`
  - **Arch**: `sudo pacman -S libxfixes libxdamage libxrandr libxcomposite mesa libdrm`

```bash
cd clients/linux
cargo check --features livekit-voice
cargo build --features livekit-voice
```

> **Audio lifecycle guarantee:** `DesktopVoiceAdapter::new()` performs zero microphone or speaker initialization on cold start. Speaker playout is acquired lazily only after a remote audio track is subscribed, microphone capture starts only when transmitting is enabled inside a connected room, and `disconnect()` stops recording and cancels all remote `NativeAudioStream` tasks.

## Key Dependencies

- **`core/crates/mumbo-core`** (Cargo path dependency, zero FFI overhead) — OpenAPI-aligned DTOs, deterministic channel tree builder/flattener, and client MCP debug bridge.
- **GTK4 (`gtk4 = "0.9"`, feature `v4_12`) + libadwaita (`libadwaita = "0.7"`, feature `v1_4`)** — adaptive GNOME/Wayland-native UI behind the `gui` feature flag.
- **`std::net` HTTP transport** — zero-extra-dependency `http://` client behind the pluggable `HttpTransport` trait for local dev and fast CI.

## Status & Next Steps

- Implemented: Standalone Cargo crate reusing `mumbo-core`, typed `MumboApiClient` covering all control-plane endpoints (`healthz`, `server`, `channels`, `token`, `presence`) plus streaming `GET /api/v1/events` SSE parsing/reconnect/fallback polling (`channel_created`, `channel_updated`, `channel_deleted`, `presence_updated`, `lag`), decoupled `VoiceTransport` trait with offline `MockVoiceTransport` and feature-gated `livekit-voice` `DesktopVoiceAdapter` wrapping `mumbo_voice::livekit_adapter::LiveKitVoiceAdapter`, `MumboSessionState` with incremental SSE updates, ancestor-preserving search and bookmark management, sanitized MCP voice snapshot helper, GTK4/libadwaita `AdwNavigationSplitView` UI shell, and offline unit + loopback integration tests.
- Follow-up: Add a TLS-capable `HttpTransport`/`SseTransport` (for `https://` control planes), wire PipeWire device selection, XDG Desktop Portal `GlobalShortcuts` PTT, and LV2/CLAP plugin rack support (M4).
