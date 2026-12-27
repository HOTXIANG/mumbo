# AI-Native Development & MCP Debugging Guide

Mumbo implements native **Model Context Protocol (MCP `2025-03-26`, JSON-RPC 2.0)** support across both the Go control plane (`server/`) and all client platforms so AI agents can inspect, control, and debug the entire voice platform end-to-end.

Canonical specification: [`../protocol/mcp.yaml`](../protocol/mcp.yaml) · Architecture decision: [`adr/0003-ai-native-mcp.md`](adr/0003-ai-native-mcp.md)

### Current Coverage Summary

| Surface | Tools | Resources | Prompts | Feature Gate |
| --- | --- | --- | --- | --- |
| Control plane (`mumbo-server`) | **48** (13 core + 33 admin + 2 debug) | **9** (5 base + 4 admin) | **5** | `MUMBO_MCP_ADMIN_TOOLS` (default `false`, fail-closed), `MUMBO_MCP_DEBUG_TOOLS` (default `true` in dev; set `false` in production) |
| Client debug bridge (`core`, `apple`, `web`, `linux`, `windows`, `android`) | **19** canonical (+4 optional connected / Apple DAW rack tools) | **7** | **2** | Debug builds only, loopback-only (`127.0.0.1` / `localhost` / `::1`) |

---

## 1. Pre-Configured MCP Servers (`.mcp.json`)

The repository root includes a secret-free [`.mcp.json`](../.mcp.json) registering four ready-to-use servers:

| Name | Transport | Description |
| --- | --- | --- |
| `mumbo-server` | Streamable HTTP (`http://127.0.0.1:8080/mcp`) | Connects to a running `make dev-server` instance |
| `mumbo-server-stdio` | stdio (`go run ./cmd/mumbo-server --mcp-stdio`) | Embedded control-plane MCP server for offline debugging |
| `mumbo-client-desktop` | stdio (`cargo run ... --bin mumbo-client-mcp -- --stdio`) | Shared Rust desktop client MCP debug bridge |
| `mumbo-client-apple` | stdio (`swift run ... MumboAppleMCP --stdio`) | Native Swift Apple client MCP debug bridge |

---

## 2. Quick Start Commands

```bash
# Control plane HTTP server (includes POST/DELETE /mcp by default)
make dev-server

# Control plane MCP over stdio (no listening port required)
make dev-mcp-stdio

# Remote HTTP -> stdio proxy (useful for MCP clients that only speak stdio)
cd server && go run ./cmd/mumbo-mcp --target http://127.0.0.1:8080/mcp

# Rust desktop client MCP debug bridge (stdio or loopback HTTP)
make dev-desktop-mcp
cargo run --manifest-path core/Cargo.toml --bin mumbo-client-mcp -- --platform linux --http 127.0.0.1:8082

# Apple Swift client MCP debug bridge (stdio or loopback HTTP, optionally connected to mumbo-server)
make dev-apple-mcp
swift run --package-path clients/apple MumboAppleMCP --server-url http://127.0.0.1:8080 --http 8081

# Unified AI-agent full-feature MCP E2E suite (server HTTP/stdio + Rust desktop + Web + Apple)
make test-mcp-agent
# Or skip Apple Swift build (matches Linux CI):
python3 -B scripts/mcp_agent_e2e.py --skip-apple --json-report /tmp/mcp-e2e.json
```

---

## 3. Common AI-Agent Debugging Playbooks

### Playbook A: Verify Control Plane & Webhook Presence Offline
1. Call `server_info` to confirm `livekit_url`, `channel_count`, `active_rooms`, and `mcp.debug_tools`.
2. Call `create_channel` with `name: "Voice Lab"` under `root`.
3. Call `mint_join_token` for that channel and identity `"alice"`.
4. Call `simulate_webhook` with `event: "participant_joined"`, the channel's `room_name`, and `participant_identity: "alice"`.
5. Call `list_presence` and `list_events` to confirm presence reconciliation and verify that raw JWTs never appear in logs.
6. Call `reset_dev_state` when finished to restore a clean `root`-only tree.

### Playbook B: Debug Apple / Desktop Client Tree & Audio State Offline
1. Call `client_sync_channels` with a nested channel list (including edge cases like identical positions or orphan `parent_id`).
2. Call `client_get_channel_tree` and verify deterministic sorting.
3. Call `client_select_channel` and `client_simulate_participant` with `talking_state: "talking"`.
4. Call `client_set_audio_state` with `muted: false, deafened: true` and assert `is_muted === true`.
5. Read `mumbo-client://state` and `mumbo-client://events` resources to review transitions.

### Playbook C: Cross-Platform Client Bridges
- **Apple (`clients/apple`)**: `MumboApp` embeds `MumboClientMCPServer` + `MumboClientMCPHTTPBridge` (loopback `127.0.0.1:8081` in `#if DEBUG`, configurable via `MUMBO_APPLE_MCP_PORT`, opt-out via `MUMBO_APPLE_MCP_DISABLED=1`) backed by `MumboSessionController` and `LiveAudioRackMCPAdapter` for optional DAW rack tools (`client_get_audio_rack`, `client_configure_audio_rack`).
- **Linux (`clients/linux`)**: `src/mcp_bridge.rs` wraps `mumbo_core::mcp::ClientMcpServer` and `mumbo_core::mcp_http::spawn_loopback_http_bridge` (port `8082` in debug builds) with a `ClientActionHandler` forwarding onto the GTK4 `glib::MainContext`.
- **Windows (`clients/windows`)**: `MumboClientMcpBridge.cs` calls `CreateMcpHandle`, `HandleMcpJson`, and `DestroyMcpHandle` on `MumboCoreNative` against `mumbo_core.dll`, marshaling UI updates onto `DispatcherQueue`.
- **Android (`clients/android`)**: `core-mcp` provides `ClientMcpBridge` + `LoopbackMcpHttpServer` on `127.0.0.1:8083` (debug-only), exposed to host AI agents with:
  ```bash
  adb forward tcp:8083 tcp:8083
  ```
- **Web (`clients/web`)**: Call `bridge.attachGlobalDebugBridge()` in dev builds so browser DevTools and AI browser agents can invoke `window.__MUMBO_MCP__.handleRequest(...)` directly, and use `MumboServerMCPClient` to talk to `mumbo-server` `/mcp`.

---

## 4. Security Rules

- Never set `MUMBO_MCP_DEBUG_TOOLS=true` or `MUMBO_MCP_ADMIN_TOOLS=true` in untrusted production deployments (`MUMBO_MCP_ADMIN_TOOLS` defaults to `false`, fail-closed).
- Set `MUMBO_MCP_AUTH_TOKEN` to use `/mcp` from another host, a container host, or through a reverse proxy. Without it, `/mcp` answers only direct requests from the same machine (`401` otherwise).
- Never log or return `LIVEKIT_API_SECRET`, `MUMBO_MCP_AUTH_TOKEN`, `MUMBO_ADMIN_BOOTSTRAP_TOKEN`, S3 credentials, Ingress stream keys, or raw minted JWTs inside diagnostic event buffers, audit logs, or redacted config outputs.
- Keep client MCP debug bridges bound strictly to loopback (`127.0.0.1`, `localhost`, or `::1`) and disabled in store/production release builds.
