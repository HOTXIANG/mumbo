# Mumbo Windows Architecture

## Stack

- **UI Shell**: C# / WinUI 3 (Windows App SDK, Fluent Design, Mica backdrop)
- **Shared Core**: Rust `core/crates/mumbo-core` exposed via `extern "C"` ABI (with `mumbo_core_free_string` memory ownership rules)
- **Audio / Media**: LiveKit Rust SDK (`livekit` crate) wrapped in the native core library so Windows and Linux share the same voice transport logic
- **Global Input & Audio**: Win32 `RegisterHotKey` / Raw Input for PTT; WASAPI device enumeration and future VST3 / CLAP plugin host slots mirroring Apple's DAW-style audio rack

## Process & FFI Boundary

```mermaid
flowchart LR
    UI["WinUI 3 (C# / MVVM)"] -->|P/Invoke C ABI| FFI["mumbo-core C FFI"]
    FFI --> CORE["Rust Core (Channel Tree, API DTOs)"]
    FFI --> VOICE["Rust Voice Adapter (LiveKit SDK)"]
    CORE --> CP["Mumbo Go Control Plane"]
    VOICE --> SFU["LiveKit SFU"]
```

## Memory & Threading Rules

1. Rust owns heap allocations returned to C#; callers release strings with `mumbo_core_free_string` (never `CoTaskMemFree` or `free`).
2. Asynchronous callbacks dispatch back onto the WinUI 3 `DispatcherQueue`.
3. Every FFI function accepts explicit length/null checks and returns structured error codes or JSON error envelopes.
4. Debug builds expose the canonical Client MCP Debug Bridge (`protocol/mcp.yaml`) via `mumbo_core_mcp_create`, `mumbo_core_mcp_handle_json`, and `mumbo_core_mcp_destroy`, marshaling UI state updates onto `DispatcherQueue`.
