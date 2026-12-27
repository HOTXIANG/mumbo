# AI-Native Development & MCP Debugging Guide

Mumbo implements native **Model Context Protocol (MCP `2025-03-26`, JSON-RPC 2.0)** support across both the Go control plane (`server/`) and all client platforms so AI agents can inspect, control, and debug the entire voice platform end-to-end.

Canonical specification: [`../protocol/mcp.yaml`](../protocol/mcp.yaml) · Architecture decision: [`adr/0003-ai-native-mcp.md`](adr/0003-ai-native-mcp.md)

### Current Coverage Summary

| Surface | Tools | Resources | Prompts | Feature Gate |
| --- | --- | --- | --- | --- |
| Control plane (`mumbo-server`) | **103** (28 core + 73 admin + 2 debug) | **13** (5 base + 8 admin) | **7** | `MUMBO_MCP_ADMIN_TOOLS` (default `false`, fail-closed since `#178`), `MUMBO_MCP_DEBUG_TOOLS` (default `true` in dev; set `false` in production) |
| Client debug bridge (`core`, `apple`, `web`, `linux`, `windows`, `android/core-mcp`) | **35** canonical (+4 optional connected / Apple DAW rack tools) | **12** | **2** | Debug builds only, loopback-only (`127.0.0.1` / `localhost` / `::1`) |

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

### Playbook C: Messaging, Read Cursors, Typing & Admin-Gated DM Lifecycle
1. Call `broadcast_tree_message` on `root` with a UUID `client_msg_id` (and replay with the same UUID to confirm `deduplicated: true`).
2. Exercise `set_channel_read_cursor`, `get_channel_read_cursor`, `list_channel_read_cursors`, `set_channel_typing`, and `get_public_status`.
3. With `MUMBO_MCP_ADMIN_TOOLS=false` (default fail-closed), verify DM and admin-only tools (`list_direct_conversations`, `list_direct_messages`, `search_direct_messages`, `send_direct_message`, `update_direct_message`, `delete_direct_message`, `add_direct_reaction`, `remove_direct_reaction`, `get_direct_read_cursor`, `set_direct_read_cursor`, `set_direct_typing`, etc.) return JSON-RPC `-32601`, and admin-only resources (`mumbo://server/overview`, `mumbo://server/config`, `mumbo://server/audit`, `mumbo://server/policy`, `mumbo://server/rbac`, `mumbo://server/users`, `mumbo://server/invites`, `mumbo://server/retention`) are absent and rejected with JSON-RPC `-32602` (`unknown resource`).
4. With `MUMBO_MCP_ADMIN_TOOLS=true`, run send/list/search/edit/react/read-cursor/typing/delete and confirm `list_events`, `list_audit_log`, and all resources never contain DM bodies or search queries.

### Playbook D: RBAC, Users, Profiles & Invites Redaction
1. Call `get_auth_status` to inspect instance auth policy without exposing secrets or passphrase hashes.
2. Create and update a custom role (`create_role` / `get_role` / `update_role`), apply per-channel overrides (`set_channel_role_overrides`), create a user (`create_user`), and clean up with `delete_user` / `delete_role`.
3. Set a profile bio (`update_user_profile`), inspect public metadata (`get_user_profile`), and call `reset_user_bio`; verify the old bio text never appears in `reset_user_bio` output, `list_events`, `list_audit_log`, or `mumbo://server/users`.
4. Create an invite (`create_invite`) and capture its one-time plaintext `code`; verify `list_invites`, `get_invite`, `mumbo://server/invites`, `list_events`, and `list_audit_log` never leak `code` or its hash.

### Playbook E: Retention, Live Sessions & Token Refresh
1. Call `refresh_join_token` with `previous_token` and verify minted/refreshed JWTs never appear in events, audit logs, or resources.
2. Inspect `get_channel_live`, `list_live_sessions` (admin-only), and `get_participant_stats` (admin-only); verify WHIP stream keys, private ingest URLs, and IPs are strictly omitted.
3. Inspect `get_attachment_stats` (admin-only), `get_retention_policy`, `update_retention_policy`, `run_retention_sweep`, and `mumbo://server/retention`.

### Playbook F: Client v2 Social, Voice AI, Loopback & Live Stage
1. Sync channels with `has_password` and `my_permissions: { enter: false }`, call `client_get_channel_tree` to verify `presentation_kind` (`category_folder`, `password_channel`, `restricted_channel`) and `is_enterable`, and confirm `client_connect` rejects non-enterable `category_folder` nodes.
2. Exercise channel & DM message mutations (`client_send_dm`, `client_list_dms`, `client_edit_message`, `client_toggle_reaction`, `client_set_typing`, `client_mark_read`, `client_delete_message`) and verify `client_get_unread_summary` tracks unread/mention counts on non-selected channels while DM text never leaks into `client_list_events` or `mumbo-client://events`.
3. Exercise `client_set_social_relation`, `client_set_channel_preference`, `client_get_voice_ai` / `client_set_voice_ai`, `client_set_loopback`, and `client_set_live_stage`, then read `mumbo-client://direct-messages`, `mumbo-client://social`, `mumbo-client://voice-ai`, and `mumbo-client://live-stage` (ensuring zero stream keys or ingest URLs).

### Playbook G: Cross-Platform Client Bridges
- **Apple (`clients/apple`)**: `MumboApp` embeds `MumboClientMCPServer` + `MumboClientMCPHTTPBridge` (loopback `127.0.0.1:8081` in `#if DEBUG`, configurable via `MUMBO_APPLE_MCP_PORT`, opt-out via `MUMBO_APPLE_MCP_DISABLED=1`) backed by `MumboSessionController` and `LiveAudioRackMCPAdapter` for optional DAW rack tools (`client_get_audio_rack`, `client_configure_audio_rack`). Full canonical v2 parity (**35 tools / 12 resources / 2 prompts**).
- **Linux (`clients/linux`)**: `src/mcp_bridge.rs` wraps `mumbo_core::mcp::ClientMcpServer` and `mumbo_core::mcp_http::spawn_loopback_http_bridge` (port `8082` in debug builds) with a `ClientActionHandler` forwarding onto the GTK4 `glib::MainContext`. Full canonical v2 parity via `core/crates/mumbo-core`.
- **Windows (`clients/windows`)**: `MumboClientMcpBridge.cs` calls `CreateMcpHandle`, `HandleMcpJson`, and `DestroyMcpHandle` on `MumboCoreNative` against `mumbo_core.dll`, marshaling UI updates onto `DispatcherQueue`. Full canonical v2 parity via `core/crates/mumbo-core`.
- **Android (`clients/android/core-mcp`)**: Provides `ClientMcpBridge` + `LoopbackMcpHttpServer` on `127.0.0.1:8083` (debug-only) with full canonical v2 parity (**35 tools / 12 resources / 2 prompts**). Verify offline with `cd clients/android && ./gradlew :core-mcp:test`, and expose to host AI agents with:
  ```bash
  adb forward tcp:8083 tcp:8083
  ```
- **Web (`clients/web`)**: Call `bridge.attachGlobalDebugBridge()` in dev builds so browser DevTools and AI browser agents can invoke `window.__MUMBO_MCP__.handleRequest(...)` directly, and use `MumboServerMCPClient` to talk to `mumbo-server` `/mcp`. Full canonical v2 parity (**35 tools / 12 resources / 2 prompts**).

---

## 4. Security Rules

- Never set `MUMBO_MCP_DEBUG_TOOLS=true` or `MUMBO_MCP_ADMIN_TOOLS=true` in untrusted production deployments (`MUMBO_MCP_ADMIN_TOOLS` defaults to `false`, fail-closed since `#178`).
- Set `MUMBO_MCP_AUTH_TOKEN` to use `/mcp` from another host, a container host, or through a reverse proxy. Without it, `/mcp` answers only direct requests from the same machine (`401` otherwise).
- Never log or return `LIVEKIT_API_SECRET`, `MUMBO_MCP_AUTH_TOKEN`, `MUMBO_ADMIN_BOOTSTRAP_TOKEN`, S3 credentials, Ingress/WHIP stream keys, raw minted JWTs, plaintext invite codes, DM message bodies, search queries, or old profile bio text inside diagnostic event buffers, audit logs, or redacted config outputs.
- Keep client MCP debug bridges bound strictly to loopback (`127.0.0.1`, `localhost`, or `::1`) and disabled in store/production release builds.
