# Mumbo Control Plane Server

Go HTTP control plane for Mumbo (`github.com/HOTXIANG/mumbo/server`). It manages the hierarchical channel tree, exposes server discovery metadata, mints LiveKit room join tokens, and verifies inbound LiveKit webhooks.

Contract specification: [`../protocol/openapi.yaml`](../protocol/openapi.yaml).

## Environment Variables

| Variable | Default | Description |
| --- | --- | --- |
| `MUMBO_LISTEN_ADDR` | `:8080` | HTTP listen address |
| `MUMBO_SERVER_NAME` | `Mumbo` | Display name returned by `/api/v1/server` |
| `MUMBO_SERVER_VERSION` | `0.1.0` | Version returned by `/api/v1/server` |
| `MUMBO_TOKEN_TTL` | `2h` | LiveKit join token validity duration |
| `MUMBO_SHUTDOWN_TIMEOUT` | `10s` | Graceful shutdown drain timeout |
| `LIVEKIT_URL` | `ws://localhost:7880` | LiveKit SFU WebSocket URL advertised to clients |
| `LIVEKIT_API_KEY` | `devkey` | LiveKit API key for signing tokens and verifying webhooks |
| `LIVEKIT_API_SECRET` | `secret` | LiveKit API secret (use a strong secret in production) |

## Endpoints

- `GET /healthz` — liveness probe
- `GET /api/v1/server` — server metadata and LiveKit endpoint
- `GET /api/v1/channels` — list channels in deterministic tree order
- `POST /api/v1/channels` — create a channel under a parent (defaults to `root`)
- `DELETE /api/v1/channels/{id}` — delete a leaf channel (`root` is protected)
- `POST /api/v1/channels/{id}/token` — mint a signed LiveKit JWT for the channel's room
- `POST /api/v1/webhooks/livekit` — receive and verify LiveKit webhook events

## Local Development

```bash
go run ./cmd/mumbo-server
```

## Verification

```bash
go mod tidy
go vet ./...
go test -race -v ./...
go build ./cmd/mumbo-server
golangci-lint run
```

## Container Build

```bash
docker build -t mumbo-server .
docker run --rm -p 8080:8080 \
  -e LIVEKIT_URL=ws://host.docker.internal:7880 \
  -e LIVEKIT_API_KEY=devkey \
  -e LIVEKIT_API_SECRET=secret \
  mumbo-server
```
