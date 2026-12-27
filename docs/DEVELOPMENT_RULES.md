# Development Rules / 统一多 Agent 开发规范

These rules are **mandatory** for every AI coding agent (Codex, Claude Code, Antigravity, Copilot, etc.) and human contributor working in `mumbo-org/mumbo`.

本规范对所有参与 `mumbo-org/mumbo` 的 AI Agent 与人类贡献者**强制生效**，确保任意缺少聊天上下文的 Agent 都能独立接单、隔离开发、通过 CI 校验并自动合入 `main`。

---

## 1. Mandatory Pre-Read / 开发前必读

- **EN:** Before starting any task, **MUST** read:
  1. [`AGENTS.md`](../AGENTS.md)
  2. [`docs/DEVELOPMENT_RULES.md`](DEVELOPMENT_RULES.md) (this file)
  3. [`docs/UI_DESIGN_RULES.md`](UI_DESIGN_RULES.md) — **for any client UI task** (Apple-first design benchmark & cross-platform visual replication)
  4. Untracked `AGENTS.local.md` in the repo root, **if present** (local-only build/test host info — **never** commit `AGENTS.local.md` or `*.local.md`).
- **ZH:** 开始任何开发、修复、重构或文档任务前，**必须**先阅读 [`AGENTS.md`](../AGENTS.md)、[`docs/DEVELOPMENT_RULES.md`](DEVELOPMENT_RULES.md)，以及根目录未追踪的本地文件 `AGENTS.local.md`（若存在；**严禁**提交 `AGENTS.local.md` 或 `*.local.md`）；涉及任何客户端 UI 任务时，**还必须**先阅读 [`docs/UI_DESIGN_RULES.md`](UI_DESIGN_RULES.md)。

## 2. Issue-First & Zero-Context Executability / 先提 Issue 且零上下文可执行

- **EN:** Every requirement, feature, bug fix, migration, or governance/doc change **MUST** have a GitHub Issue created **before** writing code or editing docs. Every Issue MUST be self-contained so a cold-start agent with zero chat history can execute it without guessing:
  1. **Background & Goal** — concrete problem and desired outcome.
  2. **Scope & Exact Code Entrypoints** — explicit directories, files, or symbols to change (e.g., `server/internal/api/router.go`).
  3. **Explicit Non-Goals** — what must NOT be touched.
  4. **Design Constraints & Dependencies** — contract/security constraints and `Depends on #<id>` (or `None`).
  5. **Acceptance Criteria** — verifiable task checkboxes (`- [ ] ...`).
  6. **Verification Commands** — copy-pasteable commands that prove the task is done.
  - **Forbidden:** opaque chat-only references such as `"as discussed earlier"`, `"see chat"`, `"如刚才所说"`, `"上面聊的"`.
  - Automated workflow `.github/workflows/issue-readiness.yml` checks every opened/edited/reopened Issue and labels it `status:ready` (executable) or `status:needs-spec` (missing required sections, with actionable bot feedback).
- **ZH:** 所有需求、功能、Bug 修复、迁移或文档/规范变更，在动代码前**必须先创建 GitHub Issue**，且保证零上下文可执行：
  1. **背景与目标（Background & Goal）** — 清晰说明问题与预期结果。
  2. **范围与代码入口（Scope & Exact Code Entrypoints）** — 明确需要修改的目录、文件或符号。
  3. **非目标与边界（Explicit Non-Goals）** — 明确不能改动的部分。
  4. **约束与依赖（Design Constraints & Dependencies）** — 契约/安全约束及 `Depends on #<id>`（无则写 `None`）。
  5. **验收标准（Acceptance Criteria）** — 可勾选验证项（`- [ ] ...`）。
  6. **验证命令（Verification Commands）** — 可直接执行的命令。
  - **禁止**出现脱离聊天上下文的指代（如 `如刚才所说`、`上面聊的`、`as discussed earlier`、`see chat`）。
  - `.github/workflows/issue-readiness.yml` 会自动检查新开/编辑/重开的 Issue，并打上 `status:ready` 或 `status:needs-spec` 标签。

## 3. Issue Claiming, Owner ID Labels & Stalled-Issue Takeover / 认领、个人 ID 标签与卡死接手检查

- **EN:**
  - List unclaimed ready tasks with `scripts/agent-flow.sh ready [--owner <ID>]`. Issues carrying another contributor's personal ID label are automatically hidden/skipped.
  - **Owner ID label on claim:** Claim with `scripts/agent-flow.sh claim <id> --owner <ID> --agent <name>` (owner ID defaults to `$MUMBO_OWNER_ID`, then `gh api user --jq '.login'`, e.g., `HOTXIANG` for HOTXIANG's agents; other contributors use their own GitHub ID). The script auto-creates the label if missing, applies both `status:in-progress` and `<OWNER_ID>`, removes `status:ready`, posts a claim comment, verifies all `Depends on #<dep>` Issues are closed, and creates an isolated git worktree from `origin/main`.
    - Keep the owner ID label on close for attribution.
    - When unclaiming back to `status:ready` via `scripts/agent-flow.sh unclaim <id> --reason "..."`, the owner ID label is removed so others can claim it (pass `--keep-owner` or `--blocked` to retain it).
  - **Never claim or take over others' Issues:** Any non-system label (not `area:*`, `prio:*`, `type:*`, `status:*`, `cat:*`, `diff:*`, `phase:*`, `ci:*`, `bug`, `enhancement`, `documentation`, `duplicate`, `good first issue`, `help wanted`, `invalid`, `question`, `wontfix`, `accessibility`, `do-not-merge`, `handoff`, `ready`) is treated as a personal owner ID. Never claim, modify, or take over an Issue carrying someone else's ID label (even with `--takeover` or `--force-takeover`).
  - **Inspect stalled self-owned Issues before takeover:** If an Issue carries **your own** ID label (e.g., `HOTXIANG`) and appears idle or stuck, **MUST** run `scripts/agent-flow.sh inspect <id> --owner <ID>` first to check:
    1. GitHub Issue comment/update recency.
    2. Open PRs referencing `#<id>` (updated age, `mergeStateStatus`, pending/running checks).
    3. Remote branches on `origin` matching `issue-<id>` and commit age.
    4. Local git worktrees matching `issue-<id>`, latest commit age, and dirty file mtime.
    5. Live local processes referencing those worktrees.
    - If verdict is `ACTIVE`, **do NOT interrupt** the task.
    - Only if verdict is `STALLED` (no live process, active PR check, or recent activity within `--stale-minutes`, default `30`), take over with `scripts/agent-flow.sh claim <id> --owner <ID> --takeover --reason "<findings>"` (reusing any existing worktree or remote branch).
  - **NEVER** commit, push, or force-push directly to `main`.
  - Use Conventional branch names (`feat/issue-<id>-<slug>`, `fix/issue-<id>-<slug>`, `docs/...`, `chore/...`, `refactor/...`) and Conventional Commits (`<type>(<scope>): <summary>`).
- **ZH:**
  - 使用 `scripts/agent-flow.sh ready [--owner <ID>]` 查看可接单任务；带他人个人 ID 标签的 Issue 会自动跳过。
  - **接单必打个人 ID 标签**：使用 `scripts/agent-flow.sh claim <id> --owner <ID> --agent <name>` 认领（`--owner` 默认取 `$MUMBO_OWNER_ID`，再回退 `gh api user --jq '.login'`，如 `HOTXIANG`；其他人的 Agent 使用各自的 GitHub ID）。若标签不存在会自动创建，同时打上 `status:in-progress` 与 `<OWNER_ID>`、移除 `status:ready`、评论认领，并从 `origin/main` 创建独立 worktree。
    - Issue 关闭后保留个人 ID 标签用于归属记录。
    - 释放回 `status:ready` 时（`scripts/agent-flow.sh unclaim <id> --reason "..."`），默认移除个人 ID 标签以便他人接单（标记 `--blocked` 或传 `--keep-owner` 时保留）。
  - **严禁重复接单他人 Issue**：除通用分类标签（`area:*`、`prio:*`、`type:*`、`status:*`、`cat:*`、`diff:*`、`phase:*`、`ci:*`、`bug`、`enhancement`、`documentation`、`duplicate`、`good first issue`、`help wanted`、`invalid`、`question`、`wontfix`、`accessibility`、`do-not-merge`、`handoff`、`ready`）外，其余标签均视为贡献者个人 ID。凡带有他人 ID 标签的 Issue 一律跳过，**严禁认领或接手**（即使传 `--takeover` 也会被拒绝）。
  - **自己名下疑似卡住的 Issue 先检查再接手**：如果某个 Issue 带有**自己**的 ID 标签（如 `HOTXIANG`）但看似没有进展或卡住了，**必须先执行** `scripts/agent-flow.sh inspect <id> --owner <ID>` 检查：
    1. Issue 最近评论/更新时间；
    2. 关联 PR 的更新时间、合并状态与进行中的 CI；
    3. 远端 `issue-<id>` 分支与最新提交时间；
    4. 本地对应 worktree 的最新提交时间与未提交文件修改时间；
    5. 引用该 worktree 的存活本地进程。
    - 判定为 `ACTIVE` 时**不得打断**正在进行的工作。
    - 仅在判定为 `STALLED`（默认 30 分钟内无存活进程、无运行中检查、无新提交/改动/评论）确认完全卡死后，才可执行 `scripts/agent-flow.sh claim <id> --owner <ID> --takeover --reason "<检查结论>"` 接手，并优先复用已有 worktree 或远端分支。
  - **严禁**向 `main` 直接 commit、push 或 force-push。
  - 分支名遵循 `feat/issue-<id>-<slug>` / `fix/...` / `docs/...` / `chore/...` / `refactor/...`，提交信息遵循 Conventional Commits。

## 4. PR Submission & CI-Gated Auto-Merge / 提交 PR 与 CI 门禁自动合入

- **EN:**
  - Open a PR targeting `main` using `scripts/agent-flow.sh pr-submit --issue <id> --title "<type>(<scope>): <summary>" --body-file <pr.md>`.
  - Every PR MUST satisfy `.github/workflows/ci-gate.yml` (`pr-governance` + all affected module CIs):
    1. Conventional Commit PR title.
    2. Valid Issue link (`Closes #<id>`, `Fixes #<id>`, `Resolves #<id>`, or `Part of #<id>`) pointing to a real GitHub Issue (not a PR).
    3. Substantive `## Verification` / `## Verification & Test Evidence` section with real commands and results (no placeholder comments only).
    4. Zero forbidden files in diff (`AGENTS.local.md`, `*.local.md`, `.DS_Store`, `.env` except `.env.example`/`.env.sample`).
  - **Auto-merge policy:** Same-repo, non-draft PRs automatically have squash auto-merge enabled by `.github/workflows/auto-merge.yml` (and by `scripts/agent-flow.sh pr-submit`). Once **both** `Repo Hygiene & YAML Validation` and `CI Gate` pass, GitHub automatically squash-merges the PR into `main`, deletes the remote branch, and closes the linked Issue.
  - **Opt-out:** Add the `do-not-merge` or `status:blocked` label (or pass `--no-automerge` / open as draft) when human review or staged rollout is intentionally required before merging.
  - After merge, remove your temporary worktree with `scripts/agent-flow.sh cleanup <pr> <worktree-path>`.
- **ZH:**
  - 使用 `scripts/agent-flow.sh pr-submit --issue <id> --title "<type>(<scope>): <summary>" --body-file <pr.md>` 提交 PR。
  - 每个 PR 必须通过 `ci-gate.yml`（`pr-governance` + 受影响模块 CI）：Conventional Commit 标题、关联真实 Issue（`Closes #<id>` 等）、真实非占位的验证证据，且 diff 不包含 `AGENTS.local.md`、`*.local.md`、`.DS_Store`、非示例 `.env`。
  - **自动合入策略**：同仓非 draft PR（未标记 `do-not-merge` / `status:blocked`）会自动开启 squash auto-merge。当 `Repo Hygiene & YAML Validation` 与 `CI Gate` 全部通过后，由 GitHub 自动 squash 合入 `main`、删除远端分支并关闭关联 Issue。
  - **暂停自动合入**：如需人工审阅或暂缓合并，请打 `do-not-merge` 或 `status:blocked` 标签（或使用 draft PR / `--no-automerge`）。
  - 合入后执行 `scripts/agent-flow.sh cleanup <pr> <worktree-path>` 清理本地临时 worktree。

## 5. Contract Sync, Verification & Security / 契约同步、验证与安全

- **EN:**
  - Keep `protocol/openapi.yaml`, `protocol/mcp.yaml`, `server/`, `core/crates/mumbo-core`, and affected clients synchronized in the same PR when shared APIs or MCP schemas change.
  - Run relevant module verification commands from [`AGENTS.md`](../AGENTS.md) before opening the PR.
  - Never commit build artifacts, stray binaries, real credentials, tokens, or `AGENTS.local.md` (only the local dev pair `devkey` / `secret` may appear in dev-only configs).
- **ZH:**
  - API 或 MCP 契约变更时，在同一 PR 内同步 `protocol/openapi.yaml`、`protocol/mcp.yaml`、`server/`、`core/crates/mumbo-core` 与相关客户端。
  - 提 PR 前按 [`AGENTS.md`](../AGENTS.md) 运行对应模块验证命令。
  - 禁止提交构建产物、二进制文件、真实密钥或 `AGENTS.local.md`（仅允许在 dev 配置中使用 `devkey` / `secret`）。

## 6. Apple-First UI Design & Cross-Platform Replication / Apple 基准 UI 设计与跨端复刻规范

- **EN:**
  - Full specification: [`docs/UI_DESIGN_RULES.md`](UI_DESIGN_RULES.md).
  - **Apple (`clients/apple/`) is the single UI/UX design benchmark** for all end-user clients. Every new or updated UI feature follows the mandatory 3-stage workflow:
    1. **Design & Build on Apple First:** Implement on `clients/apple/` (iOS 17+ / macOS 14+) following Apple HIG, aesthetics (SwiftUI + Liquid Glass / translucency, typography, spacing, motion), and ergonomics.
    2. **Archive Reference:** Capture clean, synthetic-data Light/Dark screenshots and record layout metrics, design tokens, and interaction/state logic under `docs/ui-reference/`. Canonical macOS Liquid Glass reference screenshots **MUST** be captured from the real `MumboApp` executable's production scenes (`WindowGroup("Mumbo")` / `MumboWorkspaceView`, `Settings { PreferencesView }`, `Window("Audio Plugin Mixer")`, real `.sheet`/`.popover`/`QLPreviewPanel`) seeded with 100% synthetic data (`MockVoiceTransport` + in-memory `MumboSessionStore`) in a focused active-key window (`NSApp.isActive && window.isKeyWindow`) via WindowServer composition (`screencapture -x -o -l <windowID>` or `SCScreenshotManager`), with provenance recorded in `docs/ui-reference/<slug>/README.md` (macOS version, active/key assertion status, capture method, exact real-app scene name, and reproducible command `scripts/capture-macos-ui-reference.sh --scenario <id>`). Dummy showcase apps, hand-assembled fake `VStack`/`HStack` chrome/sidebars/toolbars, detached `.borderless` `NSWindow` subviews, and silent offscreen `cacheDisplay`/`ImageRenderer` fallbacks are forbidden — only narrow `*-unfocused-*` comparison shots and explicit `*-component-matrix-*` sheets embedding unmodified production components (never replacing full-window baselines) are permitted — see [`docs/UI_DESIGN_RULES.md`](UI_DESIGN_RULES.md).
    3. **Faithfully Replicate on Other Native Platforms:** Replicate Apple's visual effect, proportions, surface layering, semantic colors, and interaction logic on Android (Jetpack Compose), Windows (WinUI 3), Linux (GTK4/libadwaita), and optional Web (TypeScript) while preserving each platform's native UI SDK (`ADR-0002` — no Electron/Flutter/React Native/WebView). Only minimal OS-level chrome exceptions (window controls, system tray, ongoing notification, permission dialogs, shortcut modifiers) are allowed.
- **ZH:**
  - 完整规范见 [`docs/UI_DESIGN_RULES.md`](UI_DESIGN_RULES.md)。
  - **Apple 平台（`clients/apple/`）是所有终端用户客户端的唯一 UI/UX 基准**，所有新增或改版 UI 必须遵循三阶段强制流程：
    1. **先做 Apple 平台**：在 `clients/apple/`（iOS 17+ / macOS 14+）按 Apple HIG、美学（SwiftUI + Liquid Glass / 半透明层次、排版、间距、动效）与人机工效完成设计与实现。
    2. **归档视觉与逻辑参考**：在 `docs/ui-reference/` 下保存浅/深色脱敏截图（仅合成数据）并记录布局尺寸、设计令牌与交互/状态逻辑。规范级 macOS 液态玻璃参考截图**必须**来自真实 `MumboApp` 可执行文件的生产场景（`WindowGroup("Mumbo")` / `MumboWorkspaceView`、`Settings { PreferencesView }`、`Window("Audio Plugin Mixer")`、真实 `.sheet`/`.popover`/`QLPreviewPanel`），注入 100% 合成数据（`MockVoiceTransport` + 内存版 `MumboSessionStore`），在前台激活且获得焦点的窗口（`NSApp.isActive && window.isKeyWindow`）经 WindowServer 合成采集（`screencapture -x -o -l <windowID>` 或 `SCScreenshotManager`），并在 `docs/ui-reference/<slug>/README.md` 中完整记录采集溯源（macOS 版本、前台/焦点断言状态、采集方式、精确真实应用场景名及可复现命令 `scripts/capture-macos-ui-reference.sh --scenario <id>`）。严禁使用假展示 App、手工拼装的假 `VStack`/`HStack` 壳层/侧边栏/工具栏、脱离主应用的 `.borderless` `NSWindow` 子视图及静默回退至离屏 `cacheDisplay`/`ImageRenderer`（仅允许显式标记 `*-unfocused-*` 的失焦对比图，以及嵌入未经修改生产组件且绝不替代全窗口基线的 `*-component-matrix-*` 微状态对比图）——详见 [`docs/UI_DESIGN_RULES.md`](UI_DESIGN_RULES.md)。
    3. **其他平台忠实复刻**：在保持各自原生 UI SDK 栈的前提下（遵循 `ADR-0002`，禁止 Electron/Flutter/React Native/WebView），于 Android（Jetpack Compose）、Windows（WinUI 3）、Linux（GTK4/libadwaita）及可选 Web 上模仿并复刻 Apple 的视觉效果、比例、材质层次、语义色与交互逻辑；仅允许系统窗口控制、托盘、持续通知、权限弹窗、修饰键等最小 OS 壳层例外。

---

## End-to-End Quickstart / 端到端标准命令

```bash
# 1. Create a zero-context executable Issue (validated locally first)
scripts/agent-flow.sh issue-create \
  --title "feat(server): add channel name validation" \
  --area server --type enhancement --prio p1 \
  --body-file /tmp/issue.md

# 2. List ready, unclaimed Issues (skips Issues carrying others' ID labels)
scripts/agent-flow.sh ready --owner HOTXIANG

# 3. Claim Issue (adds `HOTXIANG` + `status:in-progress`) & create isolated worktree
scripts/agent-flow.sh claim 42 --owner HOTXIANG --agent codex --type feat

# 3b. If a self-owned Issue appears stuck, inspect first; only take over if STALLED
scripts/agent-flow.sh inspect 42 --owner HOTXIANG
scripts/agent-flow.sh claim 42 --owner HOTXIANG --takeover --reason "No live process, PR, or commit in >30m"

# 4. Work & verify inside the printed WORKTREE path, then commit
# ... edit files, run module tests, git add/commit ...

# 5. Validate, push, create PR, and enable CI-gated squash auto-merge
scripts/agent-flow.sh pr-submit \
  --issue 42 \
  --title "feat(server): add channel name validation" \
  --body-file /tmp/pr.md

# 6. After GitHub auto-merges the PR, clean up your worktree
scripts/agent-flow.sh cleanup 43 /path/to/worktree
```

## Quick Checklist / 提交前自查

- [ ] Read `AGENTS.md`, `docs/DEVELOPMENT_RULES.md`, and local `AGENTS.local.md` (if present).
- [ ] Issue created first with Goal, Code Entrypoints, Non-Goals, Acceptance Criteria checkboxes, and Verification Commands (`status:ready`).
- [ ] Claimed via `scripts/agent-flow.sh claim` with personal owner ID label (e.g. `HOTXIANG`), skipping Issues with others' ID labels.
- [ ] For any stalled self-owned Issue, ran `scripts/agent-flow.sh inspect <id>` first and took over only when confirmed `STALLED`.
- [ ] PR title is Conventional Commit, links `Closes #<id>`, and includes real verification output.
- [ ] No forbidden files (`AGENTS.local.md`, `*.local.md`, `.DS_Store`, `.env`) or secrets committed.
- [ ] For UI changes, followed `docs/UI_DESIGN_RULES.md` (Apple-first design/implementation -> `docs/ui-reference/` screenshots from real `MumboApp` production scenes [`WindowGroup("Mumbo")` / `MumboWorkspaceView`, `Settings { PreferencesView }`, `Window("Audio Plugin Mixer")`, real `.sheet`/`.popover`/`QLPreviewPanel`, synthetic `MockVoiceTransport` + in-memory `MumboSessionStore`] in a focused active-key macOS WindowServer capture [`NSApp.isActive && window.isKeyWindow`, `screencapture -x -o -l <windowID>` or `SCScreenshotManager`], no dummy showcase apps / fake `VStack`-`HStack` chrome / detached `.borderless` subviews / silent offscreen fallbacks except `*-unfocused-*` or unmodified-component `*-component-matrix-*` sheets, with scene name + `scripts/capture-macos-ui-reference.sh --scenario <id>` recorded in `docs/ui-reference/<slug>/README.md` -> faithful native-SDK replication on other platforms).
- [ ] Auto-merge left enabled (unless `do-not-merge` / `status:blocked` is intentionally required).
