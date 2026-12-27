# Mumbo Architecture

Mumbo separates **voice platform semantics** (Go Control Plane in `server/`) from **real-time WebRTC media routing** (LiveKit SFU, forked at `mumbo-org/livekit`), consumed by **native-first clients** across desktop, mobile, and optional web.

---

## 1. Control Plane vs. Media Plane Responsibilities

| Responsibility | Mumbo Control Plane (`server/`) | LiveKit SFU (`mumbo-org/livekit`) |
| --- | --- | --- |
| Hierarchical channel tree | Source of truth (parent/child relationships, ordering, metadata) | Flat rooms only |
| User identity & authentication | Account/session auth, server password/ACL evaluation | Verifies signed JWT Access Tokens |
| Permissions / ACLs | Inherited channel ACLs, mute/deafen/move/manage rights | Enforces `VideoGrant` claims minted in JWT |
| Token minting | Issues short-lived LiveKit JWTs scoped per channel room | Validates JWT signature using shared API key/secret |
| Presence & room lifecycle | Receives signed webhooks; reconciles member counts & active rooms | Emits `participant_joined`, `participant_left`, `room_started`, `room_finished` webhooks |
| Media transport | None | Opus audio, WebRTC ICE/STUN/TURN, adaptive bitrate, DTX, congestion control |
| Persistence (planned M1+) | Channels, ACLs, server config, audit logs | Ephemeral room state (optional Redis 7 for multi-node HA) |

This split keeps `mumbo-org/livekit` close to upstream `livekit/livekit` while allowing Mumbo to evolve rich voice-community features independently.

---

## 2. Hierarchical Channel Tree → LiveKit Rooms

LiveKit rooms are flat identifiers. Mumbo maintains an explicit tree of channels in `server/internal/channel` (and mirrors it in `clients/apple/Sources/MumboCore` and `core/crates/mumbo-core`):

- Every server starts with a root channel (`id: "root"`).
- Each channel carries `id`, `parent_id`, `name`, `description`, `position`, `max_users`, `room_name`, and `created_at` (matching `protocol/openapi.yaml`).
- Deleting a channel rejects deleting `"root"` (`400 Bad Request`), returns `404 Not Found` if missing, and rejects deleting channels that still have children (`409 Conflict`).
- Sub-channel browsing shows the full tree without joining every WebRTC room; audio media connects only to the single active channel room by default. Cross-channel listening, channel linking, and whisper follow the OSS-compatible boundaries decided in [`adr/0004-cross-channel-audio.md`](adr/0004-cross-channel-audio.md) (no SFU fork and no Cloud-only LiveKit APIs).

---

## 3. ACL & Permissions Model

Planned M1+ ACLs follow an ordered, inheritable rule model inspired by traditional hierarchical voice servers:

- Rules evaluate from `root` down to the target channel, with explicit deny/allow overrides per user or group.
- Core permissions: `traverse`, `enter`, `speak`, `whisper`, `mute_deafen`, `move`, `make_channel`, `write_acl`.
- Enforcement is dual-layered:
  1. **Control Plane**: checks ACLs before mutating channels (`POST`/`DELETE /api/v1/channels`) or issuing join tokens (`POST /api/v1/channels/{id}/token`).
  2. **Media Plane (JWT Grants)**: translates effective permissions into LiveKit `VideoGrant` fields (`RoomJoin`, `Room`, `CanPublish`, `CanSubscribe`, `CanPublishData`, `RoomAdmin`).

---

## 4. JWT Token Issuance & Connection Flow

```mermaid
sequenceDiagram
  autonumber
  participant C as Native Client
  participant S as Mumbo Server (Go)
  participant L as LiveKit SFU

  C->>S: GET /api/v1/server
  S-->>C: Server metadata & LiveKit URL
  C->>S: GET /api/v1/channels
  S-->>C: Hierarchical channel list (id, parent_id, room_name)
  C->>S: POST /api/v1/channels/{id}/token (identity, display_name)
  S->>S: Validate channel & ACL permissions
  S->>S: Mint LiveKit JWT (NewAccessToken + VideoGrant)
  S-->>C: { url, token, channel_id, room_name, identity, display_name, expires_at }
  C->>L: Connect WebRTC with JWT
  L-->>S: POST /api/v1/webhooks/livekit (signed)
  S->>S: Verify signature & update presence state
```

All API contracts are specified in [`../protocol/openapi.yaml`](../protocol/openapi.yaml).

---

## 5. DAW-Style Audio Rack Preservation Plan

NeoMumble's signature DAW-style audio plugin mixer (AUv3 / Audio Unit insert chains, live meters, EQ/compressor/gate presets) is a core differentiator we preserve during the migration to LiveKit:

- **Apple (`clients/apple`)**: Keep the SwiftUI rack UI and preset management decoupled from MumbleKit MRC. Attach the DSP insert chain to the audio capture/render tap feeding the LiveKit Swift SDK custom audio track (or `AudioEngineObserver` / AVAudioEngine hook).
- **Desktop (`core/` + `clients/windows` + `clients/linux`)**: Model rack chain state (slot ordering, bypass flags, parameter snapshots) in shared Rust types inside `core/mumbo-core`, while platform audio hosts integrate native plugin formats (VST3/CLAP on Windows/Linux, AU on macOS/iOS).
- **Fallback Safety**: Always expose a clean bypass mode so voice communication remains reliable even if a third-party plugin fails to load or exceeds real-time CPU budgets.

See [`architecture/neomumble-ui-migration.md`](architecture/neomumble-ui-migration.md) for the module-by-module SwiftUI migration map.

---

## 6. Native Client Matrix

| Platform | Directory | UI Stack | Media SDK | Shared Logic |
| --- | --- | --- | --- | --- |
| iOS 17+ / macOS 14+ | `clients/apple/` | SwiftUI | LiveKit Swift SDK (`VoiceTransport` boundary) | `MumboCore` Swift package |
| Android | `clients/android/` | Kotlin + Jetpack Compose | LiveKit Android SDK | Android module / shared OpenAPI models |
| Windows | `clients/windows/` | C# WinUI 3 | Rust FFI (`core/mumbo-core`) + LiveKit | `core/mumbo-core` |
| Linux | `clients/linux/` | Rust + GTK4 / libadwaita | LiveKit Rust SDK | `core/mumbo-core` |
| Web (optional) | `clients/web/` | TypeScript | LiveKit JS SDK | Generated/typed OpenAPI + MCP client |

See [`architecture/cross-platform-parity-and-livekit-fork.md`](architecture/cross-platform-parity-and-livekit-fork.md) for the complete cross-platform capability parity matrix, OS-level exemption checklist, lean `core/` ownership boundary (`#32-D1=A`), and `mumbo-org/livekit` sync/fork-change governance policy.

### Official Platform Identifiers (`#31-D6`)

All official client identifiers use the `io.github.mumboorg.mumbo` reverse-domain prefix:

| Target | Identifier Kind | Official Value | Source Entrypoint / Notes |
| --- | --- | --- | --- |
| Apple (iOS / macOS Release) | `CFBundleIdentifier` | `io.github.mumboorg.mumbo` | [`clients/apple/scripts/run-macos-app.sh`](../clients/apple/scripts/run-macos-app.sh) |
| Apple (macOS Rolling Preview) | `CFBundleIdentifier` | `io.github.mumboorg.mumbo.apple.preview` | [`.github/workflows/rolling-preview.yml`](../.github/workflows/rolling-preview.yml) |
| Apple App Group | App Group ID | `group.io.github.mumboorg.mumbo` | Shared container for Widgets / Live Activities / extensions (non-sensitive metadata only) |
| Android | `applicationId` | `io.github.mumboorg.mumbo.android` | [`clients/android/app/build.gradle.kts`](../clients/android/app/build.gradle.kts) (Kotlin source `namespace` remains `com.mumbo.android`) |
| Linux | GTK / `AdwApplication` / D-Bus App ID | `io.github.mumboorg.mumbo.linux` | [`clients/linux/src/main.rs`](../clients/linux/src/main.rs) |
| Windows | `ApplicationId` / `assemblyIdentity` | `io.github.mumboorg.mumbo.windows` | [`Mumbo.Windows.csproj`](../clients/windows/src/Mumbo.Windows/Mumbo.Windows.csproj), [`app.manifest`](../clients/windows/src/Mumbo.Windows/app.manifest) (`AssemblyName` / exe remains `Mumbo.Windows`) |

---

## 7. OSS LiveKit Compatibility: Fast Channel Switch & Cross-Channel Boundary

In OSS `livekit-server` `v1.14.1` (`pkg/service/roommanager.go:949-955`), both `RoomService.MoveParticipant` and `RoomService.ForwardParticipant` are **Cloud-only stubs** that return `errors.New("not implemented")`. Mumbo never assumes those RPCs exist in self-hosted deployments and does not fork `mumbo-org/livekit` to reimplement them.

### Forced Move & Fast Channel Switch (`sfu_move` vs `rpc_switch`)

- `POST /api/v1/admin/rooms/{roomName}/participants/{identity}/move` attempts `RoomService.MoveParticipant` first (`move_mode: "sfu_move"`).
- When the SFU returns Twirp `Unimplemented` or OSS's `"not implemented"` stub error, the control plane falls back to **`RoomService.PerformRpc`** (fully implemented in OSS `v1.14.1`) with method **`mumbo.channel.switch`** (`move_mode: "rpc_switch"`).
- The payload carries a freshly minted, **short-lived target-room JWT (TTL ≤ 60s)** without privileged flags (`hidden`, `agent`, `recorder`). Raw JWTs are strictly redacted from logs, event buffers, error messages, and MCP responses; only `request_id`, `target_channel_id`, and `destination_room` are audited.
- On the client (`LiveKitVoiceTransport` / `MumboCore`), the handler verifies:
  1. Server-originated RPC caller (`callerIdentity` matches the non-empty UUID `requestId`; rejects empty `callerIdentity` to block hidden-participant spoofing as well as local and remote participant identities).
  2. Active `source_room` match, WebSocket scheme/origin match, `expires_at - issued_at <= 60s`, expiry window, and bounded `request_id` replay deduplication.
  3. **Generation isolation**: switching increments `connectionGeneration` and rejects stale room callbacks (`sourceRoom === room`) so disconnecting the old room never clobbers the new room's state, while preserving mute/deafen state and avoiding mic activation when muted/deafened.
  4. Configurable **`singlePeerConnection`** (`RoomOptions.singlePeerConnection`, default `true`) for low-latency reconnects on LiveKit OSS `>= 1.9.2`.
- Presence reconciliation for `rpc_switch` is driven by LiveKit webhooks (`participant_left` / `participant_joined`) after the client switches rooms.

### Cross-Channel Listening, Whisper & Channel Links (Boundary for `#23` & `#217`)

Because `ForwardParticipant` and `MoveParticipant` are Cloud-only in OSS `v1.14.1`, cross-channel listening, channel linking, and whisper (`#23`, `#217`) must **not** depend on them and must **not** fork `mumbo-org/livekit` SFU routing. See [`adr/0004-cross-channel-audio.md`](adr/0004-cross-channel-audio.md) for the full architectural evaluation, quantitative resource model, and phasing:

- **Single-`Room` preference**: where possible (e.g., M4+ logical channel-link clusters and intra-room whisper), prefer a single LiveKit `Room` combined with `UpdateSubscriptions`, `SubscriptionPermission`, `MutePublishedTrack`, and `PerformRpc("mumbo.channel.switch")`.
- **Multi-Channel Listening (M3)**: client-side $N+1$ subscribe-only secondary `Room` connections (`singlePeerConnection: true`) minted with mandatory least-privilege JWT grants (`canPublish: false`, `canPublishData: false`, `RoomAdmin: false`), platform concurrency caps (mobile ≤ 2 secondary rooms; desktop 4 soft / 8 hard), strict single-owner OS audio-session rules (Swift `isAutomaticConfigurationEnabled = false` on secondary rooms; Android `NoAudioHandler`; single mic publisher), local `ListenerRow` speaking rendering, and `(server_id, channel_id)` reconnect recovery.
- **Channel Linking & Whisper (M4+)**: deferred from M2–M3; control-plane ACLs (`listen`, `link_channel`, `whisper`) and token lifecycle remain exclusively in `server/`, keeping `mumbo-org/livekit` close to upstream.

---

## 8. AI-Native MCP Architecture

Both the control plane (`server/`) and clients expose native **Model Context Protocol (MCP `2025-03-26`)** interfaces specified in [`../protocol/mcp.yaml`](../protocol/mcp.yaml) so AI agents can inspect, control, and debug Mumbo end-to-end:

- **Control Plane (`mumbo-server`)**: Streamable HTTP endpoint at `/mcp` (`POST`/`DELETE`), `--mcp-stdio` mode, and `cmd/mumbo-mcp` proxy/standalone CLI backed by a diagnostic event ring buffer and webhook-reconciled presence store.
- **Clients**: Unified **Client MCP Debug Bridge** implemented in `core/crates/mumbo-core` (Rust + loopback HTTP + C-ABI FFI), `clients/apple` (`MumboClientMCPServer` + `Network.framework` loopback bridge + `MumboAppleMCP`), and `clients/web` (`MumboWebClientMCPBridge` + `MumboServerMCPClient`), with architecture contracts ready for Android, Linux, and Windows.

See [`AI_NATIVE.md`](AI_NATIVE.md) and [`adr/0003-ai-native-mcp.md`](adr/0003-ai-native-mcp.md).

---

## 9. Application-Layer SFrame E2EE Architecture

Mumbo supports optional **end-to-end encrypted voice channels** (`e2ee_enabled: true`) backed by LiveKit's relay-transparent **SFrame** encryption contract.

### Zero-Knowledge Relay Boundary

- Channels expose two read-only policy fields in `protocol/openapi.yaml` and the control plane API (`GET /api/v1/channels`, `GET /api/v1/channels/{id}`, `POST /api/v1/channels/{id}/token`):
  - `e2ee_enabled` (`boolean`, default `false`)
  - `e2ee_mode` (`none` | `sframe_shared_key` | `sframe_ratchet`)
- **The Mumbo control plane never accepts, stores, inspects, or logs plaintext E2EE room keys, epoch keys, ephemeral private keys, passphrases, or safety numbers.** Strict JSON decoding (`DisallowUnknownFields`) rejects unexpected key fields on channel creation and token minting endpoints.
- Client-to-client key exchange uses opaque `E2EEKeyEnvelope` structures (base64 AEAD ciphertext + `key_index` + `epoch` + `epoch_id` + `mode` + sender/recipient identities + ephemeral X25519 public key) exchanged over LiveKit Participant RPC (`mumbo.rpc.e2ee_key_exchange` / `mumbo.rpc.e2ee_public_key`) or Byte Streams (`mumbo.bytes.e2ee_envelope`). Neither the control plane nor the LiveKit SFU ever has access to plaintext epoch keys or ephemeral private keys.

### Forward-Secrecy Epoch Protocol (`sframe_ratchet`)

When a channel uses `e2ee_mode: "sframe_ratchet"`, clients run an automated **Forward-Secrecy epoch protocol**:

1. **Per-Session Ephemeral X25519 Key Agreement**:
   - On entering an `sframe_ratchet` room, each client generates a fresh ephemeral Curve25519 (`X25519`) keypair strictly in RAM (never persisted to disk; wiped on disconnect or channel switch).
   - Clients exchange only their ephemeral public keys via LiveKit Participant RPC (`mumbo.rpc.e2ee_public_key`) bound to SFU-verified participant identities.
   - Pairwise wrapping keys are derived via `HKDF-SHA256(X25519(eph_priv, peer_pub), salt="mumbo-e2ee-envelope-v1", info="mumbo-e2ee|<mode>|<keyIndex>|<sender>|<recipient>")` and used to seal the active epoch symmetric key with `AES-256-GCM` into an opaque `E2EEKeyEnvelope`.
2. **Per-Epoch HKDF-SHA256 Ratcheting**:
   - SFrame epoch keys are 256-bit (32-byte) symmetric keys derived via `HKDF-SHA256(IKM=current_epoch_key, salt="LKFrameEncryptionKey", info="mumbo-e2ee-epoch-<epoch>-index-<keyIndex>")`.
   - Previous epoch key bytes are deterministically zeroized (`memset_s` / volatile write) immediately after ratcheting forward, ensuring that compromising a current epoch key or passphrase cannot decrypt past audio or data frames.
3. **Automatic Rotation Triggers (Seamless Audio Continuity)**:
   - **Participant Join (`participant_joined`)**: Ratchets the epoch key forward and distributes wrapped `E2EEKeyEnvelope` payloads to peers so late joiners cannot decrypt prior epochs.
   - **Participant Leave (`participant_left`)**: Mixes fresh CSPRNG entropy into the HKDF ratchet, removes the departed peer's ephemeral public key, and redistributes to remaining peers so departed members cannot decrypt subsequent epochs.
   - **Periodic Epoch TTL (`ttl_expired`)**: Automatically rotates on a configurable epoch TTL (default `300s`), advancing `keyIndex = (keyIndex + 1) % keyRingSize` so in-flight frames encrypted under the previous ring slot continue decrypting cleanly without audio dropouts.
   - **Key Mismatch Recovery (`recovery`)**: If SFrame reports `missing_key` or `decryption_failed` (`keyMismatch`), the client surfaces a non-persistent recovery flow to re-seal/rotate a fresh epoch key and clear the mismatch.
4. **Verification Fingerprint & Zero Disk Persistence**:
   - Clients compute a deterministic, order-independent SHA-256 Forward-Secrecy verification fingerprint over `(roomName, epoch, keyIndex, sorted(identity, ephemeralPublicKey))` and an opaque `epoch_id` (`ep-<epoch>-k<keyIndex>-<prefix>`).
   - Raw symmetric keys, passphrases, and ephemeral private keys are never written to `UserDefaults`, Keychain, SQLite, or diagnostic logs.

### Transport Layer (DTLS 1.3 PQ) vs. Application Layer (SFrame)

- LiveKit `v1.14.1` OSS provides **DTLS 1.3 with `X25519MLKEM768`** post-quantum key exchange alongside TLS/SRTP for transport security between clients and the SFU.
- **DTLS 1.3 PQ is complementary to, and must not be represented as a replacement for, application-layer SFrame E2EE.** Transport encryption protects media in transit to/from the SFU, whereas SFrame ensures the SFU itself cannot decrypt audio/video frames, Data Channels, or Data Tracks.

### Cross-Platform SFrame Compatibility

All official LiveKit SDKs share compatible SFrame frame formats, `keyIndex` semantics, and HKDF/PBKDF2 derivation constants (`ratchetSalt = "LKFrameEncryptionKey"`, `ratchetWindowSize = 16`, `keyRingSize = 16`, `keySize = 32` bytes / 256-bit AES-GCM, `failureTolerance = -1`) verified by cross-platform golden test vectors across Apple (`MumboCoreTests`) and Rust (`mumbo-voice`):

| Platform | LiveKit SDK | SFrame Scope | Interop Contract |
| --- | --- | --- | --- |
| iOS / macOS (`clients/apple/`) | LiveKit Swift SDK | Media tracks, Data Channels, Data Tracks (`EncryptionOptions`) | Implemented: ephemeral X25519 + HKDF-SHA256 epoch controller, join/leave/TTL rotation, `E2EEKeyEnvelope` RPC/stream sealing, verification fingerprint, `keyMismatch` recovery, disconnect zeroization |
| Android (`clients/android/`) | LiveKit Android SDK | Media tracks, Data Channels, Data Tracks | Same SFrame framing, `ratchetSalt`, & `keyIndex` semantics |
| Linux / Windows (`core/`, `clients/linux/`, `clients/windows/`) | LiveKit Rust SDK | Media tracks, Data Channels, Data Tracks | Aligned constants (`ratchetSalt`, `ratchetWindowSize`, `keyRingSize`, `keySize`) & cross-platform HKDF-SHA256 golden test vectors in `mumbo-voice` |
| Web (`clients/web/`) | LiveKit JS SDK | WebRTC Insertable Streams (Worker-backed SFrame) | Same SFrame framing, `ratchetSalt`, & `keyIndex` semantics |

### Fail-Closed Mutual Exclusion (Egress / Recording / AI Agents)

- Server-side media consumers (LiveKit **Egress / Recording** and **AI Agents**) cannot decrypt SFrame E2EE payloads.
- The control plane enforces three **Fail-Closed `409 Conflict`** guards:
  - `e2ee_incompatible_grant` (`server/internal/api/admin_grants.go:247`) — `POST /api/v1/admin/channels/{id}/token` rejects `agent: true` or `recorder: true` on E2EE channels.
  - `e2ee_agent_forbidden` (`server/internal/api/admin_agents.go:112`) — `POST /api/v1/admin/channels/{id}/agents` rejects Agent dispatch on E2EE channels.
  - `e2ee_recording_forbidden` (`server/internal/api/admin_media.go:138`) — `POST /api/v1/admin/rooms/{roomName}/egress/start` rejects Egress recording on E2EE channels.

---

## 10. Self-Hosted Companion Services & Production HA Topology

Mumbo keeps `mumbo-org/livekit` as a clean upstream mirror and runs optional LiveKit companion services (`agents`, `egress`, `ingress`) as external processes coordinated over Redis.

See [`../deploy/README.md`](../deploy/README.md) for:
- Optional Compose profiles (`server`, `media-ext`, `agents`) and standalone dev templates (`deploy/egress.dev.yaml`, `deploy/ingress.dev.yaml`).
- `RoomAgentDispatch` / `lk.chat` / `lk.transcription` / `lk.agent.state` / OTel integration contract.
- `livekit-helm` HA checklist (`hostNetwork: true`, `7881/tcp` non-L7 rule, Redis Sentinel/Cluster, `regionaware` routing, `ServiceMonitor` on `:6789/metrics`, and OSS `v1.14.1` Cloud-only boundaries).

---

## 11. Post-`#205` LiveKit Official Technical Roadmap

For the complete 10-domain mapping to official LiveKit docs (`docs.livekit.io`), SDKs, example repositories, companion services, OSS `v1.14.1` caveats, phased execution order (P0 → P1 → P2), and sub-issue index (`#226`–`#232`), see [`architecture/livekit-official-roadmap.md`](architecture/livekit-official-roadmap.md) (tracked in `#234`, part of `#18`).

For the 10-domain NeoMumble (`HOTXIANG/mumble-iphoneos`) vs. LiveKit SFU business-logic, state-machine, audio-lifecycle, and implementation-status audit (reconciled against `main` @ `ef7ff24` and `#189`–`#258`, with unresolved trade-offs linked to `#18`–`#32` and ADRs), see [`architecture/neomumble-livekit-audit.md`](architecture/neomumble-livekit-audit.md) (tracked in `#201`, part of `#18`).

Key baseline invariants enforced across all roadmap workstreams:

- Keep `mumbo-org/livekit` close to upstream OSS `v1.14.1`; do not rely on Cloud-only APIs (`MoveParticipant`, `ForwardParticipant`, Krisp NC, Agent Insights).
- Keep SFrame E2EE parameters aligned across all SDKs (PBKDF2 for string passphrases vs. HKDF for raw keys; matching `ratchetSalt` / `ratchetWindowSize` / `keyRingSize` / `keySize`).
- Keep `7881/tcp` ICE-TCP out from behind L7 TLS terminators, and preserve fail-closed E2EE mutual exclusion with server-side recording and AI Agents.
- Preserve zero-dependency client MCP bridges and strict secret/JWT/IP redaction in logs and diagnostic event rings.

---

## 12. On-Device 48 kHz Neural 3A, BVC & Voice Model Manifest

All clients share an OSS self-hosted, client-side architecture for 48 kHz neural 3A (hybrid linear AEC → optional neural residual AES → `DeepFilterNet3` / `RNNoise` fallback → BVC emitting $p_{\text{target}}$ → Post-VAD LUFS/RMS AGC → True-Peak Limiter) and full-tier Background Voice Cancellation (**L1** zero-enrollment, **L2a** local voiceprint cosine gate, **L2b** streaming conditional TSE + optional neural AES):

- **Decision record:** [`adr/0006-on-device-neural-3a-and-bvc.md`](adr/0006-on-device-neural-3a-and-bvc.md) (Accepted, supersedes RFC `#404`).
- **Model manifest contract:** [`../protocol/voice-models.schema.json`](../protocol/voice-models.schema.json) (JSON Schema Draft 2020-12; HTTPS-only mirror URLs without userinfo, exact lowercase SHA-256 verification, bounded `size_bytes`, `sample_rate_hz: 48000`, `additionalProperties: false`).
- **Key boundaries & integration:**
  - Feeds into the existing 4-fixed-track capture hook and `LKAudioBuffer` Int16-scale contract documented in [`architecture/audio-plugin-mixer-livekit.md`](architecture/audio-plugin-mixer-livekit.md).
  - Respects the lean `core/` boundary (`#32-D1=A`) and OSS self-hosted guarantee in [`architecture/cross-platform-parity-and-livekit-fork.md`](architecture/cross-platform-parity-and-livekit-fork.md) (no Krisp Cloud dependency, no `mumbo-org/livekit` SFU fork changes).
  - **Voiceprint zero-upload privacy:** embeddings stay strictly local (`0600` on POSIX, non-synced Keychain on Apple, DPAPI/Credential Locker on Windows, `noBackupFilesDir` + Keystore on Android) and are never uploaded to `mumbo-server`/LiveKit SFU or logged/exposed via MCP.
  - **Real-time safety:** SPSC lock-free worker isolation, `RTF > 0.5` automatic fallback ladder down to `RNNoise`/WebRTC NS, and automatic bypass in Hi-Res / `music_hifi` mode.
