# ADR 0001: LiveKit SFU + Go Control Plane Backend

- **Status**: Accepted
- **Date**: 2026-12-24
- **Context**: Migrating Mumbo off legacy Mumble/Murmur transport and server architecture.

## Decision

Mumbo adopts **LiveKit SFU** (maintained via fork `mumbo-org/livekit`, tracking upstream `livekit/livekit`) for real-time WebRTC media routing, paired with a dedicated **Go Control Plane** (`server/`, module `github.com/mumbo-org/mumbo/server`) for hierarchical channel trees, ACLs, JWT token minting, and webhook state handling.

## Context & Problem Statement

Legacy Mumble/Murmur couples custom TCP/UDP framing, TLS certificates, channel state, and audio mixing into a single monolithic protocol and aging client SDK (`MumbleKit`, MRC Objective-C):

1. Maintaining custom NAT traversal, jitter buffers, adaptive congestion control, and cross-platform audio transport in-house is high cost.
2. Web, mobile, and backgrounded desktop environments benefit greatly from standards-based WebRTC with modern ICE/STUN/TURN and Opus tuning.
3. Extending a monolithic voice server with modern APIs (REST/OpenAPI, webhooks, scalable SFU clustering) is harder than separating control plane from media plane.

## Alternatives Considered

- **Stay on Murmur / MumbleKit**: Lowest immediate migration cost, but leaves mobile/desktop transport maintenance, MRC code debt, and lack of native WebRTC/SFU scaling unsolved.
- **Embed a custom WebRTC SFU inside Mumbo**: Too much media-plane complexity compared to leveraging an established Go SFU like LiveKit.
- **Pure LiveKit with no Mumbo Control Plane**: LiveKit rooms are flat and lack hierarchical channel trees, inherited ACLs, and NeoMumble-style server concepts.

## Consequences

### Positive
- Modern, battle-tested WebRTC SFU with official native SDKs (Swift, Android, Rust, JS) and optional Redis-backed scaling.
- Clean separation of concerns: `server/` owns product semantics and `protocol/openapi.yaml`; `mumbo-org/livekit` stays minimal and close to upstream.
- Fast local development using `devkey`/`secret` and either forked LiveKit source or Docker Compose.

### Negative / Trade-offs
- Two backend processes to deploy (`mumbo-server` + `livekit-server`), plus optional Redis for multi-node HA.
- Hierarchical features such as channel linking/whispering require explicit control-plane orchestration over flat LiveKit rooms.
- Webhook signatures and JWT grant scopes must be carefully validated to prevent spoofing or over-broad access.
