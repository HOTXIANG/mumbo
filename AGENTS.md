# AGENTS.md — Mumbo Coding Conventions

Concise guidance for automated coding agents working in `HOTXIANG/mumbo`.

## Mandatory Development Rules (Read First!)

Read [`docs/DEVELOPMENT_RULES.md`](docs/DEVELOPMENT_RULES.md) before starting any task. Summary of the mandatory rules:

1. **Mandatory Pre-Read:** Read `AGENTS.md`, `docs/DEVELOPMENT_RULES.md`, and — if present in the repo root — the untracked local file `AGENTS.local.md` (for local-only build/test hosts and machine-specific setup; never commit `AGENTS.local.md`).
2. **Issue-First:** Create a GitHub Issue (scope, acceptance criteria, labels) before writing code or editing docs.
3. **Branch & PR Only:** Never commit, push, or force-push directly to `main`. Always branch from `origin/main` using Conventional branch names (`feat/...`, `fix/...`, `docs/...`, `chore/...`) and open a Pull Request linking the Issue (`Closes #<id>` or `Part of #<id>`).
4. **No Direct Merge to `main`:** Do NOT merge PRs directly into `main`. PRs must pass CI and wait for explicit maintainer/user review and merge approval.

## Repository Layout

- `server/` — Go control plane (`github.com/HOTXIANG/mumbo/server`). Entrypoint: `cmd/mumbo-server`.
- `protocol/` — OpenAPI 3.1 contract (`protocol/openapi.yaml`).
- `core/` — Shared Rust workspace (`core/crates/mumbo-core`) for desktop FFI & tree/protocol models.
- `clients/apple/` — Swift Package (`MumboCore`, `MumboUI`) for macOS 14+ / iOS 17+ using SwiftUI + LiveKit Swift SDK.
- `clients/android/` — Kotlin + Jetpack Compose + LiveKit Android SDK.
- `clients/windows/` — C# WinUI 3 + `core/mumbo-core` FFI.
- `clients/linux/` — Rust + GTK4 / libadwaita + LiveKit Rust SDK.
- `clients/web/` — Optional TypeScript + LiveKit JS SDK.
- `deploy/`, `scripts/`, `Makefile` — Local dev stack (LiveKit + Redis 7 + optional `mumbo-server`).
- `docs/` — Architecture, roadmap, local dev, ADRs, NeoMumble migration plan.
- `.github/` — Issue/PR templates and CI/release workflows.

## Verification Commands per Module

Run only the checks relevant to your change (or `make test-all` when changing shared contracts):

- **Go server (`server/`)**:
  `cd server && go vet ./... && go test -race ./... && go build ./cmd/mumbo-server && rm -f mumbo-server && golangci-lint run`
- **Apple (`clients/apple/`)**:
  `cd clients/apple && swift test`
- **Rust core (`core/`)**:
  `cd core && cargo fmt --check && cargo clippy -- -D warnings && cargo test`
- **Web (`clients/web/`)**:
  When dependencies are installed: `cd clients/web && npx tsc --noEmit`
- **Repo / YAML / Shell**:
  `ruby -ryaml -e 'Dir[".github/**/*.yml","deploy/*.yml","protocol/openapi.yaml"].each { |f| YAML.load_file(f) }'`
  `bash -n scripts/dev-livekit.sh`

## Native-First SDK Rules

- Preserve each platform's native UI stack and official LiveKit SDK (`swift`, `android`, `rust`, `js`).
- Keep UI layers decoupled from live network/media transport via clean interfaces (e.g., `VoiceTransport` in `clients/apple`) so unit tests run offline and fast.
- Do not introduce Electron, Flutter, React Native, or WebView shells for native clients.
- Do not commit generated build artifacts (`DerivedData/`, `.build/`, `target/`, `node_modules/`, compiled binaries).

## LiveKit Fork Boundary

- The LiveKit SFU fork lives in a sibling repository (`HOTXIANG/livekit`, default `../livekit` or `LIVEKIT_SRC_DIR`).
- Keep product logic (channel trees, ACLs, JWT issuance, webhooks) inside `server/`.
- Only propose changes in `HOTXIANG/livekit` for media-plane requirements that cannot be implemented via LiveKit APIs, grants, metadata, or webhooks.

## Contracts & Secrets

- Keep `protocol/openapi.yaml`, `server/` HTTP handlers/JSON tags, `clients/apple/Sources/MumboCore`, and `core/crates/mumbo-core` synchronized when changing API schemas.
- Never commit real credentials, tokens, private keys, `.env` files, or personal secrets. Only the well-known local dev pair (`devkey` / `secret`) may appear in dev-only configs (`deploy/livekit.dev.yaml`, `deploy/docker-compose.dev.yml`, `server/` safe dev defaults).
- License is Apache-2.0.
