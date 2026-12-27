# NeoMumble vs. LiveKit Business Logic & Architecture Audit

- **Tracking Issue**: [`#201`](https://github.com/mumbo-org/mumbo/issues/201) (Part of [`#18`](https://github.com/mumbo-org/mumbo/issues/18))
- **Verified `main` Baseline**: `ef7ff24`
- **LiveKit OSS Compatibility Baseline**: `livekit/livekit` `v1.14.1` (sibling mirror `mumbo-org/livekit`)
- **Related Master Docs**: [`../ARCHITECTURE.md`](../ARCHITECTURE.md), [`livekit-official-roadmap.md`](livekit-official-roadmap.md) (`#234`), [`audio-plugin-mixer-livekit.md`](audio-plugin-mixer-livekit.md), [`neomumble-ui-migration.md`](neomumble-ui-migration.md), [`../UI_DESIGN_RULES.md`](../UI_DESIGN_RULES.md)
- **Related ADRs**: [`ADR 0001`](../adr/0001-livekit-backend.md), [`ADR 0002`](../adr/0002-native-client-sdks.md), [`ADR 0003`](../adr/0003-ai-native-mcp.md), [`ADR 0004`](../adr/0004-cross-channel-audio.md) (Proposed)

> **Scope & Decision Discipline**: This document audits NeoMumble (`HOTXIANG/mumble-iphoneos`) business logic, state machines, audio/network lifecycles, and data ownership against Mumbo's **Go Control Plane (`server/`) + LiveKit SFU** architecture as implemented on `main` (`ef7ff24`). It does **not** make unapproved architectural selections for open questions; every unresolved trade-off is linked to its tracking issue (`#18`–`#32`, `#209`, `#215`, `#216`) or ADR.

---

## 1. Core Paradigm Shift Overview

| Dimension | NeoMumble (`HOTXIANG/mumble-iphoneos` / Murmur) | Mumbo (`server/` Go Control Plane + LiveKit SFU) | Structural Difference & Business Impact |
| --- | --- | --- | --- |
| **Topology** | Single stateful process hosts control and media | Split **Control Plane** (HTTP/REST/SSE) + **Media Plane** (WebRTC SFU) | Clients must handle dual-plane consistency and split-brain failures |
| **Connection Model** | 1 persistent TLS TCP + 1 UDP voice tunnel | Control-plane API/SSE stream + 1 WebRTC `PeerConnection` per active `Room` | No global persistent voice socket; cross-room features require explicit redesign |
| **Channel Switching** | In-band `UserState(channel_id)` with zero disconnect | Flat rooms: leave old `Room` → mint target JWT → join new `Room` | Non-atomic switch window and stale-room callback hazards (`#193` / `#194`) |
| **Cross-Channel Presence** | Server pushes entire channel tree and user states | LiveKit `Room` only exposes current-room participants; webhooks aggregate into `server/` | Requires webhook → SSE fan-out (`#190` / `#197`) and periodic reconciliation (`#206` / `#220`) |
| **Identity & Session Key** | X.509 cert SHA-1 (`userHash`) + ephemeral integer `session` | Control-plane `user_id` / JWT `identity` + transient `participant.sid` | Ephemeral session IDs and platform cert handles must never be long-term keys |
| **Permission Enforcement** | In-memory 15-bit inherited ACL + `#password`/`#!token` magic groups | Control-plane pre-check + JWT `VideoGrant` + live `RoomService` RPC updates | Post-join ACL changes do **not** invalidate active JWTs automatically |
| **Cross-Channel Audio** | Single-socket multiplexing (listen, link, whisper, priority) | Isolated flat rooms; listen requires $N+1$ subscribe-only `Room`s or logical room merge | Mobile battery/thermal and singleton OS audio-session constraints ([`ADR 0004`](../adr/0004-cross-channel-audio.md)) |
| **Disconnect Recovery** | UDP 8 s → TCP fallback + 30 s ping + `5/15/30/60/120/300s` backoff | WebRTC ICE restart + TURN/TLS + BWE/DTX/FEC + explicit JWT refresh | Must prevent app-vs-SDK double reconnect storms and handle half-dead states |
| **Audio Engine / Rack** | Direct CoreAudio/HAL/VPIO + Speex + 4+$N$ track rack + sidechain | WebRTC ADM/APM owns capture & AEC clock; SDK delegates expose `input` and `masterBus` | Per-remote PCM DSP, pre-fader sidechain, and first-syllable clipping require special design |
| **Chat / Probes / Debug** | Inline TCP HTML/Base64, 12-byte UDP ping, private WS `:54296` | `TextStream`/`ByteStream` are room-scoped & ephemeral; history/PMs need control plane; unified MCP | Native LiveKit additions: ACL-gated screen share/video (`#175`), SFrame E2EE (`#174`), Agents/Egress/Ingress |

---

## 2. Implementation Status Snapshot (`main` @ `ef7ff24`)

The table below reconciles the `#189`–`#193`, `#206`–`#219`, `#226`–`#232`, `#234`, and `#247`–`#251` workstreams against actual commits on `main` (`ef7ff24`).

| Issue | Status on `ef7ff24` | Merged PR / Commit | Domain | Key Landed Reality / Remaining Note |
| --- | --- | --- | --- | --- |
| `#189` | Landed | `#198` (`5953078`) | 6 | Subscribes and plays back remote audio tracks in `mumbo-voice` LiveKit adapter |
| `#190` | Landed | `#197` (`9b4d98c`) | 1 | Control-plane SSE stream (`GET /api/v1/events`) and client auto-sync |
| `#191` | Landed | `#195` (`508969f`) | 6 | Starts mic transmission on join in VoiceActivity mode + PTT hotkey on Windows |
| `#192` | Landed | `#196` (`3101683`) | 1 | Syncs remote participants from `mumbo_voice` and `/api/v1/presence` into Windows UI |
| `#193` | Landed | `#194` (`0e09392`) | 1 | Disconnects active voice session before joining another channel on Windows |
| `#200` | Landed | `#203` (`f7a0797`) | 6 | Apple PTT hotkey, mic permission UX, and mute rollback |
| `#206` | Landed | `#220` (`1239b95`) | 1 | Periodic LiveKit room-to-presence reconciler & ghost participant sweeper |
| `#207` | Landed | `#221` (`30643be`) | 1, 3 | Atomic `PATCH /api/v1/channels/{id}` and PBKDF2-SHA256 channel password gate |
| `#208` | **Code landed; Issue still open (`question`)** | `#258` (`37c0283`) | 2 | `MUMBO_IDENTITY_CONFLICT_POLICY`, `POST /api/v1/channels/{id}/token/refresh`, `RevokeParticipantTokens` (`revoke_token_ts`); Issue remains open for maintainer sign-off on final multi-device product policy (`#19`) |
| `#209` | **In progress (not yet on `ef7ff24`)** | — | 3 | Inherited channel ACL evaluation & live `RoomService` grant sync (`#25`) |
| `#210` | Landed | `#225` (`4086327`) | 3 | Enforces and syncs `server_muted`/`server_deafened` and `WasMutedBeforeDeafen` |
| `#211` | Landed | `#222` (`cef200f`) | 5 | Apple dual-plane control/media state machine and JWT-refresh recovery |
| `#212` | Landed | `#224` (`00d26cb`) | 6 | Apple in-stream VAD/PTT gating, 4-whitelist mic handoff, 5 s watchdog |
| `#213` | Landed | `#223` (`9747ffd`) | 4, 6 | Apple priority speaker ducking & identity-keyed per-user audio persistence |
| `#214` | Landed | `#230` (`f33e2da`) | 7 | Apple lock-free DSP, 4 fixed tracks (`input`, `sidetone`, `masterBus1`, `masterBus2`), DFS send guard, 5 s Safe Mode |
| `#215` | **In progress (not yet on `ef7ff24`)** | — | 7 | Per-remote-track pre-mix PCM DSP, pre-fader sidechain & WebRTC AEC alignment spike/ADR (`#29`) |
| `#216` | **In progress (not yet on `ef7ff24`)** | — | 8 | Control-plane message history, cross-channel PMs, tree broadcast & read cursors (`#24`) |
| `#217` | **ADR proposed; Issue open (`question`)** | `#253` (`db767e2`) | 4 | Published [`ADR 0004`](../adr/0004-cross-channel-audio.md) (Proposed) evaluating multi-channel listening, linking & whisper |
| `#218` | Landed | `#233` (`6c5354f`) | 9 | Public `GET /api/v1/status` probe & moderator `GET .../participants/{identity}/stats` API |
| `#219` | Landed | `#235` (`690e29d`) | 5, 6, 10 | Rust `core` ports for reconnect policy, VAD hysteresis gate & channel-switch RPC validator |
| `#226` | Landed | `#236` (`697c001`) | 10 | Linux `LiveKitVoiceAdapter` wiring & SSE presence sync |
| `#227` | Landed | `#242` (`130bd78`) | 10 | `mumbo-voice` E2EE, `AudioProfile`, live `RTCStats` QoS & inbound `PerformRpc` |
| `#228` | **Code landed; Issue open** | `#240` (`6d77782`) | 10 | Android E2EE, `MediaProjection` screen share, SSE sync, `AudioProcessor` & `RTCStats` |
| `#229` | **Code landed; Issue open** | `#239` (`763125f`) | 10 | Web `livekit-client` JS SDK, SFrame E2EE worker, WebAudio per-user mixing & SSE |
| `#231` | Landed | `#241` (`3b724dc`) | 10 | Apple `MumboUI` wiring for E2EE, screen share/video, streams & deeplinks |
| `#232` | **Code landed; Issue open** | `#237` (`65f9f6a`) | 4, 10 | Self-hosted Agents/Egress/Ingress Compose profiles & HA deploy guide ([`../../deploy/README.md`](../../deploy/README.md)) |
| `#234` | **Roadmap landed; Issue open** | `#238` (`e71a8ef`) | All | Published [`livekit-official-roadmap.md`](livekit-official-roadmap.md) |
| `#247` | Landed | `#254` (`ef7ff24`) | 10 | Windows UI alignment with macOS NeoMumble workspace |
| `#248` | Landed | `#255` (`694d94a`) | 6, 10 | Windows audio input/output device enumeration & switching |
| `#249` | Landed | `#256` (`9bb0dc9`) | 6 | Apple VAD meter & talking indicators driven from real-time PCM frames |
| `#250` | Landed | `#257` (`18a4b01`) | 6, 10 | High-rate PCM audio levels in `mumbo-voice` & speaking feedback on Windows |
| `#251` | Landed | `#252` (`a973c42`) | 10 | Apple-first UI design & cross-platform replication governance ([`../UI_DESIGN_RULES.md`](../UI_DESIGN_RULES.md)) |

---

## 3. Verified LiveKit OSS `v1.14.1` Hard Boundaries

Cross-checked against `livekit/livekit` `v1.14.1`, `docs.livekit.io`, and `#234` ([`livekit-official-roadmap.md`](livekit-official-roadmap.md)):

| Boundary / Constraint | Verified Detail | Mumbo Enforcement / Guardrail |
| --- | --- | --- |
| **`MoveParticipant` & `ForwardParticipant`** | Cloud-only stubs in OSS `v1.14.1` (`pkg/service/roommanager.go:949-955`), returning `errors.New("not implemented")` | Never assumed available; forced moves fall back to `PerformRpc("mumbo.channel.switch")` ([`../../server/internal/livekit/rpc.go`](../../server/internal/livekit/rpc.go)); cross-channel design avoids SFU fork ([`ADR 0004`](../adr/0004-cross-channel-audio.md)) |
| **RPC payload ceiling** | `DataChannelRpcMaxPayloadBytes = 15360` (15 KiB) | Enforced by `MaxRPCPayloadBytes` in [`../../server/internal/livekit/rpc.go`](../../server/internal/livekit/rpc.go); never retry `PerformRpc` automatically to prevent duplicate switches |
| **Metadata & Attributes limits** | UTF-8 `metadata` ≤ 2048 B; `attributes` total ≤ 2048 B, key ≤ 128 B, ≤ 64 entries; `lk.` prefix reserved | Enforced in [`../../server/internal/livekit/grants.go`](../../server/internal/livekit/grants.go); complex ACL trees, avatars, and rich text never go into LiveKit metadata |
| **Low-frequency Attributes** | Attributes are intended for low-frequency state (≤ 1 update per several seconds) | Live VAD/speaking indicators stay off participant attributes and control-plane SSE |
| **`TokenSource` lifecycle** | Official SDK `TokenSource` runs on initial connect / full disconnect, not mid-session | Mid-session JWT rotation uses control-plane refresh (`POST /api/v1/channels/{id}/token/refresh`) and signaling token refresh |
| **SFrame E2EE KDF interop** | String passphrases use **PBKDF2**; raw key bytes use **HKDF** across SDKs | All platforms must align KDF, `ratchetSalt`, `ratchetWindowSize`, `keyRingSize`, and `keySize` to avoid silent decryption failures |
| **E2EE vs. server-side media** | Recording (Egress) and AI Agents cannot decrypt SFrame E2EE payloads | Fail-closed `409 Conflict`: `e2ee_incompatible_grant` ([`../../server/internal/api/admin_grants.go`](../../server/internal/api/admin_grants.go)), `e2ee_agent_forbidden` ([`../../server/internal/api/admin_agents.go`](../../server/internal/api/admin_agents.go)), `e2ee_recording_forbidden` ([`../../server/internal/api/admin_media.go`](../../server/internal/api/admin_media.go)) |
| **DTLS 1.3 PQ vs. SFrame** | OSS `v1.14.1` offers DTLS 1.3 with `X25519MLKEM768` transport security | Complementary only; never presented as a substitute for application-layer SFrame E2EE |
| **Cloud-only media/agent add-ons** | Krisp NC (`@livekit/krisp-noise-filter`) and `Agent Insights` are Cloud-only; SIP sensitive input RPC returns `ErrUnimplemented` | Self-hosted deployments use WebRTC AEC/NS/AGC or client-side DSP (e.g., AUv3) |
| **ICE-TCP firewall rule** | `7881/tcp` ICE-TCP must not sit behind an L7 TLS terminator | Documented in [`../../deploy/README.md`](../../deploy/README.md) |

---

## 4. Ten-Domain Business Logic & LiveKit Audit

### Domain 1: Channel Tree, Flat Room Model & Channel Switching

- **NeoMumble Baseline** (`HOTXIANG/mumble-iphoneos`: `Source/Classes/MUConnectionController.{h,m}`, `Source/Classes/SwiftUI/ServerModelManager/*`):
  - Single authoritative tree owned by Murmur. Joining or moving channels sends `UserState(channel_id)` over the existing connection with zero disconnect and no audio-graph teardown.
  - Channel creation had to wait for `channelAddedNotification` (10 s timeout) before patching description, position, `max_users`, or password—creating race conditions.
- **LiveKit Architectural Differences & Pitfalls**:
  1. **Non-atomic flat-room switching**: Moving between channels requires leaving the old `Room`, minting a target-room JWT, and joining the new `Room`. Failing to tear down the previous session causes multi-room ghost audio and state cross-talk (`#193`, fixed on Windows in `#194`).
  2. **Admin-initiated move (`sfu_move` vs. `rpc_switch`)**: Because OSS `v1.14.1` `MoveParticipant` returns `"not implemented"`, forced moves must fall back to `RoomService.PerformRpc("mumbo.channel.switch")` carrying a short-lived target JWT (TTL ≤ 60 s, privileged flags rejected, raw JWT strictly redacted via `String()` / `LogValue()`).
  3. **Cross-room presence blind spot**: Clients only observe their active `Room`. Other channels rely on `LiveKit Webhook → Tracker → SSE` fan-out (`#190` / `#197`) plus periodic reconciliation against `ListRooms` / `ListParticipants` to sweep ghost participants whose `participant_left` webhook was dropped or reordered.
- **Verified `main` (`ef7ff24`) Implementation**:
  - [`../../server/internal/livekit/rpc.go`](../../server/internal/livekit/rpc.go): `ChannelSwitchRPCMethod = "mumbo.channel.switch"`, `MaxChannelSwitchTokenTTL = 60s`, `MaxRPCPayloadBytes = 15360`, `MintJoinTokenWithTTL` rejecting `Hidden`/`Agent`/`Recorder`, `isUnsupportedRPCError` detecting both Twirp `Unimplemented` and OSS `"not implemented"`, zero automatic retries on `PerformRpc`.
  - [`../../server/internal/api/admin_move_rpc.go`](../../server/internal/api/admin_move_rpc.go) & [`../../server/internal/api/admin_rooms.go`](../../server/internal/api/admin_rooms.go): `POST /api/v1/admin/rooms/{roomName}/participants/{identity}/move` handles `sfu_move` → `rpc_switch` fallback, validates `ChannelSwitchAck`, and omits raw JWTs from audit entries and HTTP responses.
  - [`../../server/internal/livekit/rooms.go`](../../server/internal/livekit/rooms.go) & [`../../server/internal/presence/reconciler.go`](../../server/internal/presence/reconciler.go) (`#206` / `#220`): Singleflight `Reconciler` (`MUMBO_PRESENCE_RECONCILE_INTERVAL`, default `30s`, timeout `min(10s, interval)`) with `DefaultReconcileGraceWindow = 5s` in [`../../server/internal/presence/tracker.go`](../../server/internal/presence/tracker.go) to protect newly joined participants from lagging room snapshots.
  - [`../../server/internal/api/router.go`](../../server/internal/api/router.go) & [`../../server/internal/channel/password.go`](../../server/internal/channel/password.go) (`#207` / `#221`): Atomic `PATCH /api/v1/channels/{id}` and PBKDF2-SHA256 channel passwords (`100_000` iterations, constant-time compare, `has_password` surfaced without leaking hash).
  - [`../../clients/apple/Sources/MumboCore/ChannelSwitch.swift`](../../clients/apple/Sources/MumboCore/ChannelSwitch.swift), [`../../clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift`](../../clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift), [`../../core/crates/mumbo-core/src/channel_switch.rs`](../../core/crates/mumbo-core/src/channel_switch.rs): `connectionGeneration` isolation, `singlePeerConnection` default `true`, caller/room/origin/TTL/replay validation on `mumbo.channel.switch`.
- **Remaining Gaps & Linked Open Decisions**:
  - Cross-room presence transport durability/scaling, webhook loss policy, and search/pin/hide UX remain tracked in [`#22`](https://github.com/mumbo-org/mumbo/issues/22).

---

### Domain 2: Identity Authentication, Session Stability & Multi-Device Conflicts

- **NeoMumble Baseline** (`HOTXIANG/mumble-iphoneos`: `Source/Classes/MUConnectionController.{h,m}`, `Source/Classes/MUDatabase.m`):
  - X.509 client certificate SHA-1 (`userHash`) identifies registered users; ephemeral integer `session` identifies online presence; self-signed server certs use TOFU SHA-1 dialogs.
  - Background reconnect caches identity credentials (`AfterFirstUnlock`) and never silently downgrades to an anonymous guest.
- **LiveKit Architectural Differences & Pitfalls**:
  1. **`DUPLICATE_IDENTITY` kick loops**: LiveKit forbids two concurrent connections with the same `identity` in one `Room`; without control-plane coordination, the second device disconnects the first, triggering endless reconnect ping-pong.
  2. **Finite JWT TTL**: After long sessions or OS sleep, ICE restart fails once the join JWT expires; clients must distinguish transient network drops from token expiry requiring refresh.
  3. **Stable key vs. transient `participant.sid`**: Friends, ignores, notes, per-user volumes, and bans must key on stable identity/`user_id` — never transient `participant.sid` or Apple-only `SecIdentity`.
- **Verified `main` (`ef7ff24`) Implementation**:
  - [`../../server/internal/config/config.go`](../../server/internal/config/config.go) (`#208` / `#258`): `MUMBO_IDENTITY_CONFLICT_POLICY` supporting `allow_sfu_default` (default), `reject` (`409 identity_in_use`), and `takeover` (disconnects existing session first).
  - [`../../server/internal/api/router.go`](../../server/internal/api/router.go): `handleCreateToken` runs `resolveIdentityConflict` (probing live room state so ghost presence entries do not cause false conflicts); `POST /api/v1/channels/{id}/token/refresh` (`handleRefreshToken`) verifies `previous_token` via `PreviousTokenVerifier`, re-checks access policy, channel password, and `max_users` capacity (exempting the already-present identity).
  - [`../../server/internal/livekit/token.go`](../../server/internal/livekit/token.go), [`../../server/internal/livekit/moderation.go`](../../server/internal/livekit/moderation.go), [`../../server/internal/livekit/rooms.go`](../../server/internal/livekit/rooms.go): `RevokeParticipantTokens` / `TakeoverParticipant` using LiveKit's `revoke_token_ts` (`ErrInvalidRevokeTokenTs` enforces the ±60 s SFU clock window).
  - [`../../clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift`](../../clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift): Recognizes `.duplicateIdentity` / `409` / `identity_in_use` as terminal `.duplicateIdentityRejected` instead of looping reconnects.
- **Remaining Gaps & Linked Open Decisions**:
  - Guest vs. registered accounts, OIDC/Passkey, device-suffix vs. single-device takeover default policy, and final `#208` closure remain tracked in [`#19`](https://github.com/mumbo-org/mumbo/issues/19) and [`#208`](https://github.com/mumbo-org/mumbo/issues/208).

---

### Domain 3: Permissions, ACL, Channel Password, Moderation & Live Grant Sync

- **NeoMumble Baseline** (`HOTXIANG/mumble-iphoneos`: `Source/Classes/SwiftUI/ServerModelManager/*`):
  - Single-process top-down evaluation of 15-bit `MKPermission` masks with magic groups (`#password`, `#!token`, `~sub`).
  - Clients issued O(N) `PermissionQuery` calls across the tree after joining to render lock badges.
- **LiveKit Architectural Differences & Pitfalls**:
  1. **Dual-layer enforcement & post-join lag**: Control plane validates before minting JWT `VideoGrant` (`canPublishSources`: `microphone` default; `screen_share`/`screen_share_audio` and `camera` gated by channel media flags). Already-joined participants keep old grants until `RoomService` explicitly executes `UpdateParticipant`, `MutePublishedTrack`, or `RemoveParticipant`.
  2. **Strict Metadata/Attributes caps**: `MaxMetadataBytes = 2048`, `MaxAttributesBytes = 2048`, `MaxAttributeKeyBytes = 128`, `MaxAttributeCount = 64`, reserved prefix `lk.`.
  3. **Moderation state invariant**: Self- or server-deafen always implies muted, while `WasMutedBeforeDeafen` restores prior mute intent upon undeafen.
- **Verified `main` (`ef7ff24`) Implementation**:
  - [`../../server/internal/livekit/grants.go`](../../server/internal/livekit/grants.go): Enforces `ValidateMetadata`, `ValidateAttributes`, `PublishSourcesForChannel`, and `NormalizePublishSources` (`camera`, `microphone`, `screen_share`, `screen_share_audio`).
  - [`../../server/internal/livekit/moderation.go`](../../server/internal/livekit/moderation.go): `RemoveParticipant`, `MutePublishedTrack`, and `UpdateParticipant` (merges partial `ParticipantPermissionUpdate` by fetching existing permissions via `GetParticipant` first so unrelated grants are preserved).
  - [`../../server/internal/policy/store.go`](../../server/internal/policy/store.go): Local ban and allowlist policy store using Go `netip.Prefix` / `netip.Addr` (avoids NeoMumble's IPv6 ban-parsing bug) and `MaskIPCIDR` redaction.
  - [`../../server/internal/presence/tracker.go`](../../server/internal/presence/tracker.go) (`#210` / `#225`): `ModerationState{Muted, Deafened, WasMutedBeforeDeafen}` and `Participant.{ServerMuted, ServerDeafened}` synced to OpenAPI (`protocol/openapi.yaml`), `server/internal/api/admin_rooms.go`, `core/crates/mumbo-core`, Apple `Models.swift` / `MumboRootView.swift`, and MCP admin tools.
  - [`../../server/internal/channel/password.go`](../../server/internal/channel/password.go) (`#207` / `#221`): First-class hashed channel password replaces magic `#password` group names.
- **Remaining Gaps & Linked Open Decisions**:
  - Full inherited ACL evaluation engine, effective permission summaries on channel snapshots, and automatic live `RoomService` grant sync on ACL edits are **not yet landed on `ef7ff24`** — actively tracked in [`#209`](https://github.com/mumbo-org/mumbo/issues/209) and [`#25`](https://github.com/mumbo-org/mumbo/issues/25).

---

### Domain 4: Cross-Channel Audio Semantics & LiveKit Native Extensions

- **NeoMumble Baseline** (`HOTXIANG/mumble-iphoneos`: `Source/Classes/SwiftUI/ServerModelManager/*`):
  - Single connection supports multi-channel listening (`ListenerRow` with reconnect restore), `LinkChannel`, `MKPermissionWhisper` (permission bit only; no shipped UI), and `PrioritySpeaker` ducking.
- **LiveKit Architectural Differences & Pitfalls**:
  1. **Flat-room isolation**: Listening to $N$ extra channels requires $N+1$ WebRTC `PeerConnection`s (subscribe-only) or SFU forwarding (`ForwardParticipant` is Cloud-only in OSS `v1.14.1`).
  2. **Process-global mobile audio singletons**: `AudioManager.shared` (Swift) and `AudioSwitchHandler` (Android) prohibit multiple `Room` instances fighting over `AVAudioSession` / `AudioFocus`.
  3. **Client-side priority ducking**: SFU does not attenuate non-priority speakers automatically; clients must duck other remote tracks locally upon priority-speaker activity.
  4. **LiveKit-native extensions beyond NeoMumble**: ACL-gated screen share / camera video (`#175`), SFrame E2EE (`#174`), Egress recording/streaming, Ingress external inputs, and AI Agents.
- **Verified `main` (`ef7ff24`) Implementation**:
  - [`../adr/0004-cross-channel-audio.md`](../adr/0004-cross-channel-audio.md) (`#217` / `#253`, Status: **Proposed**): Evaluates candidate architectures without modifying `mumbo-org/livekit`; proposes M3 subscribe-only $N+1$ `Room`s (`singlePeerConnection: true`, mandatory `canPublish: false`/`canPublishData: false`, mobile cap ≤ 2 secondary rooms, desktop 4 soft / 8 hard, local `ListenerRow` speaking indicators) and defers Channel Linking (logical shared `Room`) and Whisper (intra-room targeted track subscription) to M4+.
  - [`../../clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift`](../../clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift) (`#213` / `#223`): `PrioritySpeakerDuckingController` with 16 ms smoothing envelope (`duckingTickInterval`), `prioritySpeakerOverrides`, and canonical `(serverKey, identity)` per-user audio persistence.
  - E2EE (`#174` / `#181`), ACL-gated screen share/video (`#175` / `#180`), and self-hosted companion Compose profiles (`#232` / `#237`, [`../../deploy/README.md`](../../deploy/README.md)) with fail-closed E2EE `409` guards.
- **Remaining Gaps & Linked Open Decisions**:
  - Maintainer acceptance of [`ADR 0004`](../adr/0004-cross-channel-audio.md) (`#217`), `listen` / `link_channel` / `whisper` ACL definitions, and M3/M4 implementation remain tracked in [`#23`](https://github.com/mumbo-org/mumbo/issues/23) and [`#217`](https://github.com/mumbo-org/mumbo/issues/217).

---

### Domain 5: Connection State Machine, Network Switching & Dual-Plane Recovery

- **NeoMumble Baseline** (`HOTXIANG/mumble-iphoneos`: `Source/Classes/MUConnectionController.{h,m}`):
  - 4 independent generation counters (`connectionRequestGeneration`, `connectionSetupGeneration`, `audioLifecycleGeneration`, `reconnectGeneration`) guard stale callbacks.
  - Correlated heartbeat replies drive health (UDP 8 s → TCP fallback; TCP 30 s → reconnect); `nw_path_monitor` never forcibly disconnects; cooldown backoff `5/15/30/60/120/300s` ±15% jitter.
- **LiveKit Architectural Differences & Pitfalls**:
  1. **Dual-plane split-brain matrix**: Three distinct failure modes exist: (a) control plane up / SFU down (tree visible, no audio); (b) SFU up / control SSE down (audio works, tree/permissions/chat lag); (c) both down. A transient SSE timeout must **never** tear down a healthy WebRTC voice call.
  2. **Double-reconnect oscillation**: Layering aggressive app-level reconnect timers on top of LiveKit SDK's built-in ICE restart / signaling backoff causes races and rate-limit storms.
  3. **Legacy transport knobs retired**: Weak-network switches, `NetworkForceTCP`, and `NetworkQoS` are superseded by WebRTC BWE/GCC, Opus FEC/DTX, and TURN/TLS (443).
- **Verified `main` (`ef7ff24`) Implementation**:
  - [`../../clients/apple/Sources/MumboCore/ConnectionRecovery.swift`](../../clients/apple/Sources/MumboCore/ConnectionRecovery.swift) (`#211` / `#222`): Splits `ControlPlaneState` and `MediaPlaneState` inside `DualPlaneConnectionHealth`, tracks `MumboConnectionGenerations`, schedules `MumboTokenRefreshSchedule`, applies `MumboReconnectPolicy`, `MumboToastCooldown`, and `MumboNetworkPathRecoveryGate` (`MumboConnectionRecoveryMachine`).
  - [`../../core/crates/mumbo-core/src/recovery.rs`](../../core/crates/mumbo-core/src/recovery.rs) (`#219` / `#235`): Ports dual-plane reconnect policy invariants to shared Rust core and C-ABI (`core/crates/mumbo-voice/src/ffi.rs`).
- **Remaining Gaps & Linked Open Decisions**:
  - Final cross-platform split-brain UX copy, session-restoration policy after cold restart, and backoff parity across Android/Web remain tracked in [`#21`](https://github.com/mumbo-org/mumbo/issues/21).

---

### Domain 6: Audio Engine Lifecycle, VAD / PTT / Hardware Mute & Codecs

- **NeoMumble Baseline** (`HOTXIANG/mumble-iphoneos`: `MumbleKit/src/MumbleKit/MKAudio.h`):
  - Two-stage CoreAudio/HAL/VPIO start/stop (`setupDevice()` → bind callbacks → `startDevice()`).
  - Idle zero-interruption & 4-whitelist mic activation (never interrupts background music).
  - Speex dual-threshold VAD (Amplitude/SNR + 0–300 ms hold), `setForceTransmit` zero-teardown PTT, 5 s bidirectional callback stall watchdog (silent frames count as alive), 1.5 s iOS Bluetooth mute-intent lock.
- **LiveKit Architectural Differences & Pitfalls**:
  1. **WebRTC ADM/APM owns hardware & AEC clock**: Direct `OPUS_SET_VBR` / `ForceCELTMode` overrides are unavailable when using official LiveKit SDKs; `AudioProfile` presets drive encoding hints instead.
  2. **First-syllable clipping (`#191`)**: Toggling `setMicrophoneEnabled(true/false)` on every PTT/VAD edge risks reopening hardware or signaling round trips; keeping capture warm with in-stream gating avoids clipping.
  3. **Explicit remote track subscription & playback (`#189`)**: Non-auto-playing adapters (notably Rust SDK) must explicitly subscribe and route remote audio tracks to the output device and replay per-identity volume/mute after resubscription.
  4. **Local mic test ↔ LiveKit `AudioManager` handoff**: Pre-call onboarding, input settings, and mixer monitoring must serialize hardware ownership cleanly so two pipelines never contend for the microphone.
- **Verified `main` (`ef7ff24`) Implementation**:
  - [`../../clients/apple/Sources/MumboCore/AudioLifecycleController.swift`](../../clients/apple/Sources/MumboCore/AudioLifecycleController.swift) (`#212` / `#224`): `MumboAudioOwnershipLease` with exact 4 whitelists (`vadOnboarding`, `inputSettings`, `audioMixer`, `activeCall`), `MumboAudioSessionCoordinator` (5 s preserve-token handoff, `.idleAmbient` / `.localMonitor` / `.activeVoiceCall`), `MumboAudioHealthWatchdog` (5.0 s bidirectional stall threshold), and `MumboBluetoothMuteIntentLock`.
  - [`../../clients/apple/Sources/MumboCore/AudioTransmitController.swift`](../../clients/apple/Sources/MumboCore/AudioTransmitController.swift) & [`../../core/crates/mumbo-core/src/vad.rs`](../../core/crates/mumbo-core/src/vad.rs) (`#219` / `#235`): In-stream `MumboVADGate`, `MumboPTTState`, `MumboHotkeyConflictValidator`, and Rust VAD hysteresis gate.
  - Real-time PCM meters & talking indicators: Apple (`#249` / `#256`), `mumbo-voice` + Windows (`#250` / `#257`, `compute_pcm_level_i16` / `AtomicAudioMeter`), Windows device enumeration & switching (`#248` / `#255`), Apple PTT/permission/rollback UX (`#200` / `#203`).
- **Remaining Gaps & Linked Open Decisions**:
  - Multichannel device mapping, OS-specific route-recovery edge cases, and Android/Linux VAD/PTT parity remain tracked in [`#27`](https://github.com/mumbo-org/mumbo/issues/27) and [`#28`](https://github.com/mumbo-org/mumbo/issues/28).

---

### Domain 7: DAW 4+N Track Plugin Rack, Sidechain Routing & Real-Time Safety

- **NeoMumble Baseline** (`HOTXIANG/mumble-iphoneos`: `Source/Classes/SwiftUI/Preferences/AudioPlugin{MixerView,RackManager,ChainPresets}.swift`, `MumbleKit/src/MumbleKit/MKAudio{Input,RemoteTrack,RemoteBus}Rack.swift`):
  - Evolved to 4 fixed tracks (`input`, `sidetone`/`MON`, `masterBus1`/`M1`, `masterBus2`/`M2`) plus dynamic `remoteUser:<userHash>` tracks.
  - `TrackSendRoute` (`audio` / `sidechain` with cycle prevention), pre-fader sidechain pool, anti-comb-filter dual master bus, 5 s startup Safe Mode sentinel, and sandbox-safe out-of-process AU hosting.
  - Known NeoMumble hot-path anti-patterns: `NSLock`, heap allocations, and `NSDictionary` boxing inside real-time audio callbacks.
- **LiveKit Architectural Differences & Pitfalls**:
  1. **Tap granularity gap**: Official LiveKit Swift SDK `AudioCustomProcessingDelegate` exposes `capturePostProcessingDelegate` (`input`) and `renderPreProcessingDelegate` (`masterBus`), **not** mutable per-remote-participant pre-mix PCM taps or native `bus 1` sidechain matrices.
  2. **`LKAudioBuffer` scaling trap**: `rawBuffer(forChannel:)` carries non-interleaved `Float32` values scaled to `[-32768.0, 32767.0]` (documented in [`audio-plugin-mixer-livekit.md`](audio-plugin-mixer-livekit.md)); skipping normalization clips every AU plugin.
  3. **WebRTC AEC reference alignment risk**: Bypassing LiveKit's built-in render path to mix remote tracks in a custom `AVAudioEngine` requires feeding the final mixed output back as WebRTC's AEC reference signal, or speakerphone echo breaks.
  4. **Cross-platform plugin ecosystem**: AU/AUv3 is Apple-only; Windows/Linux require VST3/CLAP hosts and a shared Preset Schema v2.
- **Verified `main` (`ef7ff24`) Implementation**:
  - [`../../clients/apple/Sources/MumboLiveKit/LiveKitAudioRackProcessor.swift`](../../clients/apple/Sources/MumboLiveKit/LiveKitAudioRackProcessor.swift) & [`../../clients/apple/Sources/MumboLiveKit/MumboAudioUnitDSPChain.swift`](../../clients/apple/Sources/MumboLiveKit/MumboAudioUnitDSPChain.swift) (`#214` / `#230`): Lock-free real-time callbacks (zero `NSLock`, zero heap allocation, zero ObjC boxing), atomic meter telemetry via `MumboLockFreeAtomics` ([`../../clients/apple/Sources/MumboCore/LockFreeAudioDSP.swift`](../../clients/apple/Sources/MumboCore/LockFreeAudioDSP.swift)), 4 fixed tracks (`input`, `sidetone`, `masterBus1`, `masterBus2`) with `sidetone` read-only monitor tap (never mutating uplink capture) and Master Bus anti-comb-filter guard.
  - [`../../clients/apple/Sources/MumboCore/AudioPluginPresets.swift`](../../clients/apple/Sources/MumboCore/AudioPluginPresets.swift): `MumboTrackKey` (including reserved `.remoteUser(identity:)`), `MumboTrackSendRouter` with DFS directed-cycle rejection, and `MumboSafeModeRecoveryStore` (`verificationIntervalSeconds = 5.0`).
- **Remaining Gaps & Linked Open Decisions**:
  - Per-remote-track pre-mix PCM DSP, pre-fader sidechain matrix, WebRTC AEC reference alignment spike/ADR, and cross-platform VST3/CLAP preset schema v2 are **not yet landed on `ef7ff24`** — tracked in [`#215`](https://github.com/mumbo-org/mumbo/issues/215) and [`#29`](https://github.com/mumbo-org/mumbo/issues/29).

---

### Domain 8: Chat Messages, Rich Text, Image Attachments & Unread State

- **NeoMumble Baseline** (`HOTXIANG/mumble-iphoneos`: `Source/Classes/MUDatabase.m`, `Source/Classes/SwiftUI/ServerModelManager/*`):
  - Inline HTML and Base64 `data:image/...` sent over Murmur TCP (capped by `imageMessageLength`; unsanitized HTML rendering introduced XSS risk).
  - SwiftUI chat history was memory-only; legacy `MUMessagesDatabase` wiped and recreated on startup; optimistic send with 15 s failure marker, cross-channel PMs, sticky avatar grouping, and 24 pt auto-scroll lock.
- **LiveKit Architectural Differences & Pitfalls**:
  1. **Ephemeral, room-scoped data plane**: LiveKit `TextStreams`, `ByteStreams`, and `DataTracks` are low-latency and useful inside a room, but lack persistence, offline delivery, cross-channel private messages, and tree-wide broadcast (`sendTextMessageToTree`). RPC payloads are capped at 15 KiB.
  2. **Dual-path deduplication & source of truth**: Once a persistent control-plane chat API + object storage land, clients must deduplicate messages across LiveKit live streams vs. control-plane SSE using an idempotent `client_msg_id`, and clarify local vs. server read cursors.
- **Verified `main` (`ef7ff24`) Implementation**:
  - [`../../clients/apple/Sources/MumboCore/LiveKitStreams.swift`](../../clients/apple/Sources/MumboCore/LiveKitStreams.swift) & [`../../clients/apple/Sources/MumboUI/StreamPanelView.swift`](../../clients/apple/Sources/MumboUI/StreamPanelView.swift) (`#231` / `#241`): Transport-level LiveKit Text/Byte Streams & UI panel wired on Apple.
  - Note: [`../../clients/apple/Sources/MumboUI/MessagesView.swift`](../../clients/apple/Sources/MumboUI/MessagesView.swift) currently handles local/session-scoped messaging without durable backend history.
- **Remaining Gaps & Linked Open Decisions**:
  - Control-plane message persistence, cross-channel PMs, tree broadcast, object-storage attachments, rich-text format choice (Markdown vs. sanitized HTML vs. JSON AST), and read cursors remain **not yet landed on `ef7ff24`** — tracked in [`#216`](https://github.com/mumbo-org/mumbo/issues/216) and [`#24`](https://github.com/mumbo-org/mumbo/issues/24).

---

### Domain 9: Status Probe, WebRTC Statistics & AI-Native MCP Observability

- **NeoMumble Baseline** (`HOTXIANG/mumble-iphoneos`):
  - Favorites used 12-byte Murmur UDP pings for RTT and `cur/max` counts (generation-guarded, stopped on disappear).
  - `UserStatsView` polled server-reported `fromClient`/`fromServer` packet loss, resyncs, and IP every 6 s; LAN discovery used `_mumble._tcp.`; test automation used a private WebSocket on `:54296`.
- **LiveKit Architectural Differences & Pitfalls**:
  1. **Asymmetric stats visibility**: Client `RTCStats` only observes `self ↔ SFU` RTT, jitter, packet loss, bitrate, codec, and `ConnectionQuality`. Inspecting another user's uplink loss or IP requires a moderator-only, redacted control-plane endpoint querying the SFU.
  2. **HTTP probe replaces UDP ping**: Self-hosted servers expose HTTPS status endpoints instead of raw UDP echo packets.
  3. **Unified MCP replaces private `:54296` WS**: Loopback-only, zero-new-dependency MCP (`2025-03-26`) with strict secret/JWT/IP redaction.
- **Verified `main` (`ef7ff24`) Implementation**:
  - [`../../server/internal/api/router.go`](../../server/internal/api/router.go) (`#218` / `#233`): Public rate-limited `GET /api/v1/status` (`DefaultStatusRateLimitPerMin = 120`).
  - [`../../server/internal/api/admin_rooms.go`](../../server/internal/api/admin_rooms.go) & [`../../server/internal/livekit/rooms.go`](../../server/internal/livekit/rooms.go): Moderator-gated `GET /api/v1/admin/rooms/{roomName}/participants/{identity}/stats` returning `ParticipantStatsSnapshot` / `TrackStatsSnapshot`.
  - [`../../clients/apple/Sources/MumboCore/MediaQoS.swift`](../../clients/apple/Sources/MumboCore/MediaQoS.swift), [`../../clients/apple/Sources/MumboUI/UserStatsView.swift`](../../clients/apple/Sources/MumboUI/UserStatsView.swift), [`../../core/crates/mumbo-voice/src/livekit_adapter.rs`](../../core/crates/mumbo-voice/src/livekit_adapter.rs) (`#227` / `#242`): Live `RTCStats` aggregation across Apple and Rust core.
  - [`../../protocol/mcp.yaml`](../../protocol/mcp.yaml), [`../adr/0003-ai-native-mcp.md`](../adr/0003-ai-native-mcp.md), [`../../server/internal/events/redact.go`](../../server/internal/events/redact.go), [`../../clients/android/core-mcp/src/main/kotlin/com/mumbo/core/mcp/ClientMcpBridge.kt`](../../clients/android/core-mcp/src/main/kotlin/com/mumbo/core/mcp/ClientMcpBridge.kt): Control-plane and client MCP bridges with credential/JWT redaction.
- **Remaining Gaps & Linked Open Decisions**:
  - mDNS (`_mumbo._tcp.`) vs. invite-link/QR discovery, friend/ignore/notes social lists, and operator stats visibility tiers remain tracked in [`#20`](https://github.com/mumbo-org/mumbo/issues/20), [`#26`](https://github.com/mumbo-org/mumbo/issues/26), and [`#31`](https://github.com/mumbo-org/mumbo/issues/31).

---

### Domain 10: Multi-Platform Boundaries & Native Ecosystem Integration

- **NeoMumble Baseline** (`HOTXIANG/mumble-iphoneos`):
  - Single-platform Apple codebase coupling UI, networking, `AVAudioApplication`, `ActivityKit`, `Handoff`, `WKWebView`, `QLPreviewPanel`, and runtime `object_setClass` language switching inside a large `ServerModelManager` singleton.
- **LiveKit Architectural Differences & Mumbo Layering**:
  - Per [`ADR 0002`](../adr/0002-native-client-sdks.md) and [`../UI_DESIGN_RULES.md`](../UI_DESIGN_RULES.md) (`#251` / `#252`), Apple (`clients/apple/`) is the authoritative UI/UX benchmark; other platforms replicate its visual design and interaction logic using native SDKs while sharing pure business invariants via `server/` and `core/`.
  - Shared core invariants: channel-tree ordering/filtering, permission summaries, unread counting, message dedupe/optimistic-failure state machines, reconnect policy, VAD hysteresis, channel-switch RPC validation, preset schemas, and mute/deafen invariants.
  - Platform-native chrome retained per OS: iOS Live Activity/Handoff/system mute; macOS menu bar icon/windowing; Android foreground service notification (`VoiceForegroundService.kt`); Windows/Linux tray and global hotkeys.
- **Verified `main` (`ef7ff24`) Implementation**:
  - Shared Rust core (`core/crates/mumbo-core`, `core/crates/mumbo-voice`): `#219` / `#235`, `#227` / `#242`, `#250` / `#257`.
  - Apple (`clients/apple/`): `#211`–`#214`, `#231` / `#241`, `#249` / `#256`.
  - Linux (`clients/linux/src/voice.rs`): `#226` / `#236` (`LiveKitVoiceAdapter` + SSE sync).
  - Windows (`clients/windows/`): `#194`–`#196`, `#247` / `#254`, `#248` / `#255`, `#250` / `#257`.
  - Android (`clients/android/core-voice/`): `#228` / `#240`.
  - Web (`clients/web/src/livekit-transport.ts`): `#229` / `#239` (keeping `clients/web/src/mcp.ts` zero-dependency).
- **Remaining Gaps & Linked Open Decisions**:
  - Apple OS integrations (Widget, Live Activity, Handoff, menu bar, TTS, windowing), i18n/packaging, and cross-platform shared-core consolidation (`#4`/`#5`/`#6` alignment) remain tracked in [`#30`](https://github.com/mumbo-org/mumbo/issues/30), [`#31`](https://github.com/mumbo-org/mumbo/issues/31), and [`#32`](https://github.com/mumbo-org/mumbo/issues/32).

---

## 5. Open Decisions & Pitfalls Matrix (No Unapproved Selections)

| Unresolved Question / Trade-off | Impacted Domains | Linked Issue(s) / ADR | Current Status on `ef7ff24` |
| --- | --- | --- | --- |
| Identity anchor, guest vs. registered/OIDC/Passkey, default multi-device `DUPLICATE_IDENTITY` policy, long-session JWT TTL | 2, 3 | [`#19`](https://github.com/mumbo-org/mumbo/issues/19), [`#208`](https://github.com/mumbo-org/mumbo/issues/208) | Infra landed (`#258`); final product default & auth model open |
| Cross-room presence transport durability, webhook loss handling, channel search/pin/hide | 1, 5 | [`#22`](https://github.com/mumbo-org/mumbo/issues/22) | SSE + reconciler landed (`#197`, `#220`); UX/tree features open |
| Full inherited ACL vs. RBAC, effective permission summary, live `RoomService` grant sync on ACL edit | 3 | [`#25`](https://github.com/mumbo-org/mumbo/issues/25), [`#209`](https://github.com/mumbo-org/mumbo/issues/209) | Password/moderation landed (`#221`, `#225`); ACL engine in progress |
| Multi-channel listening, channel linking & whisper SFU semantics and fork boundary | 4 | [`#23`](https://github.com/mumbo-org/mumbo/issues/23), [`#217`](https://github.com/mumbo-org/mumbo/issues/217), [`ADR 0004`](../adr/0004-cross-channel-audio.md) | `ADR 0004` Proposed; awaiting maintainer acceptance |
| Persistent chat history, cross-channel PMs, tree broadcast, object-storage attachments & rich-text format | 8 | [`#24`](https://github.com/mumbo-org/mumbo/issues/24), [`#216`](https://github.com/mumbo-org/mumbo/issues/216) | Room-scoped streams landed (`#241`); durable API in progress |
| Dual-plane split-brain UX matrix & cold-start session restoration | 5 | [`#21`](https://github.com/mumbo-org/mumbo/issues/21) | Apple/Rust state machines landed (`#222`, `#235`); cross-end UX open |
| Pre-call mic handoff, multichannel mapping, route recovery & per-user audio parity | 6 | [`#27`](https://github.com/mumbo-org/mumbo/issues/27), [`#28`](https://github.com/mumbo-org/mumbo/issues/28) | Apple/Windows core landed (`#224`, `#255`–`#257`); parity open |
| Per-remote-track pre-mix PCM DSP, pre-fader sidechain, WebRTC AEC reference alignment & VST3/CLAP Preset v2 | 7 | [`#29`](https://github.com/mumbo-org/mumbo/issues/29), [`#215`](https://github.com/mumbo-org/mumbo/issues/215) | 4-track lock-free rack landed (`#230`); per-remote/AEC spike open |
| LAN discovery (`_mumbo._tcp.`), bookmarks/deeplinks, social lists, stats visibility tiers | 9 | [`#20`](https://github.com/mumbo-org/mumbo/issues/20), [`#26`](https://github.com/mumbo-org/mumbo/issues/26) | Probe & stats API landed (`#233`); discovery/social open |
| Apple OS integrations, preferences/i18n/packaging & cross-platform shared-core boundary | 10 | [`#30`](https://github.com/mumbo-org/mumbo/issues/30), [`#31`](https://github.com/mumbo-org/mumbo/issues/31), [`#32`](https://github.com/mumbo-org/mumbo/issues/32) | Apple-first rule landed (`#252`); OS integrations open |

---

## 6. Legacy NeoMumble Defects Explicitly Excluded

The following known NeoMumble defects must **not** be replicated in Mumbo:

- `resetUserComment` clearing the caller's own comment instead of the target user's.
- Registered-user deletion mutating only local state without server-side persistence.
- `channelSearchText` UI state not actually filtering the rendered channel list.
- `MUMessagesDatabase` dropping and recreating the database on every startup.
- IPv6 ban address parsing collapsing addresses to zero (Mumbo uses Go `netip.Prefix` / `netip.Addr` in [`../../server/internal/policy/store.go`](../../server/internal/policy/store.go)).
- Handoff payloads carrying plaintext channel passwords.
- Real-time audio callback paths performing `NSLock` locking, heap allocation, or `NSDictionary` boxing (eliminated in [`../../clients/apple/Sources/MumboLiveKit/LiveKitAudioRackProcessor.swift`](../../clients/apple/Sources/MumboLiveKit/LiveKitAudioRackProcessor.swift) and [`../../clients/apple/Sources/MumboCore/LockFreeAudioDSP.swift`](../../clients/apple/Sources/MumboCore/LockFreeAudioDSP.swift)).

---

## 7. Verified Evidence Index (Repository-Relative Paths)

- **Control Plane (`server/`)**: [`rpc.go`](../../server/internal/livekit/rpc.go), [`moderation.go`](../../server/internal/livekit/moderation.go), [`grants.go`](../../server/internal/livekit/grants.go), [`rooms.go`](../../server/internal/livekit/rooms.go), [`token.go`](../../server/internal/livekit/token.go), [`tracker.go`](../../server/internal/presence/tracker.go), [`reconciler.go`](../../server/internal/presence/reconciler.go), [`router.go`](../../server/internal/api/router.go), [`admin_rooms.go`](../../server/internal/api/admin_rooms.go), [`admin_move_rpc.go`](../../server/internal/api/admin_move_rpc.go), [`admin_grants.go`](../../server/internal/api/admin_grants.go), [`admin_agents.go`](../../server/internal/api/admin_agents.go), [`admin_media.go`](../../server/internal/api/admin_media.go), [`password.go`](../../server/internal/channel/password.go), [`store.go`](../../server/internal/policy/store.go), [`redact.go`](../../server/internal/events/redact.go), [`config.go`](../../server/internal/config/config.go)
- **Contracts (`protocol/`)**: [`openapi.yaml`](../../protocol/openapi.yaml), [`mcp.yaml`](../../protocol/mcp.yaml)
- **Shared Rust Core (`core/`)**: [`recovery.rs`](../../core/crates/mumbo-core/src/recovery.rs), [`vad.rs`](../../core/crates/mumbo-core/src/vad.rs), [`channel_switch.rs`](../../core/crates/mumbo-core/src/channel_switch.rs), [`lib.rs`](../../core/crates/mumbo-voice/src/lib.rs), [`livekit_adapter.rs`](../../core/crates/mumbo-voice/src/livekit_adapter.rs), [`ffi.rs`](../../core/crates/mumbo-voice/src/ffi.rs)
- **Apple (`clients/apple/`)**: [`LiveKitVoiceTransport.swift`](../../clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift), [`LiveKitAudioRackProcessor.swift`](../../clients/apple/Sources/MumboLiveKit/LiveKitAudioRackProcessor.swift), [`MumboAudioUnitDSPChain.swift`](../../clients/apple/Sources/MumboLiveKit/MumboAudioUnitDSPChain.swift), [`ConnectionRecovery.swift`](../../clients/apple/Sources/MumboCore/ConnectionRecovery.swift), [`ChannelSwitch.swift`](../../clients/apple/Sources/MumboCore/ChannelSwitch.swift), [`AudioLifecycleController.swift`](../../clients/apple/Sources/MumboCore/AudioLifecycleController.swift), [`AudioTransmitController.swift`](../../clients/apple/Sources/MumboCore/AudioTransmitController.swift), [`LockFreeAudioDSP.swift`](../../clients/apple/Sources/MumboCore/LockFreeAudioDSP.swift), [`AudioPluginPresets.swift`](../../clients/apple/Sources/MumboCore/AudioPluginPresets.swift), [`LiveKitStreams.swift`](../../clients/apple/Sources/MumboCore/LiveKitStreams.swift), [`MediaQoS.swift`](../../clients/apple/Sources/MumboCore/MediaQoS.swift), [`UserStatsView.swift`](../../clients/apple/Sources/MumboUI/UserStatsView.swift), [`StreamPanelView.swift`](../../clients/apple/Sources/MumboUI/StreamPanelView.swift), [`MessagesView.swift`](../../clients/apple/Sources/MumboUI/MessagesView.swift)
- **Other Native & Web Clients**: [`VoiceForegroundService.kt`](../../clients/android/core-voice/src/main/kotlin/com/mumbo/core/voice/VoiceForegroundService.kt), [`ClientMcpBridge.kt`](../../clients/android/core-mcp/src/main/kotlin/com/mumbo/core/mcp/ClientMcpBridge.kt), [`voice.rs`](../../clients/linux/src/voice.rs), [`livekit-transport.ts`](../../clients/web/src/livekit-transport.ts), [`mcp.ts`](../../clients/web/src/mcp.ts), [`MainWindow.xaml.cs`](../../clients/windows/src/Mumbo.Windows/MainWindow.xaml.cs)
- **External NeoMumble Reference (`HOTXIANG/mumble-iphoneos`, not in this repository)**: `Source/Classes/MUConnectionController.{h,m}`, `Source/Classes/MUDatabase.m`, `Source/Classes/SwiftUI/ServerModelManager/*`, `Source/Classes/SwiftUI/Preferences/AudioPlugin{MixerView,RackManager,ChainPresets}.swift`, `MumbleKit/src/MumbleKit/MKAudio.h`, `MumbleKit/src/MumbleKit/MKAudio{Input,RemoteTrack,RemoteBus}Rack.swift`
