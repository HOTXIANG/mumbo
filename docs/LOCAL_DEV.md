# Local Development Guide

This guide covers running the LiveKit SFU, the Mumbo Go control plane (`server/`), and native clients locally.

---

## Prerequisites

- **Go**: version matching `server/go.mod` (installed via `brew install go` on macOS)
- **golangci-lint**: `brew install golangci-lint`
- **LiveKit CLI (`lk`)**: `brew install livekit-cli` (optional, useful for testing rooms/tokens)
- **Rust**: `rustup` with `cargo`, `rustfmt`, and `clippy` (for `core/` and `clients/linux/`)
- **Swift / Xcode**: Xcode 15+ or Swift 5.9+ (for `clients/apple/` on macOS)
- **Node.js / pnpm**: optional (only if working on `clients/web/`)
- **Docker**: optional (for Option B below, or Redis 7)

---

## 1. Start LiveKit SFU

### Option A: Run the Forked LiveKit Repository (Recommended)

By default, `scripts/dev-livekit.sh` expects the forked repository (`HOTXIANG/livekit`) at `/Users/hotxiang/Coding/livekit` (or `../livekit`). Override with `LIVEKIT_SRC_DIR` if yours lives elsewhere:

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

Verify server tests and lint:

```bash
make test-server
make lint
```

### AI-Native MCP Servers

`mumbo-server` exposes `/mcp` (Streamable HTTP) by default. You can also launch embedded stdio MCP servers for AI agents:

```bash
make dev-mcp-stdio      # Go control plane over stdio
make dev-desktop-mcp    # Rust desktop client debug bridge over stdio
make dev-apple-mcp      # Apple Swift client debug bridge over stdio
```

See [`AI_NATIVE.md`](AI_NATIVE.md) and [`.mcp.json`](../.mcp.json) for full playbooks and loopback HTTP bridge options.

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
