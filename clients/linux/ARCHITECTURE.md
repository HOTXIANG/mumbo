# Mumbo Linux Architecture

## Stack

- **Language**: Rust (shares `core/crates/mumbo-core` directly as a Cargo path dependency)
- **UI**: GTK4 (`v4_12`) + libadwaita (`v1_4`) using `AdwNavigationSplitView` for adaptive desktop/mobile Linux layouts (feature-gated behind `gui`)
- **Concurrency**: Background `std::thread` workers send immutable `SessionSnapshot` updates over `std::sync::mpsc`, applied on the GTK main loop via `glib::timeout_add_local`
- **Control Plane Client**: `MumboApiClient` over a pluggable `HttpTransport` trait (zero-dependency `StdHttpTransport` for `http://`)
- **Voice/Media**: Pluggable `VoiceTransport` trait with offline `MockVoiceTransport` (ready for LiveKit Rust SDK `livekit = "0.7"`)
- **Audio Stack (planned)**: PipeWire native integration (with PulseAudio/ALSA fallback via PipeWire compatibility)

## Architecture

```mermaid
flowchart TD
    GTK["GTK4 / libadwaita UI (MainContext)"] -->|mpsc / worker thread| STATE["MumboSessionState"]
    STATE --> CORE["mumbo-core (DTOs & Channel Tree)"]
    STATE --> API["MumboApiClient (HttpTransport)"]
    STATE --> VOICE["VoiceTransport (Mock / future LiveKit SDK)"]
    API --> CP["Mumbo Go Control Plane"]
    VOICE --> SFU["LiveKit SFU"]
```

## Crate Layout

```text
clients/linux/
├── Cargo.toml           # Standalone crate; depends on ../../core/crates/mumbo-core + optional gtk4/libadwaita
└── src/
    ├── lib.rs           # Headless exports (api, state, voice) + #[cfg(feature = "gui")] views
    ├── api.rs           # HttpTransport trait, StdHttpTransport, MumboApiClient
    ├── voice.rs         # VoiceTransport trait, MockVoiceTransport, ParticipantState
    ├── state.rs         # MumboSessionState, ServerBookmark, ancestor-preserving search
    ├── views.rs         # GTK4 / libadwaita AdwNavigationSplitView UI & debug MCP bridge
    └── main.rs          # AdwApplication setup (required-features = ["gui"])
```

## Key Design Decisions

1. **Zero FFI Overhead**: Linux consumes `mumbo-core` as a native Rust crate, guaranteeing exact DTO/tree parity with Windows.
2. **CI Independence**: `clients/linux` stays outside `core/Cargo.toml` so `rust-core` remains fast and GTK-free on Ubuntu and Windows. Headless logic (`api`, `state`, `voice`) compiles and passes unit tests with `--no-default-features` even on macOS/Windows without GTK4 installed.
3. **Offline Testability**: Both `HttpTransport` and `VoiceTransport` are traits, allowing fast deterministic unit tests alongside a loopback TCP integration test.
4. **Wayland-first**: Future desktop integrations (notifications, background status, PTT) will use XDG Desktop Portals (`GlobalShortcuts`).
5. **AI-Native Debug Bridge**: Debug GUI builds start `mumbo_core::mcp::ClientMcpServer` over `mumbo_core::mcp_http::spawn_loopback_http_bridge` bound strictly to loopback (`127.0.0.1:8082` by default, configurable via `MUMBO_CLIENT_MCP_ADDR`).
