# Mumbo Android Client

Native Android client built with **Kotlin**, **Jetpack Compose**, and the **LiveKit Android SDK** (`io.livekit:livekit-android`).

## Status

Scaffold & architecture baseline (M0). Gradle wrapper (`gradlew`) and Compose UI implementation are scheduled for M3 — see [ARCHITECTURE.md](ARCHITECTURE.md).

## Planned Module Layout

```text
clients/android/
├── app/                 # Android application entry, MainActivity, Compose theme, navigation
├── core-network/        # Mumbo Go Control Plane REST client (OkHttp/Retrofit + kotlinx.serialization)
├── core-voice/          # VoiceTransport interface & LiveKit Android SDK implementation
├── core-mcp/            # Debug-only loopback MCP bridge (127.0.0.1:8083 via adb forward)
└── feature-channels/    # Channel tree, participant list, PTT overlay, mute/deafen controls
```

## Alignment with Mumbo Control Plane

Consumes the same REST contract documented in `protocol/openapi.yaml`:

- `GET /healthz`
- `GET /api/v1/server`
- `GET /api/v1/channels`
- `POST /api/v1/channels`
- `DELETE /api/v1/channels/{id}`
- `POST /api/v1/channels/{id}/token`

## CI Behavior

`.github/workflows/ci-android.yml` validates scaffold layout until `gradlew` is committed, then automatically switches to Gradle build/unit-test checks.
