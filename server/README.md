# Mumbo Control Plane Server

Go HTTP control plane for Mumbo (`github.com/mumbo-org/mumbo/server`). It manages the hierarchical channel tree, exposes server discovery metadata, mints LiveKit room join tokens, and verifies inbound LiveKit webhooks.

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
| `LIVEKIT_RPC_TIMEOUT` | `5s` | Per-attempt HTTP timeout for LiveKit Twirp RoomService RPC calls |
| `LIVEKIT_RPC_MAX_ATTEMPTS` | `3` | Maximum attempts for retryable LiveKit Twirp RPC calls |
| `LIVEKIT_RPC_RETRY_BASE_DELAY` | `100ms` | Initial exponential backoff delay before applying full jitter |
| `LIVEKIT_RPC_RETRY_MAX_DELAY` | `2s` | Maximum backoff delay cap between LiveKit Twirp RPC retries |
| `LIVEKIT_TOKEN_REVOCATION_ENABLED` | `false` | Optional flag advertising LiveKit SFU `token_revocation` usage |
| `LIVEKIT_TOKEN_REVOCATION_TTL` | `0s` | Optional revocation retention TTL (`>= 0`; `0` defers to LiveKit default `11m10s`, set above `MUMBO_TOKEN_TTL` in production) |
| `MUMBO_MCP_ENABLED` | `true` | Enable native Streamable HTTP MCP endpoint |
| `MUMBO_MCP_PATH` | `/mcp` | HTTP path for the MCP endpoint |
| `MUMBO_MCP_AUTH_TOKEN` | _(empty)_ | Optional `Authorization: Bearer` token protecting `/mcp` |
| `MUMBO_MCP_DEBUG_TOOLS` | `true` | Enable synthetic `simulate_webhook` and `reset_dev_state` tools (set `false` in production) |
| `MUMBO_MCP_ADMIN_TOOLS` | `false` | Enable operator/admin MCP tools (moderation, bans, allowlist, Egress/Ingress, privileged tokens, readiness/overview/audit/config; fail-closed by default, set `true` explicitly in trusted/dev environments) |
| `MUMBO_MCP_STDIO` | `false` | Serve MCP over stdin/stdout (logs redirected to stderr) |

## Endpoints

- `GET /healthz` — liveness probe
- `GET /api/v1/server` — server metadata and LiveKit endpoint
- `GET /api/v1/channels` — list channels in deterministic tree order
- `POST /api/v1/channels` — create a channel under a parent (defaults to `root`)
- `DELETE /api/v1/channels/{id}` — delete a leaf channel (`root` is protected)
- `POST /api/v1/channels/{id}/token` — mint a signed LiveKit JWT for the channel's room
- `POST /api/v1/webhooks/livekit` — receive and verify LiveKit webhook events
- `POST /mcp` — native MCP (`2025-03-26`) Streamable HTTP JSON-RPC 2.0 endpoint
- `DELETE /mcp` — close an MCP Streamable HTTP session

See [`../protocol/mcp.yaml`](../protocol/mcp.yaml) and [`../docs/AI_NATIVE.md`](../docs/AI_NATIVE.md) for tools, resources, prompts, `--mcp-stdio`, and the `cmd/mumbo-mcp` proxy CLI.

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
