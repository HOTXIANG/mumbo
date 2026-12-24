# Mumbo Protocol

This directory defines the wire contract between the Mumbo Go control plane (`server/`) and all native/web clients (`clients/`).

## Files

- [`openapi.yaml`](./openapi.yaml) — OpenAPI 3.1.0 specification for the Mumbo HTTP Control Plane API v1 (including `/mcp` Streamable HTTP endpoint).
- [`mcp.yaml`](./mcp.yaml) — Canonical Model Context Protocol (MCP `2025-03-26`) specification for both `mumbo-server` and the unified client debug bridges.

## Architecture Split

- **Control plane (`mumbo-server`)** handles server metadata, the hierarchical channel tree, channel CRUD, access-token minting, and LiveKit webhook ingestion.
- **Media plane (LiveKit SFU)** handles WebRTC transport, audio/video forwarding, participant presence, and real-time tracks.

Every Mumbo channel maps deterministically to a LiveKit room via `room_name` (for example, channel `root` maps to `mumbo-root`). Clients call `POST /api/v1/channels/{id}/token` to receive a signed LiveKit JWT scoped to that room, then connect directly to the LiveKit URL returned in the response.

## Versioning

- All API routes are prefixed with `/api/v1` (except `/healthz`).
- Additive fields may be introduced within `v1`; clients should ignore unknown JSON fields.
- Breaking changes require a new major path prefix (`/api/v2`) and a corresponding `protocol_version` bump in `GET /api/v1/server`.

## Conventions

- Request and response bodies use `application/json` (UTF-8).
- Timestamps use RFC 3339 UTC format (`date-time`).
- Errors follow the shared envelope:

```json
{
  "error": {
    "code": "channel_not_found",
    "message": "channel not found"
  }
}
```
