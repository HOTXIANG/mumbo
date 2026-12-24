# Mumbo Linux Architecture

## Stack

- **Language**: Rust (shares `core/crates/mumbo-core` directly as a Cargo dependency)
- **UI**: GTK4 + libadwaita (`AdwNavigationSplitView` for adaptive desktop/mobile Linux layouts)
- **Runtime**: `tokio` background runtime bridged to `glib::MainContext` channels for UI state updates
- **Voice/Media**: LiveKit Rust SDK (`livekit`)
- **Audio Stack**: PipeWire native integration (with PulseAudio/ALSA fallback via PipeWire compatibility)

## Architecture

```mermaid
flowchart TD
    GTK["GTK4 / libadwaita UI (MainContext)"] -->|mpsc / channel| RT["Tokio Async Runtime"]
    RT --> CORE["mumbo-core (Channel Tree & DTOs)"]
    RT --> LK["LiveKit Rust SDK"]
    CORE --> CP["Mumbo Go Control Plane"]
    LK --> SFU["LiveKit SFU"]
```

## Planned Crate Layout

```text
clients/linux/
├── Cargo.toml           # Depends on ../../core/crates/mumbo-core, gtk4, libadwaita, tokio, livekit
└── src/
    ├── main.rs          # AdwApplication setup & action registration
    ├── state.rs         # Session state bridged from tokio to glib
    ├── views/           # Server list, ChannelTreeView, Mute/Deafen header bar
    └── voice.rs         # VoiceTransport backed by LiveKit Rust SDK
```

## Key Design Decisions

1. **Zero FFI Overhead**: Linux consumes `mumbo-core` as a native Rust crate, guaranteeing exact DTO/tree parity with Windows.
2. **Wayland-first**: Use XDG Desktop Portals for notifications, background status, and future global shortcuts (PTT via `GlobalShortcuts` portal).
3. **CI Independence**: `clients/linux` stays outside `core/Cargo.toml` until GTK4 system libraries are added to CI, keeping `core/` fast and cross-platform on Ubuntu & Windows.
4. **AI-Native Debug Bridge**: Debug builds embed `mumbo_core::mcp::ClientMcpServer` with `mumbo_core::mcp_http::spawn_loopback_http_bridge("127.0.0.1:8082", ...)` and a `ClientActionHandler` forwarding updates onto the GTK4 `glib::MainContext`.
