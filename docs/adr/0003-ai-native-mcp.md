# ADR 0003: AI-Native MCP Architecture for Server and Clients

- **Status**: Accepted
- **Date**: 2026-12-24

## Context

Mumbo spans a Go control plane (`server/`), LiveKit SFU integration, a shared Rust desktop core (`core/crates/mumbo-core`), and native/web clients (`clients/apple`, `clients/android`, `clients/windows`, `clients/linux`, `clients/web`). AI coding agents developing, testing, and debugging the platform previously had to combine ad-hoc `curl` commands, manual log inspection, and platform-specific mocks without a uniform introspection or control protocol.

## Decision

1. **Dual-plane Model Context Protocol (MCP `2025-03-26`)**:
   - **Control Plane (`mumbo-server`)** exposes a native Streamable HTTP endpoint at `/mcp` (`POST` and `DELETE`) and an embedded `--mcp-stdio` mode (plus `cmd/mumbo-mcp` proxy/standalone CLI).
   - **Clients** share a single canonical **Client MCP Debug Bridge** contract (`protocol/mcp.yaml`) with 10 core tools, 4 resources, and 2 prompts implemented across:
     - `core/crates/mumbo-core` (`mcp`, `mcp_http`, `mumbo-client-mcp`, and C-ABI FFI `mumbo_core_mcp_*`) for Linux and Windows.
     - `clients/apple` (`MumboSessionController`, `MumboClientMCPServer`, `MumboClientMCPHTTPBridge` via `Network.framework`, and `MumboAppleMCP`).
     - `clients/web` (`MumboServerMCPClient` and `MumboWebClientMCPBridge` attached at `globalThis.__MUMBO_MCP__`).
     - `clients/android/core-mcp` (architecture contract for debug-only loopback bridge via `adb forward`).
2. **Zero New Third-Party Dependencies**:
   - Every MCP layer is built strictly on platform standard libraries (`net/http` in Go, `std::net` + existing `serde`/`serde_json` in Rust, `Foundation` + `Network.framework` in Swift, zero-dependency TypeScript on Web) so offline CI remains fast and deterministic across macOS, Ubuntu, and Windows.
3. **Security Defaults**:
   - Server `/mcp` rejects non-loopback `Origin` headers (`403`) and supports optional `Authorization: Bearer <MUMBO_MCP_AUTH_TOKEN>` (`401`).
   - Debug-mutating server tools (`simulate_webhook`, `reset_dev_state`) are gated behind `MUMBO_MCP_DEBUG_TOOLS`.
   - `LIVEKIT_API_SECRET`, `MUMBO_MCP_AUTH_TOKEN`, and raw minted JWT tokens are never exposed in MCP responses or diagnostic event ring buffers.
   - Client debug bridges bind strictly to loopback (`127.0.0.1` / `localhost` / `::1`) and are intended strictly for debug/developer builds.
   - Stdio transports keep `stdout` pure JSON-RPC 2.0 and send all logs strictly to `stderr`.

## Consequences

- AI agents can inspect channel trees, presence, events, mint test tokens, simulate webhooks, manipulate client mute/deafen state, and simulate participants uniformly across server and clients without platform-specific scraping.
- New client platforms (Android, Linux, Windows) inherit a stable, tested protocol contract and shared Rust FFI primitives out of the box.
- Maintainers keep `protocol/mcp.yaml`, `protocol/openapi.yaml`, `server/internal/mcp`, `core/crates/mumbo-core/src/mcp.rs`, `clients/apple/Sources/MumboCore`, and `clients/web/src/mcp.ts` synchronized when adding new tools or resources.
