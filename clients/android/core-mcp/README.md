# Android `core-mcp` Debug Bridge

Pure Kotlin JVM debug module implementing the canonical Mumbo Client MCP Debug Bridge (`protocol/mcp.yaml`, spec `2025-03-26`, JSON-RPC 2.0) for Android devices, emulators, and offline unit tests.

## Design

- **Pure JVM, zero new dependencies**: Uses only JDK stdlib (`com.sun.net.httpserver.HttpServer`), `:core-network` (`Channel`, `buildChannelTree`), and existing version catalog libraries (`kotlinx-serialization-json`, `kotlinx-coroutines-core`, `junit`, `kotlinx-coroutines-test`).
- **Loopback only**: `LoopbackMcpHttpServer` binds strictly to `127.0.0.1`, `::1`, or `localhost` (default port `8083`, `POST /mcp`, `DELETE /mcp`), rejects non-loopback `Origin` headers with HTTP `403`, bounds request bodies to 1 MiB (`413`), and tracks optional `Mcp-Session-Id` headers. Intended for `debug` builds only (never shipped in `release` APKs/AABs).
- **USB / Emulator forwarding**:
  ```bash
  adb forward tcp:8083 tcp:8083
  ```
  Host AI agents can then connect directly to `http://127.0.0.1:8083/mcp` or proxy via `server/cmd/mumbo-mcp --target http://127.0.0.1:8083/mcp`.
- **Canonical contract**: Implements the 11 client tools (`client_get_state`, `client_get_channel_tree`, `client_select_channel`, `client_connect`, `client_disconnect`, `client_set_audio_state`, `client_list_participants`, `client_list_events`, `client_sync_channels`, `client_simulate_participant`, `get_media_qos`), 5 resources (`mumbo-client://state`, `mumbo-client://channels`, `mumbo-client://participants`, `mumbo-client://events`, `mumbo-client://media-qos`), and 2 prompts (`diagnose_client_session`, `verify_channel_tree_ui`).
- **Security & redaction**: Enforces a 256-entry FIFO event ring buffer, `deafened = true => muted = true`, and never stores or emits raw JWT `token` values from `client_connect` in event logs or responses. `MediaQoSSnapshot` exposes only aggregated metrics and coarse transport/ICE enums.
- **State wiring (deferred)**: Provides the optional `ClientMcpActionHandler` hook interface (defaulting to in-memory no-op handling). App integration (`ChannelSessionViewModel` / `VoiceTransport`) and `optional_connected_tools` (`client_refresh_from_server`, `client_join_channel`) are deferred to a follow-up debug-only integration PR.

## Verification

```bash
cd clients/android && ./gradlew :core-mcp:test :core-network:test --no-daemon
```
