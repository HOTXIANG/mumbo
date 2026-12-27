# Contributing to Mumbo

Thank you for contributing to Mumbo! Please read this guide and [`docs/DEVELOPMENT_RULES.md`](docs/DEVELOPMENT_RULES.md) before opening an issue or pull request.

## Mandatory Development Workflow

All human contributors and automated agents **MUST** follow [`docs/DEVELOPMENT_RULES.md`](docs/DEVELOPMENT_RULES.md):

1. **Pre-Read:** Read [`AGENTS.md`](AGENTS.md), [`docs/DEVELOPMENT_RULES.md`](docs/DEVELOPMENT_RULES.md), and untracked `AGENTS.local.md` (if present; never commit it).
2. **Issue-First & Zero-Context Executable:** Open a self-contained Issue (`scripts/agent-flow.sh issue-create` or `.github/ISSUE_TEMPLATE/agent_task.yml`) with Background & Goal, Scope & Code Entrypoints, Non-Goals, Dependencies, Acceptance Criteria checkboxes, and Verification Commands.
3. **Claim, Owner ID & Isolate:** Run `scripts/agent-flow.sh claim <id> --owner <ID> --agent <name>` to apply `status:in-progress` and your personal GitHub ID label (e.g., `HOTXIANG`), skip Issues with other users' ID labels, and work inside an isolated git worktree branched from `origin/main`. If a self-owned Issue appears stuck, run `scripts/agent-flow.sh inspect <id>` first and take over with `--takeover --reason "..."` only when confirmed `STALLED`. Never commit, push, or force-push directly to `main`.
4. **PR Governance & CI-Gated Auto-Merge:** Submit via `scripts/agent-flow.sh pr-submit` (Conventional Commit title, `Closes #<id>` / `Part of #<id>`, concrete verification evidence). Same-repo non-draft PRs auto-merge (squash) once `Repo Hygiene & YAML Validation` and `CI Gate` pass, unless labeled `do-not-merge` or `status:blocked`.
5. **Contract Sync & Security:** Keep `protocol/`, `server/`, `core/`, and affected clients synchronized; never commit secrets, local-only files, or build artifacts.
6. **Apple-First UI Design & Replication:** For client UI changes, follow [`docs/UI_DESIGN_RULES.md`](docs/UI_DESIGN_RULES.md) — build on Apple (`clients/apple/`) first, archive screenshots and layout/logic specs under `docs/ui-reference/`, and faithfully replicate the Apple UI visually on other platforms using their native UI SDKs.

## Branch Naming

Use short, lowercase, hyphen-separated branch names prefixed by change type:

- `feat/<scope>-<short-desc>` — new features (e.g. `feat/server-webhook-sync`)
- `fix/<scope>-<short-desc>` — bug fixes (e.g. `fix/apple-channel-sort`)
- `docs/<short-desc>` — documentation changes
- `chore/<short-desc>` — tooling, CI, dependencies, refactors
- `refactor/<scope>-<short-desc>` — internal restructuring without behavior change

## Commit Messages (Conventional Commits)

Follow [Conventional Commits](https://www.conventionalcommits.org/):

```text
<type>(<scope>): <concise imperative summary>
```

Common types: `feat`, `fix`, `docs`, `refactor`, `test`, `ci`, `chore`, `perf`, `build`.
Common scopes: `server`, `protocol`, `core`, `apple`, `android`, `windows`, `linux`, `web`, `deploy`, `ci`, `docs`.

Examples:

- `feat(server): verify LiveKit webhook signatures`
- `fix(apple): preserve expanded channel nodes on refresh`
- `ci(desktop): run clippy with -D warnings`

## Pull Request Workflow & Review Checklist

1. Create a self-contained Issue first (`status:ready`) and link it (`Closes #<id>` or `Part of #<id>`).
2. Use `scripts/agent-flow.sh claim <id> --agent <name>` so parallel agents never collide on the same Issue or branch.
3. Keep PRs focused on a single concern/module when possible.
4. Update `protocol/openapi.yaml` (and `protocol/mcp.yaml` when applicable) in the same PR as any API change in `server/`, and keep `clients/apple` and `core/` models aligned.
5. Fill out `.github/PULL_REQUEST_TEMPLATE.md` including concrete verification commands and results (placeholder comments fail `pr-governance`).
6. Same-repo non-draft PRs enable GitHub squash auto-merge automatically and merge as soon as `Repo Hygiene & YAML Validation` and `CI Gate` pass (add `do-not-merge` or `status:blocked` to opt out).

### Reviewer Checklist

- Scope matches the linked Issue; no unrelated edits, stray binaries, or `*.local.md` files.
- API/model contracts remain consistent across `protocol/openapi.yaml`, `protocol/mcp.yaml`, `server/`, `core/`, and clients.
- No secrets, API keys (other than the standard local dev pair `devkey`/`secret` in dev configs), or personal paths committed.
- Tests cover the changed behavior and pass cleanly.
- Docs and ADRs updated if architecture, configuration, or public contracts change.
- For UI changes, `docs/UI_DESIGN_RULES.md` is followed (Apple-first design/implementation, `docs/ui-reference/` screenshots & layout/logic spec archived, and faithful native-SDK visual replication on non-Apple platforms).

## Issue Triage & Label Taxonomy

| Category | Labels |
| --- | --- |
| Workflow Status | `status:ready`, `status:needs-spec`, `status:in-progress`, `status:blocked`, `do-not-merge` |
| Owner ID | Contributor GitHub ID labels (e.g., `HOTXIANG`); auto-applied on `claim` to prevent duplicate work across users/agents. Never claim or take over an Issue carrying another contributor's ID label. |
| Area | `area:server`, `area:apple`, `area:android`, `area:windows`, `area:linux`, `area:web`, `area:livekit`, `area:protocol`, `area:ci` |
| Type | `type:migration` (plus standard `bug`, `enhancement`, `documentation`) |
| Priority | `prio:p0` (blocker/outage), `prio:p1` (milestone critical), `prio:p2` (nice-to-have / backlog) |

Use the YAML Issue forms under `.github/ISSUE_TEMPLATE/` (start with `agent_task.yml`) so bugs, features, and platform tasks remain cold-start executable.

## Native Client SDK Guidelines

Mumbo is **native-first**. Do not replace native UI frameworks with cross-platform WebView wrappers. While SDK stacks remain native per platform, visual design and ergonomics follow the **Apple-first benchmark** documented in [`docs/UI_DESIGN_RULES.md`](docs/UI_DESIGN_RULES.md) — build on Apple first, archive screenshots and layout/logic specs under `docs/ui-reference/`, and faithfully replicate Apple's UI effect on other native platforms:

- **Apple (`clients/apple/`)**: SwiftUI + LiveKit Swift SDK (`macOS 14+`, `iOS 17+`). Keep UI separated from `VoiceTransport` so unit tests run offline.
- **Android (`clients/android/`)**: Kotlin + Jetpack Compose + LiveKit Android SDK.
- **Windows (`clients/windows/`)**: C# WinUI 3 calling `core/mumbo-core` via clean C-ABI FFI.
- **Linux (`clients/linux/`)**: Rust + GTK4 / libadwaita + LiveKit Rust SDK.
- **Web (`clients/web/`)**: Optional TypeScript + LiveKit JS SDK client.
- **Shared Core (`core/`)**: Pure Rust protocol/tree logic shared by desktop clients; keep platform-specific UI and OS audio backends outside `core/`.

## Developing Against the Forked LiveKit Repository

We maintain a fork at [`mumbo-org/livekit`](https://github.com/mumbo-org/livekit) (typically cloned as a sibling directory `/Users/hotxiang/Coding/livekit`, or customized via `LIVEKIT_SRC_DIR`).

### Keeping the Fork in Sync with Upstream

```bash
cd "${LIVEKIT_SRC_DIR:-../livekit}"
git remote -v
# origin   https://github.com/mumbo-org/livekit.git
# upstream https://github.com/livekit/livekit.git

git fetch upstream
git checkout master   # or the upstream default branch
git merge --ff-only upstream/master
git push origin master
```

### When to Modify LiveKit vs. Mumbo

- Put **Mumbo product logic** (channel tree, hierarchy, ACLs, user accounts, presets, webhooks) in `server/`.
- Modify the **LiveKit fork** only for SFU/media-plane behavior that cannot be achieved through public LiveKit APIs, tokens, room metadata, or webhooks. Document every fork patch clearly and keep changes minimal so upstream rebases/merges stay simple.

### Running Locally Against the Fork

```bash
LIVEKIT_SRC_DIR=/path/to/livekit make dev-livekit
```

See [`docs/LOCAL_DEV.md`](docs/LOCAL_DEV.md) for details.

## License

By contributing to Mumbo, you agree that your contributions will be licensed under the [Apache License, Version 2.0](LICENSE).
