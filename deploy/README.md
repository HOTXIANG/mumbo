# Mumbo Deployment Configurations

Configuration files for running the LiveKit SFU and Mumbo Go control plane.

## Files

- `livekit.local.yaml` — Host-local development configuration (`devkey`/`secret` only, never for production). Mirrors `livekit.dev.yaml` with `rtc.tcp_port: 7881` and `room.departure_timeout: 20`, targeting `127.0.0.1:8080`.
- `livekit.dev.yaml` — Docker Compose development configuration (`devkey`/`secret` only, never for production). Includes `rtc.tcp_port: 7881` fallback and `room.departure_timeout: 20` for brief reconnect testing.
- `docker-compose.dev.yml` — Local dev stack (`Redis 7`, pinned `livekit/livekit-server:v1.14.1`, optional `mumbo-server` profile, optional `object-storage` profile for pinned MinIO, optional `media-ext` profile for `livekit/egress` and `livekit/ingress`, and optional `agents` profile stub).
- `egress.dev.yaml` — Standalone local development template for `livekit/egress:v1.15.0` (`devkey`/`secret` only, `prometheus_port: 6791`, commented S3 placeholders).
- `ingress.dev.yaml` — Standalone local development template for `livekit/ingress:v1.7.0` (`devkey`/`secret` only, `rtmp_port: 1935`, `whip_port: 8085`, `prometheus_port: 6792`).
- `ingress.prod.example.yaml` — Production template for `livekit/ingress:v1.7.0` with placeholder credentials, commented Redis Sentinel/Cluster HA, `whip_port: 8085`, `rtmp_port: 1935`, `prometheus_port: 6792`, and ICE/UDP/TCP notes.
- `Caddyfile.whip.example` — Production Caddy reverse proxy template for placeholder host `whip.example.com` forwarding WHIP HTTP signaling (`POST`/`PATCH`/`DELETE`/`OPTIONS`) to `ingress:8085` with `flush_interval -1` and CORS guidance.
- `livekit.prod.example.yaml` — Production template tuned for weak and restrictive networks, with `prometheus_port: 6789`, commented `token_revocation`, Redis HA (Sentinel/Cluster), and `regionaware` node selector guidance.

## LiveKit Version Baseline & Upgrade Policy

See [`docs/architecture/cross-platform-parity-and-livekit-fork.md`](../docs/architecture/cross-platform-parity-and-livekit-fork.md#5-mumbo-orglivekit-sync-cadence-version-pinning--fork-change-review-gate) for the upstream sync cadence (monthly / CVE 48–72h SLA), version-pinning rules, and mandatory `mumbo-org/livekit` fork-change review gate.

- **Pinned image:** `livekit/livekit-server:v1.14.1` (Docker Hub OCI index digest `sha256:d5156d09b1053fd51a11d4cb568031185813044ea6a93a19363705fa270b1b3c`, active `linux/amd64` and `linux/arm64` manifests, pushed `2026-12-16`).
- **Upstream boundary:** `mumbo-org/livekit` remains a clean upstream mirror with zero Mumbo-specific patches unless an approved ADR authorizes a media-plane change (see `docs/adr/0001-livekit-backend.md`). Product logic, channel trees, JWT issuance, and token revocation orchestration belong in `server/`.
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

LiveKit `v1.14.1` OSS supports explicit room-level worker dispatching via `AgentDispatchService` (`CreateDispatch`, `ListDispatch`, `DeleteDispatch`), implemented in `server/internal/livekit/agents.go` and exposed on Mumbo's admin API (`GET`/`POST /api/v1/admin/channels/{id}/agents`, `DELETE /api/v1/admin/channels/{id}/agents/{dispatchId}` in `server/internal/api/admin_agents.go`) as well as controlled MCP server tools (`list_agent_dispatches`, `create_agent_dispatch`, `delete_agent_dispatch`).

Start the optional `agents` Compose profile stub (does not start by default):

```bash
docker compose -f deploy/docker-compose.dev.yml --profile agents up
```

- **External companion service (`EXT`):** Run Python (`livekit/agents`) or Node/TS (`livekit/agents-js`) LiveKit Agent workers as standalone processes alongside `livekit-server` and `mumbo-server` — never embedded inside the `mumbo-server` or `livekit-server` binaries. Point each worker at `LIVEKIT_URL` with matching `LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET` (or a dedicated server-minted `agent` token) and register an explicit `agent_name` matching `POST /api/v1/admin/channels/{id}/agents`.
- **Dispatch contract (`RoomAgentDispatch`):** Mumbo forwards `agent_name` (max 128 runes), optional `metadata`, and optional `attributes` string map to `AgentDispatchService.CreateDispatch`. The worker matches `agent_name` via `@server.rtc_session(agent_name="mumbo-assistant")` (Python) or equivalent worker options (TS/Node).
- **Standard LiveKit Agents topics & attributes:**
  - `lk.chat` — text input channel (interrupts active TTS playback).
  - `lk.transcription` — real-time captions/transcripts (replaces deprecated `TranscriptionReceived` / `publish_transcription()`); supports `lk.transcribed_track_id`, `is_final`, and `json_format=True`.
  - `lk.agent.state` — participant attribute reporting `connecting` / `idle` / `listening` / `thinking` / `speaking`.
- **Recording consent & observability:**
  - `AgentSession.start(record=...)` supports granular `audio`, `transcript`, `traces`, `logs`, and `redaction`. Gate `StartEgress` behind an explicit `AgentTask` or UI/API confirmation flow rather than recording silently.
  - Export **OpenTelemetry (`OTLP`)** traces and logs (`OTEL_EXPORTER_OTLP_ENDPOINT`) as the OSS replacement for Cloud-only **Agent Insights**.
- **Minimal Python worker reference:**

```python
from livekit.agents import AgentServer, JobContext

server = AgentServer()

@server.rtc_session(agent_name="mumbo-assistant")
async def entrypoint(ctx: JobContext):
    # Reads dispatch metadata/attributes created by Mumbo's CreateDispatch API
    # and connects to your self-hosted/third-party STT/LLM/TTS + OTLP exporter.
    await ctx.connect()
```

- **Cloud-only boundary:** **LiveKit Inference** (LiveKit's managed STT/LLM/TTS gateway) and **Agent Insights** are **Cloud-only** and are not available in self-hosted LiveKit OSS. Self-hosted Agent workers must connect directly to your own local or third-party STT/LLM/TTS endpoints.
- **E2EE fail-closed policy (`409 Conflict`):** Channels with `e2ee_enabled: true` cannot be decrypted by server-side Agents or Egress. Mumbo enforces three distinct fail-closed `409 Conflict` error codes:
  - `e2ee_incompatible_grant` (`server/internal/api/admin_grants.go:247`) — issuing `agent` or `recorder` tokens for an E2EE channel.
  - `e2ee_agent_forbidden` (`server/internal/api/admin_agents.go:112`) — dispatching an Agent to an E2EE channel.
  - `e2ee_recording_forbidden` (`server/internal/api/admin_media.go:138`) — starting Egress recording on an E2EE channel.
- **Secret hygiene:** `LIVEKIT_API_SECRET`, `MUMBO_MCP_AUTH_TOKEN`, job tokens, S3 credentials, Ingress stream keys, and raw JWTs are never returned by dispatch/media endpoints, MCP tools, audit entries, or diagnostic event logs.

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

## Optional S3-Compatible Attachment Storage (`object-storage`: MinIO / AWS S3 / Cloudflare R2)

`mumbo-server` ships a **zero-new-dependency** Go stdlib AWS Signature Version 4 (`SigV4`) `S3ObjectBackend` (`server/internal/attachments/s3.go`) supporting AWS S3, MinIO, and Cloudflare R2. When `MUMBO_ATTACHMENT_S3_BUCKET` is unset, `mumbo-server` uses local disk (`MUMBO_ATTACHMENT_DIR` / `<data_dir>/attachments`) or in-memory storage.

Start the optional local MinIO container (not started by default; binds strictly to `127.0.0.1`):

```bash
docker compose -f deploy/docker-compose.dev.yml --profile object-storage up -d
```

- **Pinned image:** `minio/minio:RELEASE.2025-09-07T16-13-09Z` (never `:latest`; note upstream MinIO shifted community releases to source-only after October 2025).
- **Loopback ports:** `127.0.0.1:9000` (S3 API) and `127.0.0.1:9001` (MinIO Console). Create the bucket (for example `mumbo-attachments`) in the console or via `mc` before uploading — `mumbo-server` does not auto-create buckets.

### Environment Variables

| Variable | Default | Notes |
| --- | --- | --- |
| `MUMBO_ATTACHMENT_S3_BUCKET` | `""` | Non-empty enables the S3 backend (fail-closed if credentials or endpoint are invalid). |
| `MUMBO_ATTACHMENT_S3_ENDPOINT` | `""` | Optional custom endpoint (`http(s)://host[:port]`). Defaults to `https://s3.<region>.amazonaws.com`. Embedded `user:pass@` is rejected. |
| `MUMBO_ATTACHMENT_S3_REGION` | `""` | Signing region. Defaults to `auto` for `*.r2.cloudflarestorage.com`, otherwise `us-east-1`. |
| `MUMBO_ATTACHMENT_S3_PREFIX` | `""` | Optional key prefix normalized without leading/trailing slashes (e.g., `mumbo/attachments`). |
| `MUMBO_ATTACHMENT_S3_PATH_STYLE` | `false` | Forces `<endpoint>/<bucket>/<key>`. Automatically enabled for `localhost` and IP-literal endpoints. |
| `MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID` | `""` | Required when `MUMBO_ATTACHMENT_S3_BUCKET` is set. Masked (`abc***`) in `/api/v1/admin/config`. |
| `MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY` | `""` | Required when `MUMBO_ATTACHMENT_S3_BUCKET` is set. Strictly redacted (`redacted: true`, never logged or returned). |

### Configuration Examples

```bash
# Local MinIO (compose --profile object-storage; dev-only placeholder credentials)
export MUMBO_ATTACHMENT_S3_BUCKET=mumbo-attachments
export MUMBO_ATTACHMENT_S3_ENDPOINT=http://127.0.0.1:9000
export MUMBO_ATTACHMENT_S3_REGION=us-east-1
export MUMBO_ATTACHMENT_S3_PREFIX=mumbo/attachments
export MUMBO_ATTACHMENT_S3_PATH_STYLE=true
export MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID=minioadmin
export MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY=minioadmin

# AWS S3 (virtual-hosted style, default endpoint)
export MUMBO_ATTACHMENT_S3_BUCKET=my-mumbo-attachments
export MUMBO_ATTACHMENT_S3_REGION=us-west-2
export MUMBO_ATTACHMENT_S3_PREFIX=prod/attachments
export MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID="<injected-via-secret-manager>"
export MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY="<injected-via-secret-manager>"

# Cloudflare R2 (region defaults to "auto")
export MUMBO_ATTACHMENT_S3_BUCKET=my-mumbo-r2-bucket
export MUMBO_ATTACHMENT_S3_ENDPOINT="https://<account-id>.r2.cloudflarestorage.com"
export MUMBO_ATTACHMENT_S3_PREFIX=attachments
export MUMBO_ATTACHMENT_S3_ACCESS_KEY_ID="<injected-via-secret-manager>"
export MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY="<injected-via-secret-manager>"
```

- **Secret hygiene:** Inject production S3 credentials via environment variables or a secret manager — never commit credentials or `.env` files. `MUMBO_ATTACHMENT_S3_SECRET_ACCESS_KEY` is never logged, echoed in HTTP/S3 errors, stored in event ring buffers, or returned by `GET /api/v1/admin/config`. Endpoint URLs are passed through `redactURLCredentials` and rejected at startup if they contain embedded userinfo.

## Optional Media Extensions (`media-ext`: Egress & Ingress)

`livekit/egress` (recording/transcoding) and `livekit/ingress` (RTMP/WHIP/URL ingest) run as **optional external companion containers (`EXT`)** and are disabled by default so the core dev stack stays lightweight.

Start them explicitly with the `media-ext` Compose profile:

```bash
docker compose -f deploy/docker-compose.dev.yml --profile media-ext up -d
```

Standalone config templates (`deploy/egress.dev.yaml` and `deploy/ingress.dev.yaml`) are also provided if you prefer mounting `EGRESS_CONFIG_FILE` / `INGRESS_CONFIG_FILE` instead of inline `EGRESS_CONFIG_BODY` / `INGRESS_CONFIG_BODY`.

- **Egress recording modes:**
  - `RoomComposite` — headless Chrome layout capture of the whole room (**currently wrapped** in `server/internal/livekit/egress.go` via `StartRoomCompositeEgress`).
  - `Participant` — follows a single participant's mic/camera/screen and stops automatically when the participant leaves.
  - `TrackComposite` — captures an existing audio + video track pair.
  - `Track` — raw browserless track export (e.g., WebSocket audio stream to an STT worker).
- **Consent UX contract:** Mumbo sets room metadata `mumbo.recording: true` on `StartRoomCompositeEgress` (and clears it on `StopEgress`). Clients should display a visible recording indicator when `mumbo.recording` is true, and operators should gate recording behind explicit confirmation rather than starting silently.
- **Ingress modes & transcoding:**
  - `RTMP_INPUT` / `URL_INPUT` — always transcode.
  - `WHIP_INPUT` — skips transcoding by default (`enable_transcoding: false` / `bypass_transcoding: true`) for lower latency and CPU cost.
- **Redis dependency:** Both services coordinate jobs and state with `livekit-server` over the existing `redis` service (`redis:6379`). Redis must be healthy before starting `egress` or `ingress`.
- **Resource requirements:** `egress` launches headless Chromium/GStreamer pipelines (`cap_add: [SYS_ADMIN]`) and typically needs **2+ vCPUs and 2–4 GiB RAM per concurrent room composite recording**. `ingress` transcoding typically needs **1–2+ vCPUs and 1–2 GiB RAM** per active stream.
- **Security boundaries:**
  - Egress is **fail-closed (`409 Conflict`, `error.code: e2ee_recording_forbidden`)** on channels where `e2ee_enabled=true` (`server/internal/api/admin_media.go:138`).
  - Never commit or hardcode object storage credentials (`s3.access_key` / `s3.secret`), RTMP `stream_key`, or signed JWTs. Inject storage secrets via environment variables or a secret manager; Mumbo redacts them from responses (`IngressSnapshot` only exposes `has_stream_key`), event rings, and audit logs.
  - Default dev ports bind `127.0.0.1:1935` (RTMP) and `127.0.0.1:8085` (WHIP).
- **Self-service WHIP live streaming & orphan GC (`mumbo-server`):**
  - Use `deploy/ingress.prod.example.yaml` (with real credentials injected via secret manager) and `deploy/Caddyfile.whip.example` (terminating HTTPS for `whip.example.com` and forwarding `POST`/`PATCH`/`DELETE`/`OPTIONS` to `ingress:8085` with `flush_interval -1`).
  - Channel live streams are fail-closed on E2EE channels (`409 Conflict`, `error.code: e2ee_ingress_forbidden`).
  - Configure `mumbo-server` with the following environment variables:

| Variable | Default | Notes |
| --- | --- | --- |
| `MUMBO_INGRESS_PUBLIC_WHIP_URL` | `""` | Public HTTPS WHIP base URL returned to broadcasters (e.g., `https://whip.example.com/whip`). When empty, falls back to the URL returned by LiveKit Ingress. |
| `MUMBO_LIVE_MAX_CONCURRENT_STREAMS` | `2` | Maximum concurrent WHIP live stream reservations allowed per channel. |
| `MUMBO_LIVE_WHIP_IDLE_TTL` | `30m` | Idle expiration window before the background `WHIPReaper` deletes unused/non-publishing or stale-error WHIP Ingress endpoints and emits `live_stream_ended`. Set to `0` to disable background GC. Active `ENDPOINT_PUBLISHING` streams are never reaped. |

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

## Production HA Deployment Guide (`livekit-helm`)

For multi-node high availability (HA) production deployments, follow the official [LiveKit self-hosting docs](https://docs.livekit.io/home/self-hosting) and [`livekit/livekit-helm`](https://github.com/livekit/livekit-helm) chart (`https://helm.livekit.io`).

### Firewall & Port Matrix

| Port / Protocol | Purpose | Exposure / Proxy Rule |
| --- | --- | --- |
| `7880/tcp` | LiveKit signaling & Twirp API | Place behind TLS/WSS L7 load balancer / ingress |
| `7881/tcp` | ICE-TCP fallback | **CRITICAL: NEVER place behind an L7 TLS terminator or HTTP reverse proxy.** Expose directly (or L4 passthrough only) |
| `50000-60000/udp` | WebRTC ICE host media (or single mux `7882/udp`) | Expose directly to the public internet |
| `3478/udp` | Built-in TURN/UDP | Expose directly |
| `5349/tcp` (or `443/tcp`) | Built-in TURN/TLS | TLS with valid cert matching `turn.domain` (e.g., `turn.example.com`) |
| `6789/tcp` | Prometheus `/metrics` (LiveKit SFU) | Cluster/monitoring network only — **never public** |
| `6791/tcp` / `6792/tcp` | Dev Egress / Ingress Prometheus `/metrics` | Internal monitoring network only |

### Kubernetes (`livekit-helm`) & Multi-Region Checklist

- **`hostNetwork: true`**: Run LiveKit Pods with `hostNetwork: true` and **1 LiveKit Pod per node** so WebRTC ICE advertises node IPs directly without NAT/kube-proxy overhead.
- **Graceful draining**: Set `terminationGracePeriodSeconds: 18000` (up to 5h) so live voice rooms drain cleanly during rolling upgrades or node maintenance.
- **Redis HA**: Deploy **Redis Sentinel** or **Redis Cluster** (with optional TLS) shared by `livekit-server`, `egress`, and `ingress`. See commented examples in `deploy/livekit.prod.example.yaml`.
- **`regionaware` routing**: Set `region` and `node_selector` (`kind: regionaware`, `sort_by: sysload`, `algorithm: lowest` or `twochoice`, `sysload_limit: 0.7`, `regions` lat/lon list) in `livekit.prod.example.yaml`, paired with external GeoDNS or Anycast for signaling (`7880/WSS`).
- **TURN/TLS domain planning**: Terminate TURN/TLS on a dedicated DNS name (`turn.example.com`) with a valid public certificate matching `turn.domain`.

### Prometheus `ServiceMonitor` & Alerts

Expose `prometheus_port: 6789` (`/metrics`) on LiveKit SFU and scrape via `ServiceMonitor` (`release: prometheus`):

```yaml
apiVersion: monitoring.coreos.com/v1
kind: ServiceMonitor
metadata:
  name: livekit-server
  labels:
    release: prometheus
spec:
  selector:
    matchLabels:
      app.kubernetes.io/name: livekit-server
  endpoints:
    - port: metrics
      path: /metrics
      interval: 15s
```

Recommended companion availability alerts:

| Metric | Suggested Alert Threshold | Meaning |
| --- | --- | --- |
| `livekit_egress_available` | `< 1` for `2m` (critical when recording is enabled) | No Egress worker available to accept new recording jobs |
| `livekit_ingress_available` | `< 1` for `2m` (critical when ingest is enabled) | No Ingress worker available to accept RTMP/WHIP/URL streams |

### OSS `v1.14.1` Boundaries (Cloud-Only / Unimplemented)

| Feature | Status in Self-Hosted OSS `v1.14.1` | Mumbo Approach |
| --- | --- | --- |
| `MoveParticipant` / `ForwardParticipant` | Cloud-only stubs (`not implemented`) | Fallback to `RoomService.PerformRpc` (`mumbo.channel.switch`) / client multi-`Room` |
| Krisp NC / BVC | Cloud-only licensed feature | WebRTC AEC/NS/AGC + pluggable `NoiseCancellationProvider` |
| LiveKit Inference (STT/LLM/TTS gateway) | Cloud-only | Self-hosted Agent workers connect directly to your model APIs |
| Agent Insights | Cloud-only | OpenTelemetry (`OTLP`) traces/logs |
| SIP sensitive-input RPC | Returns `ErrUnimplemented` | Not relied upon in Mumbo OSS deployments |

## Pre-Deployment Checklist

1. Copy `livekit.prod.example.yaml` to a secret-managed path outside the repo (never commit live credentials).
2. Replace `turn.example.com`, `mumbo.example.com`, `REPLACE_WITH_API_KEY`, and `REPLACE_WITH_STRONG_SECRET`.
3. Provision valid TLS certificates for `cert_file` / `key_file` (or terminate TURN/TLS at your ingress).
4. Expose UDP `3478`, UDP `50000-60000` (or `7882/udp` mux), TCP `443` (or `5349`), and TCP `7881` (direct/L4, no L7 TLS termination) on the firewall; keep `6789/tcp` internal.
5. Configure Redis Sentinel/Cluster, `prometheus_port: 6789`, and matching `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`, and `LIVEKIT_URL` (`wss://...`) on `mumbo-server`.
