# ADR 0008: Distributed Media Node Registry & Split Voice/Stream Routing

- **Status:** Accepted
- **Date:** 2026-12-27
- **Issue:** #769
- **Note:** ADR `0007` is reserved for update-manifest work (#762).

## Context

Mumbo's Go control plane (`server/`) previously bound a single global LiveKit SFU endpoint (`LIVEKIT_URL`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`) across token minting, Twirp room management, Ingress/Egress RPCs, and webhook signature verification. Operators scaling horizontally across regions or isolating bandwidth-heavy screen sharing and WHIP ingress from low-latency voice could not assign channels to separate LiveKit nodes without running isolated Mumbo instances and fragmenting users, roles, ACLs, and chat history.

## Decision

Keep a **single Mumbo control plane** (`mumbo-server`) owning authentication, users, roles, ACLs, the hierarchical channel tree, and persistent chat/attachments, and introduce a **Media Node Registry** (`media_nodes`).

### 1. Per-Channel Voice and Stream Node Bindings

Each channel optionally specifies:

- `voice_node_id` — LiveKit node hosting the real-time voice room (`mumbo-<id>`).
- `stream_node_id` — LiveKit node hosting live video/screen-share/WHIP ingress (`mumbo-live-<id>` when split from `voice_node_id`; reuses `mumbo-<id>` on the voice node when unsplit).

Resolution rules:

1. Effective voice node = `ch.VoiceNodeID` when non-empty, otherwise the `is_default` node (`"default"`).
2. Effective stream node = `ch.StreamNodeID` when non-empty, otherwise the effective voice node (so sharding a channel to node A keeps its voice and stream unsplit on node A) when node A advertises `"stream"`, otherwise the default node.
3. `stream_split = (voiceNode.ID != streamNode.ID)`.
4. When `stream_split` is `true`, live streams run in `mumbo-live-<id>` on `streamNode`, and clients request scoped live-room tokens via `POST /api/v1/channels/{id}/live/token` (`409 stream_not_split` when unsplit). To prevent collisions with channels whose names begin with `"live"` (e.g., `"Live Chat"`), `newChannelID` prefixes `ch-` onto `live`/`live-*` slugs, and `Store.ResolveRoom` performs a two-pass lookup where exact primary voice room matches (`ch.Room`) always win over `mumbo-live-<id>` prefix matches for legacy databases.

### 2. Single-Node Backward Compatibility

On startup, if the registry contains no nodes (or no default node), Mumbo auto-seeds `id: "default"` (`is_default: true`, `enabled: true`, `capabilities: ["voice", "stream"]`) from `LIVEKIT_URL`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`, and optional `MUMBO_INGRESS_PUBLIC_WHIP_URL`. Channels with empty/null `voice_node_id` and `stream_node_id` transparently resolve to `"default"`.

### 3. `iss`-Keyed Multi-Node Webhook Verification

Each `media_nodes` row enforces a unique index on non-empty `api_key`. Inbound `POST /api/v1/webhooks/livekit` requests:

1. Peek the JWT `iss` (`api_key`) via `livekit.PeekWebhookAPIKey` **without** trusting any claim before signature verification.
2. Look up the unique owning node in `NodeRegistry` by `api_key`. Unknown or disabled nodes are rejected with `401 invalid_webhook_signature` (never falling back to a blind single global secret or looping across secrets).
3. Delegate signature and optional SHA-256 body-hash verification strictly to that node's `Minter.Verify`.
4. Correlate both `mumbo-<id>` and `mumbo-live-<id>` webhook events to `channel_id` while **excluding** `mumbo-live-<id>` viewers from voice participant presence (`GET /api/v1/presence`) and voice `max_users` capacity checks.

### 4. Secret Handling & Redaction Invariants

- `api_secret` is strictly **write-only** on admin endpoints (`POST/PATCH /api/v1/admin/nodes*`), tagged `json:"-"` on `MediaNode`, and never returned in HTTP responses, SSE streams, audit logs, event ring buffers, or MCP tool outputs.
- Raw `api_key` values are also excluded from HTTP responses (only `has_api_key` and a short non-sensitive hint are exposed), audit logs, event ring buffers, and MCP outputs.
- JSON persistence uses atomic temp-file write -> `fsync` -> `close` -> `rename` with `0o600` file permissions.

### 5. Lifecycle, Delete Guards, and WHIP Routing

- `DELETE /api/v1/admin/nodes/{id}` protects the default node (`400 default_node_protected`) and rejects deleting any node bound to channels (`409 node_in_use`) unless `reassign_to=<target>` (validated enabled + capable) or `force=true` (clears bindings back to default) is supplied.
- WHIP sessions record the owning `NodeID` at creation so `DELETE /api/v1/channels/{id}/live/whip/{ingressID}` and `WHIPReaper` always invoke `DeleteIngress` on the exact SFU node where the ingress was created, even after channel reassignment.

## Consequences

- Horizontal multi-region sharding and dedicated video/WHIP SFU offloading work under one control plane with no LiveKit SFU fork changes.
- Reassigning a channel's node applies to new joins and new streams without forcibly evicting active participants.
- Future evolution can build automated placement policies, cross-node E2EE key distribution, and admin UI management (`dist-2`) on top of this registry.
