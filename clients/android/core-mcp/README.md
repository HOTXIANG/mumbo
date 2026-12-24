# Android `core-mcp` Debug Bridge (Planned M3)

Debug-only module implementing the canonical Mumbo Client MCP Debug Bridge (`protocol/mcp.yaml`, spec `2025-03-26`) for Android devices and emulators.

## Design

- **Loopback only**: Binds strictly to `127.0.0.1:8083` (`POST /mcp`, `DELETE /mcp`) inside `debug` builds only (never shipped in `release` APKs/AABs).
- **USB / Emulator forwarding**:
  ```bash
  adb forward tcp:8083 tcp:8083
  ```
  Host AI agents can then connect directly to `http://127.0.0.1:8083/mcp` or proxy via `server/cmd/mumbo-mcp --target http://127.0.0.1:8083/mcp`.
- **Canonical contract**: Implements the 11 client tools (`client_get_state`, `client_get_channel_tree`, `client_select_channel`, `client_connect`, `client_disconnect`, `client_set_audio_state`, `client_list_participants`, `client_list_events`, `client_sync_channels`, `client_simulate_participant`, `get_media_qos`), 5 resources (`mumbo-client://state`, `channels`, `participants`, `events`, `media-qos`), and 2 prompts (`diagnose_client_session`, `verify_channel_tree_ui`).
- **State wiring**: Dispatches onto `ChannelSessionViewModel` (`StateFlow`) and `core-voice` (`VoiceTransport`), keeping Compose UI offline-testable.
