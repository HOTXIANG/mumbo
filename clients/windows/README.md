# Mumbo Windows Client

Native Windows desktop client built with **C# / WinUI 3** (Windows App SDK), backed by the shared Rust core library **`core/crates/mumbo-core`** over a C ABI FFI boundary.

## Architecture & Layout

```text
clients/windows/
├── Mumbo.sln                       # Visual Studio / dotnet solution
├── src/
│   ├── Mumbo.Core/                 # Cross-platform .NET 8 library (DTOs, FFI, API client, SessionStore)
│   └── Mumbo.Windows/              # WinUI 3 desktop app (Mica, TreeView, Win32 PTT hotkeys)
└── tests/
    └── Mumbo.Core.Tests/           # xUnit tests verifying DTOs, Rust FFI, HTTP client, and session lifecycle
```

See [ARCHITECTURE.md](ARCHITECTURE.md) for the process/FFI diagram and memory ownership rules.

## Prerequisites

- **Rust toolchain** (`rustup` stable) to build `core/crates/mumbo-core` (`mumbo_core.dll`).
- **.NET 8 SDK** (`dotnet --version`).
- **Windows 10 (19041+) or Windows 11** with Windows App SDK support to build and run `Mumbo.Windows`.

## Build & Test

### 1. Build the shared Rust core (`mumbo_core.dll`)

```powershell
cd core
cargo build --release -p mumbo-core
```

The C ABI header is checked in at `core/crates/mumbo-core/include/mumbo_core.h`.

### 2. Run `Mumbo.Core.Tests`

Both `Mumbo.Core.Tests.csproj` and `Mumbo.Windows.csproj` automatically copy `core/target/release/mumbo_core.dll` (or `libmumbo_core.so` on Linux) when present:

```powershell
dotnet test clients/windows/tests/Mumbo.Core.Tests/Mumbo.Core.Tests.csproj -c Release
```

### 3. Build & run the WinUI 3 client

```powershell
dotnet build clients/windows/src/Mumbo.Windows/Mumbo.Windows.csproj -c Release -p:Platform=x64
```

## FFI Memory Ownership Rules

- `mumbo_core_version()` returns a static NUL-terminated UTF-8 pointer — **never free it**.
- All heap-allocated pointers returned by Rust (`mumbo_core_build_channel_tree_json`, `mumbo_core_flatten_channel_tree_json`, `mumbo_core_mcp_handle_json`) are released exclusively via `mumbo_core_free_string()` inside `MumboCoreNative` (never `Marshal.FreeCoTaskMem` or `CoTaskMemFree`).

## Key Dependencies

- **.NET 8+ / Windows App SDK (WinUI 3)** for native Fluent Design UI, acrylic/mica surfaces, system tray, and global PTT hotkeys.
- **`core/mumbo-core`** (`cdylib` / `staticlib`) for channel tree construction, protocol types, control-plane client logic, and the C-ABI MCP debug bridge (`mumbo_core_mcp_create`, `mumbo_core_mcp_handle_json`, `mumbo_core_free_string`, `mumbo_core_mcp_destroy`).
- **LiveKit Rust SDK** (inside a future `core/mumbo-voice` crate) or **LiveKit C++/WebRTC** behind the same FFI boundary for real-time audio.

## Status & Next Steps

- Implemented: OpenAPI-aligned DTOs, Rust C-ABI P/Invoke wrapper, typed `MumboApiClient`, decoupled `IVoiceTransport` + `MockVoiceTransport`, `MumboSessionStore`, WinUI 3 channel-tree workspace with Mica backdrop, JSON bookmark persistence, and Win32 `RegisterHotKey` PTT helper.
- Follow-up: Wire the C-ABI MCP bridge (`mumbo_core_mcp_*`) into `MumboCoreNative`, link the LiveKit Rust voice adapter (`core/mumbo-voice`) behind `IVoiceTransport` for live WebRTC audio, and add WASAPI device selection / VST3 & CLAP audio rack slots (M4).
