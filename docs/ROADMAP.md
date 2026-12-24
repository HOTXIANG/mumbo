# Mumbo Roadmap

Milestones align with GitHub Milestones on `HOTXIANG/mumbo` (`M0`–`M3` seeded immediately; `M4`–`M5` track audio rack parity and production hardening).

## M0: Foundation
- [x] Initialize monorepo layout (`server/`, `protocol/`, `core/`, `clients/`, `deploy/`, `scripts/`, `docs/`, `.github/`).
- [x] Fork `livekit/livekit` to `HOTXIANG/livekit` with clean `upstream` remote and local smoke build.
- [x] Author OpenAPI 3.1 contract (`protocol/openapi.yaml`) and baseline Go server with real LiveKit JWT minting.
- [x] Scaffold Apple Swift Package (`MumboCore`, `MumboUI`), shared Rust workspace (`core/mumbo-core`), Android/Windows/Linux/Web scaffolds.
- [x] Configure CI workflows (`ci-repo`, `ci-server`, `ci-apple`, `ci-desktop`, `ci-android`, `ci-web`, `release`).
- [x] Add AI-native MCP (`2025-03-26`) support across `protocol/mcp.yaml`, `server/`, `core/`, `clients/apple/`, and `clients/web/` with `.mcp.json` and client bridge specs.
- **Acceptance**: All local test suites and GitHub Actions workflows pass green on `main`.

## M1: Control Plane & LiveKit MVP
- Persistent storage (SQLite/PostgreSQL) for channels, ACLs, and server metadata.
- Full LiveKit webhook signature verification and live room/participant state reconciliation.
- LiveKit Server SDK room management hooks (create/delete/kick/mute actions driven by ACLs).
- Structured auth (guest vs. registered tokens) and rate limiting.
- **Acceptance**: `mumbo-server` restarts without losing channel trees; webhook events update active participant counts end-to-end against local LiveKit (`make dev-livekit`).

## M2: Apple SwiftUI Migration (`clients/apple`)
- Integrate `livekit/client-sdk-swift` behind `VoiceTransport` with real JWT join/leave, mute, deafen, and speaking indicators.
- Migrate NeoMumble's `WelcomeView`, Server List, and Channel Tree SwiftUI views for macOS 14+ and iOS 17+.
- Add macOS/iOS audio device selection, push-to-talk (PTT), and voice-activity detection (VAD) settings.
- **Acceptance**: Two Apple clients (or Apple + LiveKit CLI) join the same channel via `mumbo-server` and exchange stable two-way Opus audio.

## M3: Cross-Platform Native Clients
- **Android (`clients/android`)**: Gradle + Jetpack Compose app connected to `mumbo-server` and LiveKit Android SDK.
- **Windows (`clients/windows`)**: WinUI 3 client invoking `core/mumbo-core` over C-ABI FFI for channel tree & API state.
- **Linux (`clients/linux`)**: GTK4/libadwaita client using `core/mumbo-core` and LiveKit Rust SDK.
- **Web (`clients/web`, optional)**: Minimal browser join client for quick testing/guest invites.
- **Acceptance**: Each native desktop/mobile client builds in CI and completes end-to-end channel browsing and room join against a dev stack.

## M4: DAW-Style Audio Rack Parity
- Reconnect NeoMumble's AU/AUv3 plugin insert rack to the LiveKit Swift SDK audio pipeline with bypass/metering/presets.
- Define cross-platform rack preset schema in `protocol/` and `core/mumbo-core`.
- Explore VST3/CLAP host integration for Windows and Linux clients.
- **Acceptance**: Real-time EQ/gate/compressor insert chain runs with low latency and zero dropouts in sustained voice calls; failing plugins auto-bypass gracefully.

## M5: Production Hardening & Release
- [x] Standalone Admin Ops Panel (`admin/`) with optional `-tags adminui` `embed.FS` packaging, strict CSP/hardening headers, dedicated `127.0.0.1:8090` listener (and opt-in `MUMBO_ADMIN_MOUNT_PATH=/admin`), multi-stage distroless Docker build, `ci-admin.yml` CI gate, and reverse-proxy example (`deploy/Caddyfile.admin.example`).
- TLS termination, TURN/coturn deployment guide, HA Redis 7 topology, and production Helm/Compose manifests.
- Security audit of JWT scopes, webhook replay protection, and Rust FFI safety.
- Observability (Prometheus metrics, OpenTelemetry traces, structured logs).
- Automated multi-arch releases (`v*.*.*`) and notarized/signed client distribution pipelines.
- **Acceptance**: Clean load test with multi-room concurrency, reproducible release artifacts, and documented upgrade/rollback procedure.
