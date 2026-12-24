# Contributing to Mumbo

Thank you for contributing to Mumbo! Please read this guide and [`docs/DEVELOPMENT_RULES.md`](docs/DEVELOPMENT_RULES.md) before opening an issue or pull request.

## Mandatory Development Rules

All human contributors and automated agents **MUST** follow [`docs/DEVELOPMENT_RULES.md`](docs/DEVELOPMENT_RULES.md):

1. **Mandatory Pre-Read (开发前必读):** Read [`AGENTS.md`](AGENTS.md) and [`docs/DEVELOPMENT_RULES.md`](docs/DEVELOPMENT_RULES.md) before starting any development, refactoring, bug fix, or documentation task.
2. **Issue-First (先提 Issue 再开发):** Create a GitHub Issue (scope, acceptance criteria, labels) before writing code or editing docs.
3. **Branch & PR Only (仅通过分支与 PR 提交):** Never commit, push, or force-push directly to `main`. Always branch from `origin/main` using Conventional branch names (`feat/...`, `fix/...`, `docs/...`, `chore/...`, `refactor/...`) and open a Pull Request linking the Issue (`Closes #<id>` or `Part of #<id>`).
4. **No Direct Merge to `main` (禁止直接合并进主分支):** Automated agents must not merge PRs directly into `main`. Every PR must pass CI and wait for explicit maintainer/user review and merge approval.
5. **Contract Sync & Verification (契约同步与验证):** Keep `protocol/openapi.yaml`, `server/`, `core/`, and affected clients synchronized; run relevant module checks and record concrete verification evidence in the PR body.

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

1. Link an existing Issue (`Closes #<id>` or `Part of #<id>`).
2. Keep PRs focused on a single concern/module when possible.
3. Update `protocol/openapi.yaml` in the same PR as any API change in `server/`, and keep `clients/apple` and `core/` models aligned.
4. Ensure relevant CI checks pass (repo hygiene, server, apple, desktop, android, web).
5. Fill out `.github/PULL_REQUEST_TEMPLATE.md` including concrete verification commands and results.

### Reviewer Checklist

- Scope matches the linked Issue; no unrelated edits or stray binaries.
- API/model contracts remain consistent across `protocol/openapi.yaml`, `server/`, `core/`, and clients.
- No secrets, API keys (other than the standard local dev pair `devkey`/`secret` in dev configs), or personal paths committed.
- Tests cover the changed behavior and pass cleanly.
- Docs and ADRs updated if architecture, configuration, or public contracts change.

## Issue Triage & Label Taxonomy

| Category | Labels |
| --- | --- |
| Area | `area:server`, `area:apple`, `area:android`, `area:windows`, `area:linux`, `area:web`, `area:livekit`, `area:protocol`, `area:ci` |
| Type | `type:migration` (plus standard `bug`, `enhancement`, `documentation`) |
| Priority | `prio:p0` (blocker/outage), `prio:p1` (milestone critical), `prio:p2` (nice-to-have / backlog) |

Use the YAML Issue forms under `.github/ISSUE_TEMPLATE/` so bugs, features, and platform tasks capture the required context.

## Native Client SDK Guidelines

Mumbo is **native-first**. Do not replace native UI frameworks with cross-platform WebView wrappers:

- **Apple (`clients/apple/`)**: SwiftUI + LiveKit Swift SDK (`macOS 14+`, `iOS 17+`). Keep UI separated from `VoiceTransport` so unit tests run offline.
- **Android (`clients/android/`)**: Kotlin + Jetpack Compose + LiveKit Android SDK.
- **Windows (`clients/windows/`)**: C# WinUI 3 calling `core/mumbo-core` via clean C-ABI FFI.
- **Linux (`clients/linux/`)**: Rust + GTK4 / libadwaita + LiveKit Rust SDK.
- **Web (`clients/web/`)**: Optional TypeScript + LiveKit JS SDK client.
- **Shared Core (`core/`)**: Pure Rust protocol/tree logic shared by desktop clients; keep platform-specific UI and OS audio backends outside `core/`.

## Developing Against the Forked LiveKit Repository

We maintain a fork at [`HOTXIANG/livekit`](https://github.com/HOTXIANG/livekit) (typically cloned as a sibling directory `/Users/hotxiang/Coding/livekit`, or customized via `LIVEKIT_SRC_DIR`).

### Keeping the Fork in Sync with Upstream

```bash
cd "${LIVEKIT_SRC_DIR:-../livekit}"
git remote -v
# origin   https://github.com/HOTXIANG/livekit.git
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
