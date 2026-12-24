# Mumbo Shared Rust Core (`core/`)

Lean desktop-only Rust workspace backing **Windows and Linux** (`#32-D1=A`):

- **Linux (`clients/linux`)** — native Cargo path dependencies (`mumbo-core`, `mumbo-voice`, zero FFI overhead)
- **Windows (`clients/windows`)** — C ABI (`cdylib` / `staticlib`) consumed via P/Invoke from C# WinUI 3

> **Platform Ownership Boundary:** Apple (`clients/apple/`), Android (`clients/android/`), and Web (`clients/web/`) do **not** depend on or cross-compile `core/`. They use their native Swift, Kotlin, and TypeScript modules with official LiveKit SDKs, kept contract-aligned via `protocol/openapi.yaml`, `protocol/mcp.yaml`, and cross-platform golden JSON fixtures (`#32-D2=A`, `#307`). See [`docs/architecture/cross-platform-parity-and-livekit-fork.md`](../docs/architecture/cross-platform-parity-and-livekit-fork.md) for the full boundary and OS exemption policy.

## Crates

- `crates/mumbo-core` — Control-plane DTOs aligned with `protocol/openapi.yaml`, deterministic channel tree builder/filter/flatten, reconnect backoff, `mumbo.channel.switch` RPC validation, recovery & VAD helpers, canonical **Client MCP Debug Bridge** (`src/mcp.rs`, `src/mcp_http.rs`, `src/bin/mumbo-client-mcp.rs`), and C FFI boundary (`mumbo_core_*`).
- `crates/mumbo-voice` — Shared desktop voice transport abstraction, reconnection state machine, QoS reporting, E2EE key management, device selection, and offline mock, plus optional `livekit` Cargo feature wrapping LiveKit Rust SDK (`0.15`) and C FFI boundary (`mumbo_voice_*`).

UI code, platform audio sessions (`AVAudioEngine`, `AUv3`, `AudioSwitchHandler`, `WASAPI`, `PipeWire`), OS integration (`ActivityKit`, `Handoff`, trays, global hotkeys, TTS), and server control-plane logic stay **outside** `core/`.

## MCP Debug Bridge CLI

```bash
cargo run --manifest-path core/Cargo.toml --bin mumbo-client-mcp -- --platform desktop --stdio
cargo run --manifest-path core/Cargo.toml --bin mumbo-client-mcp -- --platform linux --http 127.0.0.1:8082
```

## Verification

```bash
cd core
cargo fmt --check
cargo clippy -- -D warnings
cargo test
```
