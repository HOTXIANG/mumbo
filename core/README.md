# Mumbo Shared Rust Core (`core/`)

Shared desktop library backing:

- **Linux (`clients/linux`)** — native Cargo path dependency (zero FFI overhead)
- **Windows (`clients/windows`)** — C ABI (`cdylib` / `staticlib`) consumed via P/Invoke from C# WinUI 3

## Crates

- `crates/mumbo-core` — Control-plane DTOs aligned with `protocol/openapi.yaml`, deterministic channel tree builder, canonical **Client MCP Debug Bridge** (`src/mcp.rs`, `src/mcp_http.rs`, `src/bin/mumbo-client-mcp.rs`), and C FFI boundary (`mumbo_core_version`, `mumbo_core_build_channel_tree_json`, `mumbo_core_free_string`, `mumbo_core_mcp_create`, `mumbo_core_mcp_handle_json`, `mumbo_core_mcp_destroy`).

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
