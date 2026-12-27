# Mumbo

Cross-platform voice communication platform powered by **LiveKit SFU**, a **Go control plane**, and **native-first clients** across iOS, macOS, Android, Windows, Linux, and optional Web.

基于 **LiveKit SFU**、**Go 控制面** 与 **全平台原生客户端**（iOS / macOS / Android / Windows / Linux / 可选 Web）的跨平台语音通信平台。

---

## Overview / 概述

Mumbo replaces legacy Mumble/Murmur transport and server infrastructure with modern WebRTC media routing via [LiveKit](https://github.com/livekit/livekit) (developed against our fork at `mumbo-org/livekit`), while preserving the hierarchical channel-tree UX, permission model, and DAW-style audio processing workflow pioneered in NeoMumble.

Mumbo 使用 [LiveKit](https://github.com/livekit/livekit)（基于 `mumbo-org/livekit` 分叉维护）承担实时 WebRTC 媒体转发，由独立的 Go 控制面服务（`server/`）负责频道树、权限/ACL 与 JWT 签发；客户端坚持各平台原生技术栈，延续 NeoMumble 的频道树与 DAW 风格音频插件机架体验。

## Architecture / 架构总览

```mermaid
flowchart TB
  subgraph Clients["Native-First Clients / 原生客户端"]
    Apple["clients/apple<br/>SwiftUI + LiveKit Swift SDK"]
    Android["clients/android<br/>Jetpack Compose + LiveKit Android SDK"]
    Windows["clients/windows<br/>WinUI 3 + Rust FFI"]
    Linux["clients/linux<br/>GTK4 / libadwaita + LiveKit Rust SDK"]
    Web["clients/web (optional)<br/>TypeScript + LiveKit JS SDK"]
  end

  Core["core/mumbo-core<br/>Shared Rust Core (tree, protocol, FFI)"]
  Windows --> Core
  Linux --> Core

  subgraph Backend["Backend / 后端"]
    CP["server/<br/>Mumbo Control Plane (Go)<br/>Channel Tree · ACL · Token Minting · Webhooks"]
    LK["LiveKit SFU<br/>(fork: mumbo-org/livekit)<br/>WebRTC Audio/Media Routing"]
    Redis["Redis 7<br/>(optional HA state)"]
  end

  Apple & Android & Windows & Linux & Web -->|"HTTPS / REST (protocol/openapi.yaml)"| CP
  Apple & Android & Windows & Linux & Web -->|"WebRTC (JWT Access Token)"| LK
  CP -->|"Mint JWT & Room API"| LK
  LK -->|"Signed Webhooks"| CP
  LK -.->|"Distributed state"| Redis
```

## Monorepo Layout / 仓库结构

| Path | Description |
| --- | --- |
| [`server/`](server/) | Go control plane (`github.com/mumbo-org/mumbo/server`): health, server info, hierarchical channel tree CRUD, LiveKit JWT minting, webhook verification. |
| [`protocol/`](protocol/) | OpenAPI 3.1 contract (`protocol/openapi.yaml`) and canonical MCP contract (`protocol/mcp.yaml`). |
| [`core/`](core/) | Shared Rust workspace (`mumbo-core`) with channel tree models, protocol types, and FFI boundary for desktop clients. |
| [`clients/apple/`](clients/apple/) | SwiftUI + LiveKit Swift SDK (iOS 17+ / macOS 14+), migrating UI from NeoMumble. |
| [`clients/android/`](clients/android/) | Kotlin + Jetpack Compose + LiveKit Android SDK. |
| [`clients/windows/`](clients/windows/) | C# WinUI 3 + Rust FFI (`core/mumbo-core`). |
| [`clients/linux/`](clients/linux/) | Rust + GTK4 / libadwaita + LiveKit Rust SDK. |
| [`clients/web/`](clients/web/) | Optional TypeScript + LiveKit JS SDK client. |
| [`deploy/`](deploy/) | Local dev LiveKit config and Docker Compose stack (`Redis 7` + `livekit-server` + optional `mumbo-server` profile). |
| [`scripts/`](scripts/) | Developer helper scripts (`dev-livekit.sh`). |
| [`docs/`](docs/) | Architecture, roadmap, local dev guide, ADRs, and migration plan. |

## Quickstart / 本地快速开始

Prerequisites: Go (see `server/go.mod`), Rust (`rustup`), Swift 5.9+ / Xcode (for Apple), and either a local checkout of `mumbo-org/livekit` or Docker.

```bash
# 1. Start LiveKit SFU in dev mode (runs ../livekit or falls back to Docker)
make dev-livekit

# 2. In another terminal, start the Go control plane
make dev-server

# 3. Verify health endpoint
curl http://127.0.0.1:8080/healthz
```

Run tests per module:

```bash
make test-server   # Go vet + race tests
make test-apple    # swift test in clients/apple
make test-core     # cargo fmt/clippy/test in core/
make test-all      # all of the above
```

See [`docs/LOCAL_DEV.md`](docs/LOCAL_DEV.md) for full setup options including Docker Compose and running against a forked LiveKit source tree.

## Documentation / 文档导航

- [Development Rules (`docs/DEVELOPMENT_RULES.md`)](docs/DEVELOPMENT_RULES.md) — Mandatory multi-agent workflow: zero-context executable Issues, worktree claiming, PR governance, and CI-gated auto-merge.
- [UI Design Rules (`docs/UI_DESIGN_RULES.md`)](docs/UI_DESIGN_RULES.md) — Mandatory Apple-first UI benchmark: design/build on Apple first, archive screenshots & layout/logic specs under `docs/ui-reference/`, and faithfully replicate on other native platforms.
- [Architecture (`docs/ARCHITECTURE.md`)](docs/ARCHITECTURE.md) — Control plane vs. SFU responsibilities, channel-tree-to-room mapping, ACLs, JWT flow, audio rack plan.
- [LiveKit Official Technical Roadmap (`docs/architecture/livekit-official-roadmap.md`)](docs/architecture/livekit-official-roadmap.md) — Post-`#205` 10-domain mapping to official LiveKit docs, SDKs, examples, OSS `v1.14.1` caveats, and P0/P1/P2 execution order (`#234`).
- [NeoMumble UI Migration (`docs/architecture/neomumble-ui-migration.md`)](docs/architecture/neomumble-ui-migration.md) — SwiftUI module audit and migration targets from NeoMumble.
- [NeoMumble UI Reference Kit (`docs/ui-reference/neomumble/README.md`)](docs/ui-reference/neomumble/README.md) — Archived screenshots (iPhone/iPad/Live Activity), Glass logos, extracted design tokens, and screen-by-screen catalog.
- [Roadmap (`docs/ROADMAP.md`)](docs/ROADMAP.md) — Milestones M0–M5 and acceptance criteria.
- [Local Development (`docs/LOCAL_DEV.md`)](docs/LOCAL_DEV.md) — Forked LiveKit, Docker Compose, server, and clients.
- [AI-Native & MCP Guide (`docs/AI_NATIVE.md`)](docs/AI_NATIVE.md) — Native MCP (`2025-03-26`) support across server and clients, `.mcp.json`, and AI-agent debugging playbooks.
- [ADR 0001 — LiveKit Backend (`docs/adr/0001-livekit-backend.md`)](docs/adr/0001-livekit-backend.md)
- [ADR 0002 — Native Client SDKs (`docs/adr/0002-native-client-sdks.md`)](docs/adr/0002-native-client-sdks.md)
- [ADR 0003 — AI-Native MCP (`docs/adr/0003-ai-native-mcp.md`)](docs/adr/0003-ai-native-mcp.md)
- [Contributing (`CONTRIBUTING.md`)](CONTRIBUTING.md) · [Security (`SECURITY.md`)](SECURITY.md) · [Code of Conduct (`CODE_OF_CONDUCT.md`)](CODE_OF_CONDUCT.md)

## License

Licensed under the [Apache License, Version 2.0](LICENSE).
