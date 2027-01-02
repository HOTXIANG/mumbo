# Local Development Guide

This guide covers running the LiveKit SFU, the Mumbo Go control plane (`server/`), and native clients locally.

---

## Prerequisites

- **Go**: version matching `server/go.mod` (installed via `brew install go` on macOS)
- **golangci-lint**: `brew install golangci-lint`
- **LiveKit CLI (`lk`)**: `brew install livekit-cli` (optional, useful for testing rooms/tokens)
- **Rust**: `rustup` with `cargo`, `rustfmt`, and `clippy` (for `core/` and `clients/linux/`)
- **Swift / Xcode**: Xcode 15+ or Swift 5.9+ (for `clients/apple/` on macOS)
- **Node.js / pnpm**: optional (only needed for `admin/` ops panel or `clients/web/`; default `go build` is Node-free)
- **Docker**: optional (for Option B below, or Redis 7)

---

## 1. Start LiveKit SFU

### Option A: Run the Forked LiveKit Repository (Recommended)

By default, `scripts/dev-livekit.sh` expects the forked repository (`mumbo-org/livekit`) at `/Users/hotxiang/Coding/livekit` (or `../livekit`). Override with `LIVEKIT_SRC_DIR` if yours lives elsewhere:

```bash
export LIVEKIT_SRC_DIR=/path/to/livekit
make dev-livekit
```

Under the hood, the script checks `$LIVEKIT_SRC_DIR/cmd/server` and runs:

```bash
go run ./cmd/server --dev --config deploy/livekit.local.yaml
```

(Default dev credentials: API key `devkey`, API secret `secret`, URL `ws://127.0.0.1:7880`, webhook URL `http://127.0.0.1:8080/api/v1/webhooks/livekit`.)

### Option B: Docker Compose (`deploy/docker-compose.dev.yml`)

If you prefer containers (or do not have the LiveKit source checked out):

```bash
docker compose -f deploy/docker-compose.dev.yml up -d redis livekit
```

This starts Redis 7 and `livekit/livekit-server` using [`deploy/livekit.dev.yaml`](../deploy/livekit.dev.yaml) (dev keys `devkey` / `secret`, webhook pointing to local `mumbo-server`).

To also run `mumbo-server` inside Docker Compose:

```bash
docker compose -f deploy/docker-compose.dev.yml --profile server up --build
```

---

## 2. Run the Go Control Plane (`server/`)

```bash
make dev-server
```

Or run directly with explicit environment variables:

```bash
cd server
MUMBO_LISTEN_ADDR=:8080 \
MUMBO_DATA_PATH=./data/channels.json \
LIVEKIT_URL=ws://127.0.0.1:7880 \
LIVEKIT_API_KEY=devkey \
LIVEKIT_API_SECRET=secret \
go run ./cmd/mumbo-server
```

`MUMBO_DATA_PATH` defaults to `./data/channels.json` for atomic JSON persistence across restarts. Set `MUMBO_DATA_PATH=""` to run with an in-memory channel store.

Quick smoke test:

```bash
curl http://127.0.0.1:8080/healthz
curl http://127.0.0.1:8080/api/v1/server
curl http://127.0.0.1:8080/api/v1/channels
curl http://127.0.0.1:8080/api/v1/presence
curl -X POST http://127.0.0.1:8080/api/v1/channels/root/token \
  -H 'Content-Type: application/json' \
  -d '{"identity":"alice","display_name":"Alice"}'
```

Channel and message access:

- Creating, editing, and deleting channels requires a login session (`POST /api/v1/auth/session`) whose account holds `write_acl`, for example through the `owner` or `admin` role. The admin API can also create and delete channels (`/api/v1/admin/channels`).
- Reading and sending messages requires a join token. Password-protected channels require a token issued for that channel.
- Roles, user records, and identity ACL rules grant permissions only to signed-in accounts (`usr_...` identities). On an unsigned guest name they can only restrict.
- Direct messages require a signed-in session. Set `MUMBO_GUEST_DIRECT_MESSAGES=true` to allow unsigned guests, but anyone can then read a guest's direct messages by reusing that guest's name.

Verify server tests and lint:

```bash
make test-server
make lint
```

### Admin Ops Panel (`admin/`)

The standalone operations panel is disabled by default (fail-closed) and never binds to ports `8081`–`8083` (reserved for client MCP debug bridges). Supported local topologies:

1. **Offline Mock Mode (no backend required)**:
   ```bash
   make dev-admin-mock
   ```
   Open the Vite dev URL and toggle Mock Mode on the login screen (demo token: `mock-admin-token`).

2. **Vite Dev Proxy → Local `mumbo-server`**:
   ```bash
   # Terminal 1: enable admin listener on 127.0.0.1:8090
   MUMBO_ADMIN_ENABLED=true \
   MUMBO_ADMIN_BOOTSTRAP_TOKEN=dev-admin-token \
   MUMBO_ADMIN_LISTEN_ADDR=127.0.0.1:8090 \
   make dev-server

   # Terminal 2: proxy /api, /readyz, /healthz to 127.0.0.1:8090
   MUMBO_ADMIN_API_TARGET=http://127.0.0.1:8090 make dev-admin
   ```

3. **Dedicated Loopback Listener with Disk Override (`MUMBO_ADMIN_UI_DIR`)**:
   ```bash
   cd admin && npm run build
   MUMBO_ADMIN_ENABLED=true \
   MUMBO_ADMIN_BOOTSTRAP_TOKEN=dev-admin-token \
   MUMBO_ADMIN_LISTEN_ADDR=127.0.0.1:8090 \
   MUMBO_ADMIN_UI_DIR="$PWD/dist" \
   make dev-server
   ```

4. **Single-Binary Embedded Build (`-tags adminui`)**:
   ```bash
   make build-admin-embedded
   cd server && \
     MUMBO_ADMIN_ENABLED=true \
     MUMBO_ADMIN_BOOTSTRAP_TOKEN=dev-admin-token \
     MUMBO_ADMIN_LISTEN_ADDR=127.0.0.1:8090 \
     ./mumbo-server
   ```
   To serve the panel under a sub-path on the main listener instead of `127.0.0.1:8090`, set `MUMBO_ADMIN_LISTEN_ADDR=""` and `MUMBO_ADMIN_MOUNT_PATH=/admin`.

   For production TLS termination and IP allowlisting in front of `127.0.0.1:8090`, see [`deploy/Caddyfile.admin.example`](../deploy/Caddyfile.admin.example).

   Verify admin UI and embed smoke test:
   ```bash
   make test-admin
   cd server && go test -race -tags adminui ./internal/adminui/...
   ```

### AI-Native MCP Servers

`mumbo-server` exposes `/mcp` (Streamable HTTP) by default. You can also launch embedded stdio MCP servers for AI agents:

```bash
make dev-mcp-stdio      # Go control plane over stdio
make dev-desktop-mcp    # Rust desktop client debug bridge over stdio
make dev-apple-mcp      # Apple Swift client debug bridge over stdio
```

See [`AI_NATIVE.md`](AI_NATIVE.md) and [`.mcp.json`](../.mcp.json) for full playbooks and loopback HTTP bridge options.

### Server-Side Audio Mixer (mumbo-mixer)

`mumbo-mixer` (`core/crates/mumbo-mixer`) is an optional standalone Rust media-plane worker (ADR-0009) that joins eligible non-E2EE voice rooms as the hidden service participant `mumbo-mixer`, subscribes to human microphone tracks, and publishes one 48 kHz stereo mix-minus track per `"mixed"` listener (`mumbo-mix:<listener_identity>`) with server-side per-speaker gains, mute, on-demand split-out, priority-speaker ducking, soft-clip limiting, and Opus DTX silence handling.

- **E2EE boundary:** E2EE channels are never joined or mixed; they always stay in direct per-speaker mode.
- **Graceful fallback:** When no healthy `mumbo-mixer` worker is registered (or heartbeats stop), `mumbo-server` automatically falls back to direct per-speaker audio (`mode: "direct"`, `reason: "mixer_unavailable"`).

Generate a throwaway shared secret (never commit real secrets) and start the stack with Docker Compose:

```bash
export MUMBO_MIXER_SHARED_SECRET="$(openssl rand -hex 32)"
docker compose -f deploy/docker-compose.dev.yml --profile server --profile mixer up --build
```

Or run `mumbo-mixer` natively against a local `mumbo-server` (requires a C++ toolchain and network access to fetch prebuilt WebRTC binaries for the opt-in `livekit` feature):

```bash
export MUMBO_MIXER_SERVER_URL="http://127.0.0.1:8080"
export MUMBO_MIXER_SHARED_SECRET="$(openssl rand -hex 32)"
cd core && cargo run --release -p mumbo-mixer --features livekit --bin mumbo-mixer
```

Run the pure-Rust offline DSP, room-graph, permission, and state-machine unit tests (no WebRTC, no network, no C++ toolchain):

```bash
cd core && cargo test -p mumbo-mixer
```

---

## 3. Run Client Modules

### Apple (`clients/apple/`)

```bash
cd clients/apple
swift test
```

See [`clients/apple/README.md`](../clients/apple/README.md) for opening the Swift Package in Xcode and enabling the LiveKit Swift SDK.

### Shared Rust Core (`core/`)

```bash
cd core
cargo fmt --check
cargo clippy -- -D warnings
cargo test
```

### Web (`clients/web/`, optional)

```bash
cd clients/web
# Once dependencies are configured:
npx tsc --noEmit
```

See [`clients/web/README.md`](../clients/web/README.md) for details.

---

## 4. Troubleshooting

- **Port 7880 already in use**: check for an existing `livekit-server` process or Docker container (`docker ps`).
- **Webhook delivery errors in LiveKit dev logs**: expected if `mumbo-server` is not running yet; start `make dev-server`. On Linux Docker, `host.docker.internal` may require `extra_hosts` (already configured in `deploy/docker-compose.dev.yml`).
- **Go version mismatch**: run `go version` and compare against `server/go.mod` and `../livekit/go.mod`.
