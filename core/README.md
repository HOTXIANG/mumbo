# Mumbo Shared Rust Core (`core/`)

Shared desktop library backing:

- **Linux (`clients/linux`)** — native Cargo path dependency (zero FFI overhead)
- **Windows (`clients/windows`)** — C ABI (`cdylib` / `staticlib`) consumed via P/Invoke from C# WinUI 3

## Crates

- `crates/mumbo-core` — Control-plane DTOs aligned with `protocol/openapi.yaml`, deterministic channel tree builder, and C FFI boundary (`mumbo_core_version`, `mumbo_core_build_channel_tree_json`, `mumbo_core_free_string`).

## Verification

```bash
cd core
cargo fmt --check
cargo clippy -- -D warnings
cargo test
```
