# Mumbo Linux Client

Native Linux desktop client built with **Rust**, **GTK4 / libadwaita**, and the **LiveKit Rust SDK** (`livekit` crate), sharing channel-tree and protocol logic directly with **`core/mumbo-core`**.

## Status

Scaffold & architecture baseline (M0). The GTK4 binary crate (`clients/linux/Cargo.toml`) is scheduled for M3 once `core/mumbo-core` API stabilizes — see [ARCHITECTURE.md](ARCHITECTURE.md).

## Key Dependencies

- **`core/mumbo-core`** (workspace path dependency, zero FFI overhead, including `mumbo_core::mcp` and `mumbo_core::mcp_http` debug bridge)
- **GTK4 + libadwaita** (`gtk4-rs`, `libadwaita`) for adaptive GNOME/Wayland-native UI
- **LiveKit Rust SDK** for WebRTC/SFU audio rooms
- **PipeWire** for low-latency audio routing and future LV2 / CLAP plugin rack integration
