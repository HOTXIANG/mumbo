# Mumbo Linux Client

Native Linux desktop client built with **Rust**, **GTK4 / libadwaita**, and the shared **`core/crates/mumbo-core`** crate (zero FFI overhead).

## Architecture & Layout

```text
clients/linux/
├── Cargo.toml            # Standalone crate (kept out of core/Cargo.toml so core stays GTK-free)
└── src/
    ├── lib.rs            # Headless exports (api, state, voice) + feature-gated gui module (views)
    ├── api.rs            # HttpTransport trait, StdHttpTransport (http://), typed MumboApiClient
    ├── voice.rs          # VoiceTransport trait & offline MockVoiceTransport
    ├── state.rs          # MumboSessionState (mumbo-core tree/flatten, search, bookmarks, toasts)
    ├── views.rs          # GTK4 / libadwaita AdwNavigationSplitView UI (feature = "gui")
    └── main.rs           # AdwApplication entrypoint (org.mumbo.LinuxClient)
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

## Key Dependencies

- **`core/crates/mumbo-core`** (Cargo path dependency, zero FFI overhead) — OpenAPI-aligned DTOs, deterministic channel tree builder/flattener, and client MCP debug bridge.
- **GTK4 (`gtk4 = "0.9"`, feature `v4_12`) + libadwaita (`libadwaita = "0.7"`, feature `v1_4`)** — adaptive GNOME/Wayland-native UI behind the `gui` feature flag.
- **`std::net` HTTP transport** — zero-extra-dependency `http://` client behind the pluggable `HttpTransport` trait for local dev and fast CI.

## Status & Next Steps

- Implemented: Standalone Cargo crate reusing `mumbo-core`, typed `MumboApiClient` covering all control-plane endpoints (`healthz`, `server`, `channels`, `token`, `presence`), decoupled `VoiceTransport` trait + offline `MockVoiceTransport`, `MumboSessionState` with ancestor-preserving search and bookmark management, GTK4/libadwaita `AdwNavigationSplitView` UI shell, and offline unit + loopback integration tests.
- Follow-up: Wire LiveKit Rust SDK (`livekit = "0.7"`) behind `VoiceTransport` for live WebRTC/SFU audio, add a TLS-capable `HttpTransport` (for `https://` control planes), wire PipeWire device selection, XDG Desktop Portal `GlobalShortcuts` PTT, and LV2/CLAP plugin rack support (M4).
