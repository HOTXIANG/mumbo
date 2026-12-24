# Mumbo Android Architecture

## Stack

- **Language**: Kotlin 2.x (coroutines + `StateFlow`)
- **UI**: Jetpack Compose + Material 3 (adaptive `NavigationRail` / `ListDetailPaneScaffold` for phones, tablets, and foldables)
- **Voice/Media**: LiveKit Android SDK (`io.livekit:livekit-android`)
- **Control Plane API**: HTTPS/JSON client against `server/` (`protocol/openapi.yaml`)
- **Background Audio**: Android `ForegroundService` (`microphone` + `mediaPlayback` types) with persistent notification controls for mute/deafen/disconnect

## Layered Architecture

```mermaid
flowchart TD
    UI["feature-channels (Jetpack Compose)"] --> VM["ChannelSessionViewModel (StateFlow)"]
    VM --> API["core-network (MumboApiClient)"]
    VM --> VT["core-voice (VoiceTransport)"]
    VT --> LK["LiveKit Android SDK (Room)"]
    API --> CP["Mumbo Go Control Plane"]
    LK --> SFU["LiveKit SFU"]
```

## Key Design Decisions

1. **Audio Lifecycle**: Request `RECORD_AUDIO` permission and start the `ForegroundService` only when joining a channel or opening mic test settings — never on cold launch.
2. **Channel Tree**: Build a flat-to-tree hierarchy from `GET /api/v1/channels` (`parent_id`), mirroring `clients/apple` and `core/mumbo-core`.
3. **Offline Testing**: Define `VoiceTransport` as a Kotlin interface in `core-voice` so ViewModel and Compose UI tests run on JVM with a fake transport.
4. **Hardware Media**: Integrate `AudioManager` / Bluetooth SCO & LE Audio routing via LiveKit's audio handler.

## Directory Scaffolds

- `app/` — Application shell & dependency wiring
- `core-network/` — DTOs & HTTP client for Mumbo REST API
- `core-voice/` — `VoiceTransport` contract & LiveKit adapter
- `core-mcp/` — Debug-only loopback MCP debug bridge (`127.0.0.1:8083`, `adb forward tcp:8083 tcp:8083`)
- `feature-channels/` — Channel tree, in-channel controls, PTT button
