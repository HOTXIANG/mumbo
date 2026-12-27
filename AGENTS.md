# AGENTS.md — Mumbo Coding Conventions

Concise guidance for automated coding agents working in `mumbo-org/mumbo`.

## Mandatory Agent Development Workflow (Read First!)

Every AI agent and human contributor **MUST** follow [`docs/DEVELOPMENT_RULES.md`](docs/DEVELOPMENT_RULES.md):

1. **Pre-Read:** Read `AGENTS.md`, `docs/DEVELOPMENT_RULES.md`, `docs/UI_DESIGN_RULES.md` (for any client UI task), and untracked `AGENTS.local.md` (if present; **never** commit `AGENTS.local.md` or `*.local.md`).
2. **Issue-First (Zero-Context Executable):** Create a self-contained GitHub Issue before writing code or docs — include Background & Goal, Scope & exact Code Entrypoints, explicit Non-Goals, Dependencies (`Depends on #<id>` or `None`), Acceptance Criteria (`- [ ]`), and exact Verification Commands (no chat-only references).
3. **Claim, Owner ID & Isolate:** Check `scripts/agent-flow.sh ready --owner <ID>` and claim with `scripts/agent-flow.sh claim <id> --owner <ID> --agent <name>` (applies both `status:in-progress` and your personal GitHub ID label, e.g., `HOTXIANG`, auto-creating it if absent). **Skip** any Issue carrying another contributor's ID label. If an Issue carries your own ID label and appears stuck, **must** run `scripts/agent-flow.sh inspect <id>` first; only take over with `claim <id> --takeover --reason "..."` once confirmed completely `STALLED`. **Never** commit, push, or force-push directly to `main`.
4. **PR & CI-Gated Auto-Merge:** Submit via `scripts/agent-flow.sh pr-submit --issue <id> --title "<type>(<scope>): <summary>" --body-file <pr.md>`. Same-repo non-draft PRs automatically squash-merge once `Repo Hygiene & YAML Validation` and `CI Gate` pass (opt out with `do-not-merge` / `status:blocked`).
5. **Contract Sync & Cleanup:** Keep `protocol/`, `server/`, `core/`, and clients synced; never commit secrets or build artifacts; run `scripts/agent-flow.sh cleanup <pr> <worktree>` after merge.
6. **Apple-First UI Design & Replication:** Follow [`docs/UI_DESIGN_RULES.md`](docs/UI_DESIGN_RULES.md) — design and build UI on `clients/apple/` first per Apple HIG, aesthetics, and ergonomics; archive Light/Dark screenshots (canonical macOS Liquid Glass baselines **MUST** be captured from the real `MumboApp` executable's production scenes — `WindowGroup("Mumbo")` / `MumboWorkspaceView`, `Settings { PreferencesView }`, `Window("Audio Plugin Mixer")`, real `.sheet`/`.popover`/`QLPreviewPanel` — seeded with 100% synthetic data via `MockVoiceTransport` + in-memory `MumboSessionStore` in a focused active-key window `NSApp.isActive && window.isKeyWindow` via `screencapture -x -o -l <windowID>` or `SCScreenshotManager`; no dummy showcase apps, hand-assembled fake `VStack`/`HStack` chrome, detached `.borderless` subviews, or silent offscreen `cacheDisplay`/`ImageRenderer` fallbacks except explicit `*-unfocused-*` or unmodified-component `*-component-matrix-*` sheets) and layout/interaction specs (including scene name + `scripts/capture-macos-ui-reference.sh --scenario <id>`) under `docs/ui-reference/`; then faithfully replicate Apple's visual look and interaction logic on Android, Windows, Linux, and Web using their native UI SDKs.

## Repository Layout

- `server/` — Go control plane (`github.com/mumbo-org/mumbo/server`). Entrypoint: `cmd/mumbo-server`. Optional embedded admin UI via `-tags adminui` (`server/internal/adminui`).
- `admin/` — Standalone TypeScript + Vite + Preact web operations panel (zero-CDN, no LiveKit client SDK).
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
  `cd server && go vet ./... && go test -race ./... && go build -o mumbo-server ./cmd/mumbo-server && go build -o mumbo-mcp ./cmd/mumbo-mcp && rm -f mumbo-server mumbo-mcp && golangci-lint run`
- **Apple (`clients/apple/`)**:
  `cd clients/apple && swift test && swift build --product MumboAppleMCP`
- **Rust core (`core/`)**:
  `cd core && cargo fmt --check && cargo clippy -- -D warnings && cargo test`
- **Admin UI (`admin/`)**:
  `cd admin && npm ci && npm run check && npm run lint && npm run test && npm run build`
  Embedded single-binary build: `make build-admin-embedded` (builds `admin/dist/`, copies to gitignored `server/internal/adminui/dist/`, compiles with `-tags adminui`).
- **Web (`clients/web/`)**:
  `node --test clients/web/test/mcp.test.ts` (and `cd clients/web && npx tsc --noEmit` when dependencies are installed)
- **Full-feature AI-agent MCP E2E**:
  `make test-mcp-agent` (`python3 -B scripts/mcp_agent_e2e.py`; CI runs with `--skip-apple`)
- **Real-user 5-gate release testing**:
  `make test-real-user-gate` (offline unit tests). See [`docs/REAL_USER_QA_TESTING.md`](docs/REAL_USER_QA_TESTING.md) for live release gating via `scripts/qa_real_user_gate.py` and remote Windows 2-client verification via `scripts/qa_win_real_user.py`.
- **Repo / YAML / Shell / Governance**:
  `make test-governance` (`python3 -m unittest discover -s scripts -p 'test_*.py' -v && for f in scripts/*.sh; do test -x "$f" && bash -n "$f"; done`)
  `ruby -ryaml -e 'Dir[".github/**/*.yml",".github/**/*.yaml","deploy/*.yml","protocol/*.yaml"].each { |f| YAML.load_file(f) }'`

## AI-Native & MCP Debugging

- Mumbo implements native MCP (`2025-03-26`, JSON-RPC 2.0) on both the Go control plane (`protocol/mcp.yaml`, `/mcp`, `--mcp-stdio`, `cmd/mumbo-mcp`; 103 tools [28 core + 73 admin + 2 debug] / 13 resources [5 base + 8 admin] / 7 prompts; `MUMBO_MCP_ADMIN_TOOLS` defaults to `false`, fail-closed since `#178`, and `MUMBO_MCP_DEBUG_TOOLS` defaults to `true` in dev) and clients (`core/crates/mumbo-core`, `clients/apple`, `clients/web`, `clients/linux`, `clients/windows`, `clients/android/core-mcp`; 35 canonical v2 tools [+4 optional connected / Apple DAW rack tools] / 12 resources / 2 prompts).
- Keep `protocol/mcp.yaml`, `protocol/openapi.yaml`, `server/internal/mcp`, `core/crates/mumbo-core/src/mcp.rs`, `clients/apple/Sources/MumboCore`, `clients/web/src/mcp.ts`, and `clients/android/core-mcp` synchronized when changing MCP tools, resources, or prompts.
- Keep all MCP layers zero-new-dependency (stdlib / existing deps only).
- In stdio MCP modes, keep `stdout` strictly JSON-RPC 2.0 and route all logs to `stderr`.
- Never expose `LIVEKIT_API_SECRET`, `MUMBO_MCP_AUTH_TOKEN`, `MUMBO_ADMIN_BOOTSTRAP_TOKEN`, S3 credentials, Ingress/WHIP stream keys, raw minted JWTs, plaintext invite codes, DM message bodies, search queries, or old bio text in event ring buffers, audit logs, or redacted config outputs.
- Client debug bridges must bind strictly to loopback (`127.0.0.1` / `localhost` / `::1`) and remain debug-only (`MumboApp` uses port `8081`, configurable via `MUMBO_APPLE_MCP_PORT`, opt-out `MUMBO_APPLE_MCP_DISABLED=1`).
- See `docs/AI_NATIVE.md` and `.mcp.json` for agent connection details.

## Native-First SDK Rules

- Preserve each platform's native UI stack and official LiveKit SDK (`swift`, `android`, `rust`, `js`).
- Keep UI layers decoupled from live network/media transport via clean interfaces (e.g., `VoiceTransport` in `clients/apple`) so unit tests run offline and fast.
- Do not introduce Electron, Flutter, React Native, or WebView shells for native clients.
- Do not commit generated build artifacts (`DerivedData/`, `.build/`, `target/`, `node_modules/`, compiled binaries).

## Apple-First UI Design Rules

- **Single UI benchmark:** Apple (`clients/apple/`, iOS 17+ / macOS 14+) is the authoritative UI/UX design benchmark. Build and verify new/updated UI on Apple first according to Apple HIG, aesthetics (SwiftUI + Liquid Glass / translucency, typography, spacing, motion), and ergonomics.
- **Record before porting:** Capture clean, synthetic-data Light/Dark screenshots plus layout metrics, design tokens, and interaction/state logic under `docs/ui-reference/` before replicating to other platforms. Canonical macOS Liquid Glass baselines require a focused active-key window (`NSApp.isActive && window.isKeyWindow`) via WindowServer composition (`screencapture -x -o -l <windowID>` or `SCScreenshotManager`) running the real `MumboApp` production scenes (`WindowGroup("Mumbo")` / `MumboWorkspaceView`, `Settings { PreferencesView }`, `Window("Audio Plugin Mixer")`, real `.sheet`/`.popover`/`QLPreviewPanel`) seeded with `MockVoiceTransport` + in-memory `MumboSessionStore`; unfocused/default `.borderless` windows, dummy/throwaway showcase apps, hand-assembled fake `VStack`/`HStack` chrome/sidebars/toolbars, detached subview captures, and silent offscreen `cacheDisplay`/`ImageRenderer` fallbacks are forbidden except narrow `*-unfocused-*` comparison shots and explicit `*-component-matrix-*` micro-state sheets embedding unmodified production components (never replacing full-window baselines). Every `docs/ui-reference/<slug>/README.md` archiving macOS captures must record macOS version, active/key assertion status, capture method, exact `MumboApp` scene name, and reproducible command (`scripts/capture-macos-ui-reference.sh --scenario <id>`, introduced by the companion Apple capture-mode task) (see [`docs/UI_DESIGN_RULES.md`](docs/UI_DESIGN_RULES.md)).
- **Faithful native replication:** Android (Jetpack Compose), Windows (WinUI 3), Linux (GTK4/libadwaita), and Web must imitate and faithfully replicate Apple's visual appearance and interaction logic while staying on their native UI SDKs (per `docs/adr/0002-native-client-sdks.md` and `docs/UI_DESIGN_RULES.md`). Only narrow OS-level chrome exceptions (window controls, system tray, ongoing notification, permission dialogs, shortcut modifiers) are allowed.
- **Apple-native capability parity (no "OS-only" excuses):** Non-Apple clients must custom-build Apple system/HIG capabilities on their native SDKs per the mandatory **Apple-Native Capability Replication Mandate** in [`docs/UI_DESIGN_RULES.md`](docs/UI_DESIGN_RULES.md) and the canonical token/capability matrix in [`docs/ui-reference/apple-native-parity/README.md`](docs/ui-reference/apple-native-parity/README.md); only the 5 narrow OS-chrome exceptions apply.
- **Cross-platform Liquid Glass & scroll-performance red line:** Follow the **Cross-Platform Native Liquid Glass Material Strategy & Scroll-Performance Red Line** in [`docs/UI_DESIGN_RULES.md`](docs/UI_DESIGN_RULES.md) and canonical spec in [`docs/ui-reference/liquid-glass-materials/README.md`](docs/ui-reference/liquid-glass-materials/README.md) — heavy refractive/blur shaders on static floating chrome only, zero per-item scrolling shaders, banned `GskGLShader` / `wgpu` on Linux GTK4, zero-CDN Web, graceful fallbacks, and ADR-0002 preserved.

## LiveKit Fork Boundary

- The LiveKit SFU fork lives in a sibling repository (`mumbo-org/livekit`, default `../livekit` or `LIVEKIT_SRC_DIR`).
- Keep product logic (channel trees, ACLs, JWT issuance, webhooks) inside `server/`.
- Only propose changes in `mumbo-org/livekit` for media-plane requirements that cannot be implemented via LiveKit APIs, grants, metadata, or webhooks.

## Contracts & Secrets

- Keep `protocol/openapi.yaml`, `server/` HTTP handlers/JSON tags, `clients/apple/Sources/MumboCore`, and `core/crates/mumbo-core` synchronized when changing API schemas.
- Never commit real credentials, tokens, private keys, `.env` files, or personal secrets. Only the well-known local dev pair (`devkey` / `secret`) may appear in dev-only configs (`deploy/livekit.dev.yaml`, `deploy/docker-compose.dev.yml`, `server/` safe dev defaults).
- License is Apache-2.0.
