# Mumbo Android Client

Native Android client built with **Kotlin**, **Jetpack Compose**, Material 3, and the **LiveKit Android SDK** (`io.livekit:livekit-android`).

## Status

Bootstrapped multi-module Gradle project (M3). Debug loopback MCP bridge (`core-mcp/`) remains planned.

## Module Layout

```text
clients/android/
├── app/                 # Android application entry, MainActivity, Material 3 theme, permission & service wiring
├── core-network/        # Pure JVM DTOs, channel tree utilities, and OkHttp REST client (`protocol/openapi.yaml`)
├── core-voice/          # `VoiceTransport` contract, `FakeVoiceTransport`, LiveKit Android SDK adapter, `VoiceForegroundService`
├── core-mcp/            # Planned debug-only loopback MCP bridge (127.0.0.1:8083 via adb forward)
└── feature-channels/    # `ChannelSessionViewModel` (`StateFlow`), Material 3 server list and channel tree screens
```

## Alignment with Mumbo Control Plane

Consumes the REST contract documented in `protocol/openapi.yaml`:

- `GET /healthz`
- `GET /api/v1/server`
- `GET /api/v1/channels`
- `POST /api/v1/channels`
- `DELETE /api/v1/channels/{id}`
- `POST /api/v1/channels/{id}/token`
- `GET /api/v1/presence`

## Build & Test

Requires **JDK 17** and an Android SDK with API 35 installed (`ANDROID_HOME`).

```bash
cd clients/android
./gradlew :core-network:test testDebugUnitTest assembleDebug --no-daemon
```

## Connecting to Local `mumbo-server`

- **Android emulator:** `http://10.0.2.2:8080` (maps to host `127.0.0.1:8080`). Debug builds enable cleartext traffic in `app/src/debug/AndroidManifest.xml`; release builds require HTTPS/WSS.
- **Physical device over USB:** run `adb reverse tcp:8080 tcp:8080` and `adb reverse tcp:7880 tcp:7880`, then use `http://127.0.0.1:8080`.
