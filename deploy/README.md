# Mumbo Deployment Configurations

Configuration files for running the LiveKit SFU and Mumbo Go control plane.

## Files

- `livekit.local.yaml` — Host-local development configuration (`devkey`/`secret` only, never for production). Mirrors `livekit.dev.yaml` with `rtc.tcp_port: 7881` and `room.departure_timeout: 20`, targeting `127.0.0.1:8080`.
- `livekit.dev.yaml` — Docker Compose development configuration (`devkey`/`secret` only, never for production). Includes `rtc.tcp_port: 7881` fallback and `room.departure_timeout: 20` for brief reconnect testing.
- `docker-compose.dev.yml` — Local dev stack (`Redis 7`, pinned `livekit/livekit-server:v1.14.1`, optional `mumbo-server` profile, and optional `media-ext` profile for `livekit/egress` and `livekit/ingress`).
- `livekit.prod.example.yaml` — Production template tuned for weak and restrictive networks, with commented `token_revocation` guidance.

## LiveKit Version Baseline & Upgrade Policy

- **Pinned image:** `livekit/livekit-server:v1.14.1` (Docker Hub OCI index digest `sha256:d5156d09b1053fd51a11d4cb568031185813044ea6a93a19363705fa270b1b3c`, active `linux/amd64` and `linux/arm64` manifests, pushed `2026-12-16`).
- **Upstream boundary:** `HOTXIANG/livekit` remains a clean upstream mirror with zero Mumbo-specific patches unless an approved ADR authorizes a media-plane change (see `docs/adr/0001-livekit-backend.md`). Product logic, channel trees, JWT issuance, and token revocation orchestration belong in `server/`.
- **Go dependency baseline (`server/go.mod`):** `github.com/livekit/protocol` remains pinned at `v1.56.0` and `github.com/livekit/psrpc` at `v0.8.2` — the latest tagged stable releases. LiveKit `v1.14.1` references untagged pseudo-versions (`protocol v1.56.1-0.20261215180639-74479d5d92ba`, `psrpc v0.8.3-0.20261130174834-3a5e18b97e27`). Because `protocol v1.56.0` already exposes `RoomParticipantIdentity.RevokeTokenTs` and no new API blocks `server/`, we track `protocol v1.56.1` and `psrpc v0.8.3` for upgrade once officially tagged.

### Upgrade Steps

1. Verify the target `livekit/livekit-server:<tag>` exists on Docker Hub and publishes active `linux/amd64` and `linux/arm64` manifests.
2. Update the image tag in `deploy/docker-compose.dev.yml` (never revert to `:latest`).
3. Diff LiveKit's upstream `config-sample.yaml` against `livekit.local.yaml`, `livekit.dev.yaml`, and `livekit.prod.example.yaml` to align defaults.
4. Upgrade `github.com/livekit/protocol` and `github.com/livekit/psrpc` in `server/go.mod` only to tagged releases (unless a blocking fix requires a pseudo-version).
5. Run YAML validation, `go test -race ./...`, `golangci-lint run`, and `make test-governance`.

## Token Revocation (`token_revocation` / `revoke_token_ts`)

LiveKit `v1.14.1` supports optional JWT token revocation (disabled by default):

- In LiveKit config (`livekit.prod.example.yaml`), enable `token_revocation.enabled: true` and set `token_revocation.ttl` above `MUMBO_TOKEN_TTL` (LiveKit defaults to `11m10s`, while Mumbo's default `MUMBO_TOKEN_TTL` is `2h`; e.g., use `2h5m`).
- On `RoomService.RemoveParticipant`, passing `revoke_token_ts` (Unix seconds, within `±60s` of LiveKit server time) rejects tokens whose `nbf` (or `iat` if `nbf` is absent) is strictly earlier than `revoke_token_ts` with no leeway. Leaving `revoke_token_ts` unset (`0`) falls back to `now` minus a 1-minute leeway.
- On `mumbo-server`, `LIVEKIT_TOKEN_REVOCATION_ENABLED` (default `false`) and `LIVEKIT_TOKEN_REVOCATION_TTL` (default `0`, meaning LiveKit's built-in default) expose the opt-in configuration, and `server/internal/livekit` provides the `TokenRevoker` interface backed by `TwirpRoomManager.RevokeParticipantTokens`.

## Self-Hosted Agents (`EXT`) & LiveKit Inference Boundary

LiveKit `v1.14.1` OSS supports explicit room-level worker dispatching via `AgentDispatchService` (`CreateDispatch`, `ListDispatch`, `DeleteDispatch`), exposed on Mumbo's admin API (`/api/v1/admin/channels/{id}/agents`) and controlled MCP server tools (`list_agent_dispatches`, `create_agent_dispatch`, `delete_agent_dispatch`).

- **External companion service (`EXT`):** Run Python or Node LiveKit Agent workers as standalone processes alongside `livekit-server` and `mumbo-server` — never embedded inside the `mumbo-server` or `livekit-server` binaries. Point each worker at your LiveKit URL (`LIVEKIT_URL`) with matching `LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET` (or a dedicated server-minted `agent` token) and register an explicit `agent_name` matching the dispatch request.
- **Cloud-only boundary:** **LiveKit Inference** (LiveKit's managed STT/LLM/TTS gateway) is **Cloud-only** and is not available in self-hosted LiveKit OSS. Self-hosted Agent workers must connect directly to your own local or third-party STT/LLM/TTS endpoints.
- **E2EE fail-closed policy:** Channels with `e2ee_enabled: true` strictly reject both Agent dispatches and `agent` token minting with `409 Conflict` (`error.code: e2ee_agent_forbidden`).
- **Secret hygiene:** `LIVEKIT_API_SECRET`, `MUMBO_MCP_AUTH_TOKEN`, job tokens, and raw JWTs are never returned by dispatch endpoints, MCP tools, audit entries, or diagnostic event logs.

## Weak-Network Tuning (Production)

| Knob | Value | Purpose |
| --- | --- | --- |
| `turn.enabled` / `tls_port: 443` / `udp_port: 3478` | Enabled | Relay media through symmetric NATs, captive portals, and corporate firewalls |
| `rtc.tcp_port: 7881` + `allow_tcp_fallback: true` | Enabled | Fall back to TCP when UDP packets are blocked or severely dropped |
| `rtc.congestion_control.enabled` | `true` | Adapt bitrate smoothly under fluctuating bandwidth |
| `room.departure_timeout` | `20` s | Preserve participant slot during brief Wi-Fi ↔ cellular handoffs |
| `room.enabled_codecs` | `audio/opus`, `audio/red` | Enable Opus voice resilience paired with client-side FEC/RED/DTX |

## Channel Audio Profiles & Noise Cancellation Boundary (OSS vs Cloud)

Mumbo exposes optional per-channel `audio_profile` presets (defaulting to `voice` for backward compatibility) backed by OSS LiveKit SFU codecs (`audio/opus` + `audio/red`):

| Profile | Sample Rate | Max Bitrate | Stereo | DTX (`TF_NO_DTX`) | RED / In-Band FEC | Recommended AEC / NS / AGC | Default NC Mode |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `voice` (default) | 48 kHz | 32 kbps | No (mono) | Enabled (`dtx: true`) | Enabled | On / On / On | `webrtc_ns` |
| `low_bandwidth` | 48 kHz | 12 kbps | No (mono) | Enabled (`dtx: true`) | Enabled | On / On / On | `webrtc_ns` |
| `music_hifi` | 48 kHz | 256 kbps (ceiling 510 kbps) | Yes (stereo) | Disabled (`TF_NO_DTX`) | Enabled | Off / Off / Off | `none` (DAW-safe) |

- **DAW Rack Compatibility:** `music_hifi` disables DTX (`TF_NO_DTX`), enables stereo high-bitrate Opus, and recommends turning off voice NS/AGC so dynamic range and AUv3 DSP racks are preserved.
- **OSS vs Cloud Boundary (Krisp NC / BVC):** Enhanced server-side/SDK Krisp Noise Cancellation (NC) and Background Voice Cancellation (BVC) are **LiveKit Cloud-only** licensed features and are **not** bundled with OSS self-hosted LiveKit SFU. Mumbo must never hard-depend on Krisp. OSS deployments rely on WebRTC AEC/NS/AGC plus the pluggable client-side `NoiseCancellationProvider` boundary (`none`, `webrtc_ns`, `plugin_optional`).

## Optional Media Extensions (`media-ext`: Egress & Ingress)

`livekit/egress` (recording/transcoding) and `livekit/ingress` (RTMP/WHIP/URL ingest) run as **optional external companion containers (`EXT`)** and are disabled by default so the core dev stack stays lightweight.

Start them explicitly with the `media-ext` Compose profile:

```bash
docker compose -f deploy/docker-compose.dev.yml --profile media-ext up -d
```

- **Redis dependency:** Both services coordinate jobs and state with `livekit-server` over the existing `redis` service (`redis:6379`). Redis must be healthy before starting `egress` or `ingress`.
- **Resource requirements:** `egress` launches headless Chromium/GStreamer pipelines (`cap_add: [SYS_ADMIN]`) and typically needs **2+ vCPUs and 2–4 GiB RAM per concurrent room composite recording**. `ingress` transcoding typically needs **1–2+ vCPUs and 1–2 GiB RAM** per active stream.
- **Security boundaries:**
  - Egress is **fail-closed (`409 Conflict`)** on channels where `e2ee_enabled=true` (no server-side plaintext recording of E2EE rooms).
  - Never commit or hardcode object storage credentials (`s3.access_key` / `s3.secret`), RTMP `stream_key`, or signed JWTs. Inject storage secrets via environment variables or a secret manager; Mumbo redacts them from responses, event rings, and audit logs.
  - Default dev ports bind `127.0.0.1:1935` (RTMP) and `127.0.0.1:8085` (WHIP).

## Optional Screen Sharing & Video Channels (ACL-Gated)

Mumbo remains **audio-only by default**: newly created channels default to `allow_screen_share: false` and `allow_video: false`.

- **SFU-enforced ACL (`VideoGrant.canPublishSources`):** When minting join tokens on `POST /api/v1/channels/{id}/token`, `mumbo-server` always narrows `canPublishSources` to `["microphone"]` by default. Enabling `allow_screen_share` adds `"screen_share"` and `"screen_share_audio"`; enabling `allow_video` adds `"camera"`.
- **Optional video codecs & FlexFEC-03:** `livekit.prod.example.yaml` keeps the audio-only codec baseline active and includes commented entries for `video/vp8`, `video/vp9`, `video/h264`, `video/av1`, and optional `video/flexfec-03` weak-network FEC repair (LiveKit `v1.14.1+`).
- **Bandwidth hygiene:** Video and screen-share publishers should enable Simulcast/SVC and Dynacast so streams pause automatically when no participant subscribes.
- **Privacy invariant:** Screen sharing and camera capture must only start on explicit user action—never automatically on launch or room join.

| Platform | Screen Capture Boundary | Notes |
| --- | --- | --- |
| macOS | ScreenCaptureKit | Native Swift SDK boundary (no Electron/WebView shell) |
| iOS | ReplayKit | Broadcast Upload Extension boundary |
| Android | MediaProjection | Contract-only in this milestone |
| Linux | PipeWire | Contract-only in this milestone |
| Web | `getDisplayMedia` | Contract-only in this milestone |

## Pre-Deployment Checklist

1. Copy `livekit.prod.example.yaml` to a secret-managed path outside the repo (never commit live credentials).
2. Replace `turn.example.com`, `mumbo.example.com`, `REPLACE_WITH_API_KEY`, and `REPLACE_WITH_STRONG_SECRET`.
3. Provision valid TLS certificates for `cert_file` / `key_file` (or terminate TURN/TLS at your ingress).
4. Expose UDP `3478`, UDP `50000-60000`, TCP `443`, and TCP `7881` on the firewall.
5. Configure matching `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`, and `LIVEKIT_URL` (`wss://...`) on `mumbo-server`.
