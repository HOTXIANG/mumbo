# Mumbo Windows Client

Native Windows desktop client built with **C# / WinUI 3** (Windows App SDK), backed by the shared Rust core library **`core/mumbo-core`** over a C ABI FFI boundary.

## Status

Scaffold & architecture baseline (M0). Solution files (`.sln`/`.csproj`) and generated C bindings (`cbindgen` / `csbindgen`) are scheduled for M3 — see [ARCHITECTURE.md](ARCHITECTURE.md).

## Key Dependencies

- **.NET 8+ / Windows App SDK (WinUI 3)** for native Fluent Design UI, acrylic/mica surfaces, system tray, and global PTT hotkeys.
- **`core/mumbo-core`** (`cdylib` / `staticlib`) for channel tree construction, protocol types, control-plane client logic, and the C-ABI MCP debug bridge (`mumbo_core_mcp_create`, `mumbo_core_mcp_handle_json`, `mumbo_core_free_string`, `mumbo_core_mcp_destroy`).
- **LiveKit Rust SDK** (inside a future `core/mumbo-voice` crate) or **LiveKit C++/WebRTC** behind the same FFI boundary for real-time audio.
