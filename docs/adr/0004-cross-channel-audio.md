# ADR 0004: LiveKit Architectures for Multi-Channel Listening, Channel Linking, and Whisper

- **Status**: Proposed
- **Date**: 2026-12-24
- **Tracking**: `#217` (Part of `#201`, `#18`; Related: `#23`, `#20`, `#25`, `#234`, [`ADR 0001`](0001-livekit-backend.md))

---

## 1. Context & Problem Statement

In NeoMumble (`HOTXIANG/mumble-iphoneos`), a single persistent Murmur TCP/UDP connection lets the server multiplex cross-channel audio cheaply in software:

- **Multi-Channel Listening**: a client listens to additional channels without leaving its active channel, with `ListenerRow` speaking indicators, local concurrent-intent deduplication, and automatic reconnect restoration.
- **Channel Linking**: two or more channels are bidirectionally bridged so participants in linked channels hear each other and see linked channel counts.
- **Whisper / Shout**: targeted audio transmission to a user, group, or channel subset (note: NeoMumble only defines the `MKPermissionWhisper` ACL bit and has no shipped Whisper UI).

Mumbo migrates media transport to **LiveKit SFU** (`mumbo-org/livekit`, tracking upstream OSS `livekit/livekit` `v1.14.1`) paired with the Go Control Plane (`server/`), where **1 Mumbo channel maps to 1 flat LiveKit `Room`** ([`ADR 0001`](0001-livekit-backend.md), [`../ARCHITECTURE.md`](../ARCHITECTURE.md)). LiveKit rooms are isolated by default, creating four structural tensions:

| Capability | NeoMumble (Single Murmur Connection) | LiveKit OSS `v1.14.1` (Isolated Flat Rooms) | Core Architectural Tension |
| --- | --- | --- | --- |
| **Multi-Channel Listening** | Protocol flag on existing connection; zero extra sockets | Listening to $N$ extra channels requires $N+1$ WebRTC `PeerConnection`s or SFU cross-room forwarding | Mobile battery/thermal budget, cellular data, and process-global `AVAudioSession` / `AudioHandler` singleton conflicts |
| **Channel Linking** | Server routing table treats linked channels as a connected component | Distinct `Room`s cannot see or forward media to each other | Merging rooms causes reconnect/SID churn; server-side bridging adds latency and CPU; `ForwardParticipant` is Cloud-only |
| **Cross-Channel Speaking Indicator (`ListenerRow`)** | Server broadcasts speaking state over the single control/audio link | Unconnected rooms expose no real-time VAD/speaking events to outsiders | Relaying high-frequency speaking events over control-plane SSE risks saturating `PublicEventHub` |
| **Whisper / Shout** | ACL permission bit only (no UI in NeoMumble) | Requires targeted track subscriptions in a shared room or ephemeral private rooms | High signaling/UX complexity relative to unproven core product demand |

### Hard Constraints Verified Against LiveKit OSS `v1.14.1`

1. **`MoveParticipant` and `ForwardParticipant` are LiveKit Cloud-only**: in self-hosted OSS `v1.14.1` (`pkg/service/roommanager.go:949-955`), both RPCs return `"not implemented"`. Neither may be used as the foundation for channel linking, multi-channel listening, or whisper.
2. **Minimal-Fork Invariant ([`ADR 0001`](0001-livekit-backend.md))**: `mumbo-org/livekit` must stay close to upstream OSS `livekit/livekit`. Modifying SFU core routing without passing the ADR-0001 review gate is forbidden.
3. **Single-`Room` Preference**: whenever a feature can be realized inside a single LiveKit `Room` via `RoomService.UpdateSubscriptions`, `SubscriptionPermission`, and `MutePublishedTrack` (all supported in OSS `v1.14.1` and already exposed in `server/internal/livekit/rooms.go` and `server/internal/livekit/rooms_acl.go`), prefer a single `Room` over multiple simultaneous `Room` instances to avoid OS audio-focus conflicts.
4. **Process-Global Audio Singletons on Mobile SDKs**: in both `livekit/client-sdk-swift` (`AudioManager.shared`) and `livekit/client-sdk-android` (`AudioHandler` / `AudioSwitchHandler`), OS audio session and focus ownership are process-wide singletons. Any multi-`Room` design must enforce strict single-owner audio session and single-microphone rules.

---

## 2. Candidate Architecture Evaluation

### 2.1 Multi-Channel Listening

| Option | Architecture | Pros | Cons & Risks | ADR-0001 / OSS `v1.14.1` Fit |
| --- | --- | --- | --- | --- |
| **Option A (Recommended for M3)** | **Client-side $N+1$ subscribe-only `Room` connections**: primary `Room` holds mic + audio session ownership; each listened channel opens a secondary `Room` with a strict subscribe-only JWT (`canPublish: false`, `canPublishData: false`) and `singlePeerConnection: true`. | Zero `mumbo-org/livekit` fork changes; works on stock OSS `v1.14.1`; native sub-100 ms `ActiveSpeakersChanged` for `ListenerRow`; clean per-channel E2EE isolation. | Scales linearly in WebRTC PCs, RAM, and battery; requires strict singleton audio-session isolation on iOS/Android and hard concurrency caps. | **Full compliance** — uses standard `TokenMinter` (`server/internal/livekit/token.go`) and official SDKs. |
| **Option B (Rejected)** | **SFU-side cross-room track forwarding / virtual subscription** via custom fork of `mumbo-org/livekit`. | Single client `PeerConnection`; lowest mobile battery/RAM overhead at high $N$. | Deep divergence from upstream `livekit/livekit` (room router, participant permissions, webhook semantics, Redis multi-node routing, E2EE key scoping); high rebase burden on every upstream release. | **Violates ADR-0001** — fails the minimal-fork gate because Option A satisfies practical concurrency caps. |
| **Option C (Fallback)** | **Defer completely or restrict to desktop-only indefinitely**. | Zero mobile audio-session risk; lowest near-term engineering cost. | Regresses a signature NeoMumble iOS/macOS workflow (`ChannelView` + `ListenerRow`). | Compliant, but unnecessary once Option A is bounded by mobile caps (≤ 2 secondary rooms). |

**Decision (Multi-Channel Listening)**: Adopt **Option A** with strict platform concurrency caps (**mobile: max 2 secondary rooms / 3 total; desktop: soft cap 4 / hard cap 8**), mandatory subscribe-only JWT enforcement, and single-owner OS audio-session isolation. Ship desktop + shared contract first in **M3**, followed by capped mobile support in late **M3**.

---

### 2.2 Channel Linking

| Option | Architecture | Pros | Cons & Risks | ADR-0001 / OSS `v1.14.1` Fit |
| --- | --- | --- | --- | --- |
| **Option A (Recommended for M4+)** | **Logical room merge (Single Shared LiveKit `Room`)**: control plane maps a linked channel cluster to one shared LiveKit `Room` while preserving the hierarchical channel tree in `server/` and client UI; linking/unlinking migrates affected participants via `PerformRpc("mumbo.channel.switch")` (short-lived JWT ≤ 60 s). Optional intra-cluster routing uses `UpdateSubscriptions` / `SubscriptionPermission`. | Single `PeerConnection` per client (aligns with single-`Room` preference); zero SFU fork changes; no extra transcoding latency; works with SFrame E2EE (shared cluster key). | Reconnect / SID churn (~200–500 ms audio blip) at the exact moment a link is created or dissolved; control plane must maintain virtual channel-to-room mapping and presence projection. | **Full compliance** — builds directly on existing `rpc_switch` (`server/internal/livekit/rooms.go`) and `UpdateSubscriptions` (`rooms_acl.go`). |
| **Option B (Rejected for core)** | **Server-side media bridge** via Egress/Ingress or a custom Go/Rust forwarding Bot joining both rooms and republishing mixed/per-track audio. | Zero client reconnect on link/unlink; keeps 1:1 channel-to-room mapping intact. | Adds 40–120 ms encode/decode hop latency; server CPU scales with linked pairs; breaks SFrame E2EE (relay bot cannot decrypt/mix E2EE frames, violating fail-closed E2EE rules); requires bot lifecycle & HA orchestration. | Compliant with ADR-0001, but operationally heavy and incompatible with E2EE channels. |
| **Option C (Interim M2–M3)** | **Defer full bidirectional linking to M4+**; cover read-only monitoring use cases in M3 via Multi-Channel Listening (Option A above). | Keeps M2/M3 focused on core parity without destabilizing room-to-channel invariants. | Does not provide bidirectional talk-across-channels until M4+. | **Full compliance** — clean phased delivery. |

**Decision (Channel Linking)**: Defer full bidirectional Channel Linking to **M4+** (**Option C** for M2–M3). When implemented in M4+, adopt **Option A (Logical Shared `Room` with `rpc_switch` migration)** rather than server-side media bots or SFU forks. Do not rely on Cloud-only `ForwardParticipant` or `MoveParticipant`.

---

### 2.3 Whisper / Shout

| Option | Architecture | Pros | Cons & Risks | ADR-0001 / OSS `v1.14.1` Fit |
| --- | --- | --- | --- | --- |
| **Option A** | **On-demand ephemeral private `Room`**: control plane mints short-lived tokens for a temporary 1v1 or small-group whisper `Room` and invites targets via `PerformRpc` or SSE. | Works across arbitrary channels without merging rooms; isolated E2EE scope possible. | Slow PTT start-up (ICE + DTLS handshake adds 300–800 ms, unacceptable for instant PTT whisper); compounds mobile multi-`Room` audio-focus complexity; requires dual-mic routing or primary mic ducking. | Compliant, but poor PTT ergonomics and high mobile risk. |
| **Option B (Preferred for M4+ intra-room / linked cluster)** | **Single-`Room` dedicated `whisper` audio track + targeted subscription**: publisher publishes a secondary audio track (or switches track permission) restricted via `SubscriptionPermission` / `RoomService.UpdateSubscriptions` + `MutePublishedTrack` so only intended targets receive it. | Zero extra `Room` or `PeerConnection`; zero OS audio-session conflict; sub-100 ms PTT whisper activation inside the same room or linked cluster. | Scoped to participants already in the same LiveKit `Room` (or logically linked cluster); cross-channel whisper to unlinked rooms is not covered without Option A. | **Full compliance** — aligns with maintainer's single-`Room` preference and OSS `v1.14.1` `UpdateSubscriptions`. |
| **Option C (Recommended for M2–M3)** | **Defer Whisper UI & runtime to M4+** (retain `whisper` ACL bit in schema for forward compatibility, matching NeoMumble's current state). | Avoids building complex signaling/UX for a feature NeoMumble itself never shipped UI for; preserves M2/M3 schedule. | No whisper until M4+. | **Full compliance**. |

**Decision (Whisper / Shout)**: Defer to **M4+** (**Option C**). Preserve the `whisper` ACL permission bit in control-plane schemas (`docs/ARCHITECTURE.md` §3). When prioritized in M4+, implement **Option B** first for intra-room / linked-cluster whisper, and only evaluate **Option A** if cross-channel whisper across unlinked rooms is explicitly requested.

---

## 3. Product Priority & Milestone Phasing

| Capability | Priority | Target Milestone | Scope & Entry Criteria |
| --- | --- | --- | --- |
| **Single-`Room` Baseline & Audio Session Hygiene** | P0 | **M2** | Keep 1 active `Room` per client; ensure `MumboAudioSessionCoordinator` (Apple) and `AudioSwitchHandler` (Android) cleanly isolate audio ownership so secondary rooms can later attach without refactoring. |
| **Multi-Channel Listening** | P1 | **M3** | Desktop (`core/mumbo-core`, Linux, Windows) + Apple macOS/iOS + Android via subscribe-only secondary `Room`s; enforce `canPublish: false`, `canPublishData: false`, platform caps (mobile ≤ 2, desktop 4/8), local `ListenerRow` speaking UI, and `(server_id, channel_id)` reconnect recovery. |
| **Channel Linking** | P2 | **M4+** | Implement Logical Shared `Room` cluster mapping + `rpc_switch` migration only after M3 cross-platform clients stabilize and `link_channel` ACLs are in place. |
| **Whisper / Shout** | P3 | **M4+** | Keep `whisper` ACL bit reserved; implement Option B (same-room targeted track subscription) only when product telemetry/user feedback justifies dedicated whisper UX. |

---

## 4. Quantitative Resource Model (Client $N+1$ Subscribe-Only `Room`s)

### Modeling Assumptions

- **Audio codec**: Opus mono voice (`24–32 kbps` active speech, DTX enabled `~3–5 kbps` when silent, plus ~4–6 kbps SRTP/UDP/ICE keepalive overhead per active `PeerConnection`).
- **Transport**: LiveKit `RoomOptions.singlePeerConnection = true` (supported on LiveKit OSS `>= 1.9.2`, verified in `v1.14.1` and `clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift`). With `singlePeerConnection: true`, each `Room` uses **1 WebRTC `PeerConnection`** and **1 signaling WebSocket** (whereas legacy dual-PC mode doubles `PeerConnection` count to `2*(N+1)`).
- **Publish asymmetry**: **Only the primary `Room` publishes microphone audio** (~32 kbps active uplink). Every secondary `Room` has `canPublish: false` and `canPublishData: false`, consuming only RTCP receiver reports / ICE keepalives (~1.5 kbps uplink per room).
- **Memory per secondary `Room`**: ~12–18 MB native heap (WebRTC `PeerConnection`, DTLS/SRTP contexts, Opus decoder instances, jitter buffers, and SDK state) on iOS/Android/Rust.

### Per-Client Resource Table ($N$ Secondary Listening Rooms + 1 Primary Room)

| Metric | Primary Only ($N=0$, 1 Room) | $N=2$ Listening (3 Rooms Total) | $N=4$ Listening (5 Rooms Total) | $N=8$ Listening (9 Rooms Total) |
| --- | --- | --- | --- | --- |
| **WebRTC `PeerConnection`s (`singlePeerConnection: true`)** | 1 | 3 | 5 | 9 |
| **WebRTC `PeerConnection`s (legacy dual-PC fallback)** | 2 | 6 | 10 | 18 |
| **Signaling WebSockets** | 1 | 3 | 5 | 9 |
| **Uplink Bandwidth (1 local speaker active)** | ~36 kbps | ~39 kbps | ~42 kbps | ~48 kbps |
| **Downlink Bandwidth (all rooms silent / DTX idle)** | ~8 kbps | ~24 kbps | ~40 kbps | ~72 kbps |
| **Downlink Bandwidth (1 active speaker per room)** | ~36 kbps | ~108 kbps | ~180 kbps | ~324 kbps |
| **Downlink Bandwidth (burst: 2 active speakers per room)** | ~68 kbps | ~204 kbps | ~340 kbps | ~612 kbps |
| **Estimated Extra Client RAM (vs. Primary Only)** | Baseline (0 MB) | +24–36 MB | +48–72 MB | +96–144 MB |
| **Mobile CPU / Radio Wakeups (iOS & Android)** | Baseline (1.0×) | ~1.5–1.8× (acceptable; modest battery impact) | ~2.3–3.0× (elevated cellular radio tail & Opus decode wakeups) | ~3.8–5.0× (high thermal throttling & OS background-kill risk) |
| **Recommended Platform Cap** | All platforms | **Mobile Hard Cap (iOS / Android)** | **Desktop Default Soft Cap** | **Desktop Hard Ceiling (explicit user opt-in)** |

### Key Takeaways from the Model

1. **Bandwidth is manageable, but radio wakeups and thermal load dominate on mobile**: even at $N=4$, audio downlink (~180 kbps) fits easily on LTE/5G, yet 5 concurrent ICE/DTLS/RTCP timers and parallel Opus decode/mix threads prevent mobile CPUs and cellular modems from entering low-power sleep states.
2. **Enforced Platform Caps**:
   - **iOS / Android**: hard cap of **2 secondary listening rooms** (3 total `Room`s). Attempting to listen to a 3rd channel prompts the user to stop listening to an existing one.
   - **macOS / Windows / Linux / Web**: default soft cap of **4 secondary rooms** (5 total), configurable up to a **hard ceiling of 8 secondary rooms** (9 total).
3. **`singlePeerConnection: true` is mandatory** for all secondary rooms so `PeerConnection` count stays $N+1$ rather than $2(N+1)$.

---

## 5. Platform Audio Session & Multi-`Room` Singleton Rules

Because official mobile LiveKit SDKs manage OS audio hardware via process-wide singletons, multi-`Room` implementations **must** enforce strict ownership boundaries:

1. **Single Microphone Publisher Invariant**: across all active `Room` instances in a process, **at most one `Room` (the primary active channel) may ever enable microphone capture** (`LocalParticipant.setMicrophone(enabled: true)`). Secondary rooms are strictly receive-only.
2. **Apple (iOS / macOS — `livekit/client-sdk-swift`, `clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift`)**:
   - `AudioManager.shared` is a process-wide singleton.
   - Only the primary `Room` acquires `.activeCall` through `MumboAudioSessionCoordinator`.
   - Secondary `Room` instances **must** disable automatic `AVAudioSession` configuration (`AudioManager.shared.audioSession.isAutomaticConfigurationEnabled = false` once primary owns the session, or configure the secondary `Room` without re-configuring `AVAudioSession` category/mode/route).
   - Secondary rooms **must not** attach `LiveKitAudioRackBridge` capture processors or register CallKit / hardware-mute handlers; only their remote audio tracks feed the output mix (with optional per-room ducking/gain attenuation so primary channel speech stays intelligible).
3. **Android (`livekit/client-sdk-android`, `clients/android/core-voice/.../LiveKitVoiceTransport.kt`)**:
   - `AudioHandler` / `AudioSwitchHandler` is a process-wide audio focus and routing controller.
   - Only the primary `Room` instantiates and owns `AudioSwitchHandler` (`MODE_IN_COMMUNICATION`, Bluetooth/speaker routing, audio focus).
   - Every secondary `Room` **must** be constructed with `NoAudioHandler` via `LiveKitOverrides(audioOptions = AudioOptions(audioHandler = NoAudioHandler()))` (or an explicit shared manual focus coordinator) so connecting/disconnecting a secondary room never drops or steals Android `AudioFocus` from the primary call.
4. **Desktop Rust (`core/crates/mumbo-voice`, Linux / Windows)**:
   - Each secondary `Room` runs with `singlePeerConnection: true` and receive-only `NativeAudioStream` sinks mixed into the single application audio output device (e.g., `cpal`), while microphone capture (`NativeAudioSource`) remains bound solely to the primary `Room`.

---

## 6. Cross-Room `ListenerRow` Speaking Indicator Synchronization

We evaluated two mechanisms for rendering live speaking indicators (`ListenerRow` green highlights) for listened channels:

| Mechanism | How It Works | Latency | Server / SSE Load | OSS `v1.14.1` Support |
| --- | --- | --- | --- | --- |
| **Option 1: Control-Plane SSE Relay** | Server subscribes to speaking state and broadcasts throttled `speaking_updated` frames over `GET /api/v1/events` (`server/internal/api/events_stream.go`). | 150–400 ms (server hop + throttle window) | High — `PublicEventHub` uses a 256-event ring and 64-frame per-subscriber queue; high-frequency VAD chatter risks dropping critical `channel_*` / `presence_updated` frames. | **Not natively supported** — LiveKit OSS webhooks do not emit `active_speakers_changed` events; requires a server-side bot in every room. |
| **Option 2 (Selected): Local Secondary-`Room` Rendering** | Client renders `ListenerRow` speaking indicators directly from the connected secondary `Room`'s `ActiveSpeakersChanged` / participant speaking callbacks. | < 100 ms (direct SFU signaling) | **Zero additional control-plane SSE traffic**. | **Native in all official LiveKit SDKs**. |

### Decision

- **Use Option 2 (Local Secondary-`Room` Rendering)** for `ListenerRow` speaking indicators.
- For channels the user is **not** actively listening to, the channel tree continues to rely on low-frequency `presence_updated` SSE events from `GET /api/v1/events` (participant membership & counts only — never live VAD speaking indicators).
- Once a user starts listening to a channel, the connected secondary `Room` delivers native `ActiveSpeakersChanged` events directly to the UI to drive `ListenerRow` indicators with zero control-plane amplification.

---

## 7. Permission Model, Subscribe-Only Token Security & Reconnect Semantics

### 7.1 ACL-to-`VideoGrant` Mapping

Mumbo ACL permissions map onto `server/internal/livekit/token.go` (`TokenRequest` / `auth.VideoGrant`) and `server/internal/livekit/rooms.go` (`RoomManager`) as follows:

| Mumbo ACL Permission | Control-Plane Enforcement (`server/`) | LiveKit `VideoGrant` / Server RPC Mapping |
| --- | --- | --- |
| `enter` + `speak` (Primary Channel) | `POST /api/v1/channels/{id}/token` | `RoomJoin: true`, `Room: room_name`, `CanSubscribe: true`, `CanPublish: <speak>`, `CanPublishData: true`, `Hidden: false`, `Agent: false`, `Recorder: false` |
| `listen` (Secondary Listening Channel) | `POST /api/v1/channels/{id}/token` (with `mode: "listen"`, or dedicated `/listen-token` endpoint in M3) | **Mandatory Least-Privilege Subscribe-Only Grant** (see below) |
| `link_channel` (M4+) | Admin/moderator link endpoint validates `link_channel` on all target channels | Updates virtual channel-cluster mapping and triggers `PerformRpc("mumbo.channel.switch")` (short-lived JWT ≤ 60 s) |
| `whisper` (M4+) | Validates `whisper` ACL before issuing/updating targeted subscription permissions | `RoomService.UpdateSubscriptions` / `SubscriptionPermission` inside the shared `Room` |

### 7.2 Mandatory Least-Privilege Constraints for Subscribe-Only Listening Tokens

Every JWT minted for a secondary listening `Room` **must** be constructed server-side in `server/internal/livekit/token.go` with the following non-negotiable invariants (client requests cannot escalate these fields):

- `RoomJoin: true`, `Room: <target_channel.room_name>`
- `CanSubscribe: true`
- **`CanPublish: false`** (hard-enforced; SFU rejects any attempt to publish audio/video/screen tracks)
- **`CanPublishData: false`** (hard-enforced; blocks chat/DataChannel/RPC injection into listened channels)
- `CanPublishSources: nil` (empty)
- `CanUpdateOwnMetadata: false`
- `RoomAdmin: false`, `Agent: false`, `Recorder: false`
- `Hidden: false` with participant attribute `mumbo.role=listener` so channel members transparently see listeners in `ListenerRow` (matching NeoMumble's social model; any future silent-audit mode requires an explicit admin-only ACL, never standard `listen`)
- **Short TTL**: ≤ 10 minutes (aligned with `#208` token refresh policy); raw JWTs are never logged or exposed to MCP event rings.
- **Immediate Revocation**: when a user's `listen` ACL is revoked or the user is kicked/banned, `server/` invokes `RoomManager.RevokeParticipantTokens` (`RoomService.RemoveParticipant` with `revoke_token_ts`) on the listened room to sever the secondary connection and invalidate outstanding tokens.
- **Same-Channel Guard**: requesting a listen token for the user's own active primary channel is rejected/deduplicated (a single `identity` cannot hold two concurrent connections to the same LiveKit `Room` without triggering `DUPLICATE_IDENTITY`).
- **E2EE Channels (`e2ee_enabled: true`)**: listening to an E2EE channel requires the client to possess that channel's SFrame key material; if missing, fail closed and surface `keyMismatch` on that `ListenerRow` without playing undecrypted frames.

### 7.3 Reconnect Recovery & Concurrent Intent Deduplication (`server_id + channel_id`)

Clients maintain a desired-listener registry keyed by composite key **`(server_id, channel_id)`**:

1. **Local Concurrent Intent Deduplication**: rapid user taps or programmatic toggles on the same `(server_id, channel_id)` coalesce behind a single-flight in-flight intent state (`idle` → `connecting` / `disconnecting`), preventing duplicate `Room` instances or race-condition leaks (matching NeoMumble's `ServerModelManager+Channels` behavior).
2. **Primary-First Recovery Order**: after a network drop or server reconnect:
   - Step 1: Reconnect the **primary** `Room` first so OS audio session (`MumboAudioSessionCoordinator` / `AudioSwitchHandler`) and microphone ownership are deterministically restored.
   - Step 2: Reconcile the desired `(server_id, channel_id)` set against the freshly fetched channel tree (`GET /api/v1/channels`).
   - Step 3: Re-mint fresh subscribe-only tokens and reconnect secondary rooms with **jittered staggered backoff** (e.g., 150–300 ms spacing, respecting the platform cap) to avoid thundering-herd ICE/signaling bursts.
3. **Terminal Error Pruning**: if token minting returns `403 Forbidden` (`listen` ACL revoked) or `404 Not Found` (channel deleted), remove `(server_id, channel_id)` from the desired-listener set and notify the UI cleanly—never loop-retry.
4. **Primary Promotion Atomicity**: if the user switches their primary channel into a channel currently in the desired-listener set, atomically disconnect and remove the secondary `Room` for `(server_id, channel_id)` **before** connecting the primary `Room` to avoid a self-inflicted `DUPLICATE_IDENTITY` disconnect.

---

## 8. ADR-0001 Fork Governance Gate (`mumbo-org/livekit`)

Per [`ADR 0001`](0001-livekit-backend.md), **`mumbo-org/livekit` will NOT be modified** for Multi-Channel Listening, Channel Linking, or Whisper.

### Why Existing LiveKit OSS `v1.14.1` Primitives Are Sufficient

| LiveKit Primitive | Used By Mumbo For | Why No SFU Fork Is Needed |
| --- | --- | --- |
| **`VideoGrant` (`CanPublish: false`, `CanPublishData: false`, `CanSubscribe: true`)** | Subscribe-only listening tokens | Enforces read-only media isolation directly inside stock LiveKit SFU JWT verification. |
| **`Participant.Attributes` (`mumbo.role=listener`)** | `ListenerRow` role tagging | Built-in low-frequency metadata avoids custom protocol fields. |
| **`RoomService.PerformRpc` (`mumbo.channel.switch`)** | Forced move & future Channel Link cluster migration | Fully implemented in OSS `v1.14.1`; cleanly replaces Cloud-only `MoveParticipant`. |
| **`RoomService.UpdateSubscriptions` & `SubscriptionPermission` & `MutePublishedTrack`** | Future intra-room / linked-cluster Whisper & selective routing | Fully implemented in OSS `v1.14.1` and already wrapped in `server/internal/livekit/rooms_acl.go`. |
| **`RoomService.RemoveParticipant` (`revoke_token_ts`)** | Immediate listener revocation on ACL change | Prevents revoked listeners from reconnecting with cached JWTs. |
| **Signed Webhooks + `ListParticipants` reconciliation** | Channel presence & ghost-user cleanup | Keeps control-plane presence accurate without custom SFU state hooks. |

### Fork Admission Checklist (Required Before Any Future `mumbo-org/livekit` Change)

Any future proposal to introduce SFU-side cross-room forwarding into `mumbo-org/livekit` **must** supersede this ADR and demonstrate, item by item, why **all** of the following failed with measured production data:
1. Bounded client multi-`Room` subscribe-only connections (`singlePeerConnection: true`).
2. Logical single-`Room` cluster merging with `UpdateSubscriptions` / `SubscriptionPermission` / `MutePublishedTrack`.
3. `PerformRpc`-driven room transitions (`mumbo.channel.switch`).
4. `VideoGrant`, `Participant.Attributes`, and signed Webhook orchestration in `server/`.
5. External companion relay services (keeping the SFU core untouched).

---

## 9. Consequences

### Positive
- Preserves [`ADR 0001`](0001-livekit-backend.md): zero `mumbo-org/livekit` fork divergence and zero dependency on Cloud-only LiveKit APIs (`MoveParticipant`, `ForwardParticipant`).
- Establishes clear, testable boundaries for M3 Multi-Channel Listening: mandatory `canPublish: false` / `canPublishData: false`, mobile cap ≤ 2 / desktop cap 4–8, singleton audio-session isolation, local `ListenerRow` speaking indicators, and `(server_id, channel_id)` reconnect recovery.
- Prevents premature complexity in M2/M3 by deferring Channel Linking and Whisper to M4+ with concrete single-`Room`-first designs ready when needed.

### Negative / Trade-offs
- Mobile users are capped at 2 concurrent listened channels (3 total rooms) to protect battery, thermal headroom, and `AVAudioSession` / `AudioFocus` stability.
- Future M4+ Channel Linking via logical room merge will incur a brief (~200–500 ms) `rpc_switch` audio transition when admins dynamically create or break a link.
- Cross-channel Whisper across unlinked rooms remains unsupported unless an ephemeral-room or relay design is explicitly approved later.
