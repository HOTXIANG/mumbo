# Mumbo Protocol

This directory defines the wire contract between the Mumbo Go control plane (`server/`) and all native/web clients (`clients/`).

## Files

- [`openapi.yaml`](./openapi.yaml) — OpenAPI 3.1.0 specification for the Mumbo HTTP Control Plane API v1 (including `/mcp` Streamable HTTP endpoint).
- [`mcp.yaml`](./mcp.yaml) — Canonical Model Context Protocol (MCP `2025-03-26`) specification for both `mumbo-server` and the unified client debug bridges.
- [`voice-models.schema.json`](./voice-models.schema.json) — JSON Schema Draft 2020-12 contract for on-demand 48 kHz neural 3A / BVC voice model manifests ([ADR 0006](../docs/adr/0006-on-device-neural-3a-and-bvc.md)). Enforces strict `additionalProperties: false`, lowercase SHA-256 checksums, bounded `size_bytes`, path-traversal-safe `id` slugs, and HTTPS-only mirror URLs with no embedded userinfo.
- [`fixtures/voice-models/`](./fixtures/voice-models/) — Synthetic valid manifest ([`manifest.sample.json`](./fixtures/voice-models/manifest.sample.json)) and negative test vectors ([`invalid-cases.json`](./fixtures/voice-models/invalid-cases.json)) using RFC 2606 `example.invalid` URLs only. Voiceprint embeddings remain strictly device-only and are never carried in `openapi.yaml` or `mcp.yaml`.
- [`update-manifest.schema.json`](./update-manifest.schema.json) — JSON Schema Draft 2020-12 contract for `update-manifest.json` (v1) client update feeds published via direct GitHub Releases or user-configured HTTPS mirrors ([ADR 0007](../docs/adr/0007-in-app-client-updates.md)). Enforces `additionalProperties: false`, HTTPS-only URLs without embedded userinfo, 64-character lowercase hex SHA-256 checksums, bounded artifact sizes (`1..=1073741824`), path-traversal-safe `filename` basenames, and conditional `if`/`then`/`else` rules for downloadable versus `external_release_link` artifacts.
- [`fixtures/update-manifest/`](./fixtures/update-manifest/) — Synthetic valid manifest covering all 6 platforms ([`manifest.sample.json`](./fixtures/update-manifest/manifest.sample.json)) and negative test vectors ([`invalid-cases.json`](./fixtures/update-manifest/invalid-cases.json)) using RFC 2606 `example.invalid` URLs only. Generated and verified by [`scripts/generate_update_manifest.py`](../scripts/generate_update_manifest.py).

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
