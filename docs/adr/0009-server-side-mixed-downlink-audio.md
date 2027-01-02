# ADR 0009: Default Server-Side Mixed Downlink Audio & On-Demand Per-User Split-Out

- **Status:** Accepted
- **Date:** 2027-01-01
- **Issue:** #1035, #1044
- **Related:** ADR `0008` (distributed media nodes, `docs/adr/0008-distributed-media-nodes.md`), ADR `0002` (native client SDKs).

## Context

Every Mumbo client in a voice channel currently subscribes to one LiveKit audio track per remote speaker. As rooms grow, client CPU, Opus decode fan-out, jitter-buffer count, packet overhead, and downlink bandwidth all scale linearly with the number of speakers. Mobile and low-power devices pay the most for this, even though most listeners only ever need a single, well-balanced mix.

Mumbo must reduce downlink cost without forking the LiveKit SFU, without adding CGo to the Go control plane, and without weakening the end-to-end encryption (E2EE) guarantees of channels that require SFrame.

## Decision

Introduce **default server-side mixed downlink audio** produced by a standalone media-plane worker (`mumbo-mixer`, implemented in Rust under `core/crates/mumbo-mixer` in a separate issue), coordinated by the pure-Go control plane (`mumbo-server`) through an authenticated internal HTTP contract. Listeners keep the ability to **split out** individual speakers on demand.

### 1. Hidden Service Participant & Per-Listener Track Naming

- The mixer worker joins each assigned non-E2EE voice room (`mumbo-<id>`) as a single **hidden** LiveKit participant with the reserved identity `mumbo-mixer` (reserved with a case-insensitive, whitespace-trimmed match).
- For every listener it publishes one downlink track named `mumbo-mix:<listener_identity>`, where `<listener_identity>` is exactly the identity embedded in that listener's minted join JWT (`JoinTokenResponse.identity`). Clients subscribe only to their own `mumbo-mix:<identity>` track (`JoinTokenResponse.audio_mix.mix_track_name`) and no longer subscribe to per-speaker raw tracks while in mixed mode.
- Public endpoints reject `mumbo-mixer` as a caller identity with `403 reserved_identity` (token mint/refresh and audio-mix preferences), so ordinary clients cannot impersonate the worker, and mixer join JWTs never authenticate any other control-plane endpoint.

### 2. Media Format & Processing

- **48 kHz stereo mix-minus**: each listener's mix contains every other active speaker but never the listener's own voice.
- **20 ms frames / 960 samples per channel**, encoded as Opus with **DTX** enabled so silent periods cost near-zero bandwidth.
- A **C1-continuous soft-clipping limiter** on the summed bus prevents hard clipping when many speakers talk at once.
- **Priority-speaker ducking** attenuates non-priority speakers while a priority speaker is active (`MixerRoomAssignment.priority_speakers`, reserved and currently always `[]`).
- Per-speaker listener preferences (`volume` in `0.0..3.0`, default `1.0`; `muted`, default `false`) are applied **inside** the server mix, so volume and local mute stay in mixed mode by default.

### 3. Downlink Mode Resolution (Deterministic Precedence)

Token mint/refresh (`POST /api/v1/channels/{id}/token`, `/token/refresh`) accept an optional `preferred_audio_mix_mode` (`mixed` | `direct`; any other non-empty value returns `400 invalid_audio_mix_mode`) and always return an `audio_mix` descriptor (`mode`, `reason`, `mixer_identity`, `mix_track_name`, `sample_rate_hz: 48000`, `channels: 2`). The effective mode is resolved in this exact order:

1. **E2EE fail-closed:** when the channel has `e2ee_enabled: true` or `e2ee_mode != "none"`, the mode is `direct` with `reason: "e2ee"`, even when `mixed` was requested.
2. **Mixer unavailable:** when `MUMBO_MIXER_ENABLED=false`, `MUMBO_MIXER_SHARED_SECRET` is unset, or no worker covering the channel's effective ADR-0008 `voice_node_id` has a heartbeat within `MUMBO_MIXER_HEARTBEAT_TTL` (`now - last_seen_at <= TTL`), the mode is `direct` with `reason: "mixer_unavailable"`.
3. **Client override:** a `preferred_audio_mix_mode: "direct"` request yields `direct` with `reason: "client_override"`.
4. **Default:** otherwise `mixed` with `reason: "default"`.

Clients **always** send an explicit `preferred_audio_mix_mode` (`"mixed"` or `"direct"`) on both initial token mint and token refresh so the requested downlink mode is unambiguous. A non-empty `preferred_audio_mix_mode` is also stored as the listener's preferred mode (bumping the listener's `revision` only when it changes) so the mixer learns it. When the field is **omitted** (for legacy callers and older refresh flows), step 3 preserves the listener's previously **stored** preferred mode (from an earlier token request or `PUT .../audio-mix/preferences`), so a refresh never silently flips a `direct` listener back to `mixed` while the mixer keeps treating it as `direct` (falling back to `"mixed"` when none is stored). The token, `GET .../audio-mix/preferences`, and mixer assignments therefore always agree; if an explicit request cannot be stored (store full with nothing evictable), the token reports the mode the mixer will actually apply instead of the unstored request.

`GET /api/v1/server` exposes a non-sensitive `capabilities` object: `server_audio_mix` is `true` only when the mixer is enabled, the shared secret is configured, and at least one worker heartbeat is healthy, and `default_downlink_audio_mode` is `mixed` if and only if `server_audio_mix` is `true`. The MCP `server_info` tool mirrors these fields plus a `mixer_healthy_workers` count. It never exposes worker IDs, addresses, secrets, or tokens.

### 4. E2EE Boundary (Fail-Closed)

- The mixer **never** joins an E2EE room: E2EE channels are excluded from assignments, and `POST /api/v1/internal/mixer/room-token` rejects them with `409 e2ee_room_forbidden`.
- `PUT .../audio-mix/preferences` with an explicit `mode: "mixed"` on an E2EE channel returns `409 e2ee_mix_forbidden`. `direct` and per-speaker preferences are still stored, but the effective mode stays `direct` / `e2ee`.
- When a live channel transitions from non-E2EE to E2EE (later updates of an already-E2EE channel do not repeat it), the control plane immediately (asynchronously, fail-closed) calls LiveKit `RemoveParticipant` for `mumbo-mixer` in that voice room; "not found" is ignored and the channel update is never blocked.
- The control plane never receives, stores, or handles plaintext E2EE keys for mixing purposes.

### 5. Per-Listener Preferences & Anti-Double-Audio Handshake

`GET/PUT/DELETE /api/v1/channels/{id}/audio-mix/preferences` are authenticated by an active, unexpired join JWT for that channel's voice room (`joinBearerAuth`):

- `401 unauthorized` for a missing, invalid, or expired token; `403 forbidden` when the token room does not match the channel (or is a loopback token); `403 identity_mismatch` when an `identity` query parameter, `X-Mumbo-Identity` header, or body `identity` names someone other than the token identity; `403 reserved_identity` for `mumbo-mixer`; `404 channel_not_found`.
- `PUT` accepts `mode?` and `speakers?` (which, when present, **replaces** the whole map). It allows at most 128 speakers, keys of 1..128 bytes with no leading or trailing whitespace, no control characters, and never `mumbo-mixer`, and `volume` values that are finite and within `[0.0, 3.0]`. Violations return `400 invalid_audio_mix_preference`, and an exhausted store returns `503 audio_mix_store_full`.
- `DELETE` resets mode and speakers to defaults and returns `200` with the reset state. When the caller has no stored preferences it is an allocation-free no-op (revision unchanged, no record created, no mixer wakeup), so it cannot be used to exhaust the store.
- Revisions are allocated from a single server-wide monotonic counter, so each listener's `revision` is strictly increasing (values may skip) even across eviction and recreation.
- The preference store is bounded; when full, the least-recently-updated record whose listener is **not currently connected** to the room (presence probe) and that has been idle for at least 10 minutes is evicted and the generation is bumped so the owning mixer refetches. Live listeners are never evicted; if nothing qualifies, writes return `503 audio_mix_store_full`. Known limitation: the eviction scan is O(n) under the store lock and only runs at capacity.
- Every `PUT`/`DELETE` atomically increments a **monotonic** per-`(room_name, listener_identity)` `revision` (never decreasing) and wakes assignment long-polls.
- **Live in-room mode hot-switching:** listeners in a non-E2EE channel may switch `"mixed" <-> "direct"` live via `PUT /api/v1/channels/{id}/audio-mix/preferences` (`{ "mode": "direct" }` or `{ "mode": "mixed" }`) without disconnecting from LiveKit or re-minting a join token.
- The owning mixer acknowledges applied state via `applied_revision`. `sync_state` is:
  - `unavailable` when the mode is forced `direct` by `e2ee` or `mixer_unavailable`;
  - `applied` when `reason == "client_override"` (even if `applied_revision < revision`), so a live switch to `mode: "direct"` converges immediately instead of staying stuck in `pending` when the room drops to zero `mixed` listeners and no mixer is assigned to call `/ack`;
  - `applied` when `applied_revision >= revision`, and otherwise `pending`, for `mixed` listeners (`reason == "default"`).

Split-out and re-fold use the revision/ack handshake so a speaker is never heard twice:

- **Split-out** (`split: false -> true`): the client sends `PUT` with `split: true`, waits until `applied_revision >= revision` (the mixer has confirmed it excluded the speaker from `mumbo-mix:<listener_identity>`), and **only then** subscribes to that speaker's raw SFU track. Split-out is meant for local per-user DSP/FX or an explicit manual split.
- **Re-fold** (`split: true -> false`): the client **first** unsubscribes from the speaker's raw SFU track, then sends `PUT` with `split: false` so the mixer re-adds the speaker.

### 6. Internal Control Contract (`mumbo-server` <-> `mumbo-mixer`)

All `/api/v1/internal/mixer/*` routes require `Authorization: Bearer <MUMBO_MIXER_SHARED_SECRET>` (OpenAPI scheme `mixerSharedSecretAuth`), verified with `crypto/subtle.ConstantTimeCompare`. Checks run in this order: `503 mixer_auth_not_configured` when the secret is unset (fail closed), `401 unauthorized` for a missing or wrong bearer, and `503 mixer_disabled` when `MUMBO_MIXER_ENABLED=false`. Every response carries `Cache-Control: no-store`. `worker_id` is 1..128 characters of `[A-Za-z0-9._:-]`.

| Endpoint | Purpose |
| --- | --- |
| `POST /api/v1/internal/mixer/heartbeat` | Registers or refreshes worker liveness (`worker_id`, `node_ids` defaulting to `["default"]` and validated against the ADR-0008 registry, `active_rooms`, `version`, `capacity_rooms`). Returns `accepted`, `server_time`, `heartbeat_ttl_seconds`, and `assigned_rooms`. |
| `GET /api/v1/internal/mixer/assignments` | Change-driven long-poll (`worker_id`, optional `node_id`, `wait_ms` in `[0, 25000]`, `since` generation). Returns `generation` plus room assignments with `listeners[]` (`identity`, `mode`, `revision`, `applied_revision`, `speakers`). |
| `POST /api/v1/internal/mixer/room-token` | Mints a `mumbo-mixer` join token on the channel's voice node: `Hidden: true`, `canPublish`, `canSubscribe`, `canPublishData: false`, `canPublishSources: [microphone]`, TTL `MUMBO_MIXER_TOKEN_TTL`. |
| `POST /api/v1/internal/mixer/ack` | Idempotently and monotonically advances `applied_revision`. Stale acks are ignored (still `200`), and `applied_revision > revision` returns `400 invalid_revision`. |

Unregistered or expired workers receive `409 worker_not_registered`. A worker that requests a token for a channel whose voice node it does not cover receives `409 node_not_served`. `room-token` and `ack` also enforce rendezvous **ownership**: a healthy worker that covers the node but does not own the room receives `409 room_not_owned`, so two `mumbo-mixer` sessions can never displace each other on the SFU. `ack` for a `room_name` that maps to no channel returns `404 channel_not_found`. Split live rooms (`mumbo-live-*`), loopback rooms (`mumbo-loopback-*`), and mismatched room names are rejected with `400 invalid_room` and never appear in assignments.

### 7. ADR-0008 Multi-Node Routing

- Workers declare the ADR-0008 `node_id`s they serve. Health is evaluated **per node**: a node has a healthy mixer if at least one worker covering it has heartbeated within the TTL.
- Each eligible room is deterministically owned by exactly one healthy worker that covers the room's voice node, chosen by **rendezvous (highest-random-weight) hashing** on `worker_id + room_name`. Ownership moves automatically when workers join, expire, or change coverage.
- Assignments carry the owning node's `ws_url`, and room tokens are minted with that node's minter, so mixers always connect to the SFU that actually hosts the voice room.
- **Same-room coexistence & zero-idle-mixer rule:** listeners in the same non-E2EE voice room may independently choose `mode: "mixed"` or `mode: "direct"` and coexist seamlessly. Both `GET /api/v1/internal/mixer/assignments` and `POST /api/v1/internal/mixer/heartbeat` (`assigned_rooms`) assign a room to `mumbo-mixer` **only** when at least one live non-mixer listener (or stored preference listener when presence tracking is unavailable) has effective requested mode `"mixed"`. Rooms where every live listener requested `"direct"` are skipped so `mumbo-mixer` never joins and idles in all-direct rooms. Whenever `>= 1` live non-mixer listener requests `"mixed"`, `listeners[]` still includes **all** live non-mixer listeners in that room with their individual `"mixed"` / `"direct"` modes, `revision`, `applied_revision`, and `speakers`, so `mumbo-mixer` continues subscribing to `"direct"` listeners' microphones (letting `"mixed"` listeners hear them) while publishing `mumbo-mix:<listener_identity>` only for `"mixed"` listeners.

### 8. `mumbo-mixer` Exclusion List

The mixer identity is invisible to product-level accounting. It is excluded from:

- `GET /api/v1/presence` and admin / MCP live participant lists.
- Live ACL / RBAC permission sync (`syncChannelACLs`, `syncIdentityPermissions`, `applyParticipantPermissions`): the mixer is never kicked, re-granted, or track-muted by channel ACL or role changes.
- Public, admin, and MCP participant move; admin and MCP kick / mute / deafen; admin subscription updates; admin grant tokens; and MCP `mint_token` tools (`reserved_identity`).
- Channel `max_users` capacity checks (token mint/refresh, participant move, and admin room operations).
- `TempChannelReaper`: a temporary channel is never kept alive by the mixer alone.
- `operationalCounts` / `active_users`.
- Read cursors and unread counts (`ListChannelReadCursors`; `GetReadCursor` / `SetReadCursor` are rejected).
- SSE presence join/leave events on both the webhook path and the periodic reconciliation path.

### 9. Secret & JWT Redaction

- `MUMBO_MIXER_SHARED_SECRET` appears in `GET /api/v1/admin/config` only as `mixer_shared_secret: {configured, redacted: true, source}`, with no `masked` substring. The server never logs the `Authorization` header or the secret.
- Raw minted mixer JWTs are never logged, audited, retained, or written to event ring buffers or MCP outputs. The sensitive-key redactor treats any key containing `secret` (including `mixer_shared_secret`) as sensitive.

### 10. Configuration

| Env var | Type | Default | Notes |
| --- | --- | --- | --- |
| `MUMBO_MIXER_ENABLED` | bool | `true` | Master switch; `false` forces `direct` / `mixer_unavailable` and `503 mixer_disabled` on internal routes. |
| `MUMBO_MIXER_SHARED_SECRET` | string | unset | Required for internal routes. Unset means every internal route fails closed with `503 mixer_auth_not_configured` and downlink falls back to `direct` / `mixer_unavailable`. |
| `MUMBO_MIXER_HEARTBEAT_TTL` | duration | `15s` | Bounded to `[5s, 120s]`. |
| `MUMBO_MIXER_TOKEN_TTL` | duration | `2h` | Must be positive. |

The admin config exposes these as `mixer_enabled`, `mixer_shared_secret` (redacted), `mixer_heartbeat_ttl_seconds`, and `mixer_token_ttl_seconds`.

### 11. Implementation Constraints

- `mumbo-server` stays **100% pure Go** (`CGO_ENABLED=0`), using only the standard library and existing dependencies. All audio DSP lives in the separate Rust worker.
- **Zero LiveKit SFU fork modifications.** The design uses only standard LiveKit grants (`hidden`, publish/subscribe permissions, `canPublishSources`), participant identities, track names, and webhooks.
- All new request and response fields are additive and optional, so existing clients keep working in direct mode unchanged.

## Consequences

- Listeners in large non-E2EE rooms decode a single 48 kHz stereo Opus stream instead of one stream per speaker, which cuts client CPU, battery use, and downlink bandwidth, and DTX keeps silent rooms nearly free.
- E2EE channels keep their zero-knowledge guarantee and always use per-speaker direct subscription.
- If no mixer is running or all heartbeats expire, the system degrades safely to today's direct mode, with an explicit `reason` so clients can explain the state.
- Operators run and scale mixer workers per ADR-0008 media node. Rendezvous hashing spreads rooms evenly and rebalances without central coordination.
- The server-side mix adds one encode and decode hop of latency, and it requires trusted mixer infrastructure with access to non-E2EE audio. Listeners who need raw per-speaker audio use split-out or `preferred_audio_mix_mode: "direct"`.
- Future work: the Rust `mumbo-mixer` worker, client adoption of `audio_mix` and the split-out handshake, populating `priority_speakers` from channel roles, and admin UI visibility into mixer health.
