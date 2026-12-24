# Development Rules / 统一多 Agent 开发规范

These rules are **mandatory** for every AI coding agent (Codex, Claude Code, Antigravity, Copilot, etc.) and human contributor working in `HOTXIANG/mumbo`.

本规范对所有参与 `HOTXIANG/mumbo` 的 AI Agent 与人类贡献者**强制生效**，确保任意缺少聊天上下文的 Agent 都能独立接单、隔离开发、通过 CI 校验并自动合入 `main`。

---

## 1. Mandatory Pre-Read / 开发前必读

- **EN:** Before starting any task, **MUST** read:
  1. [`AGENTS.md`](../AGENTS.md)
  2. [`docs/DEVELOPMENT_RULES.md`](DEVELOPMENT_RULES.md) (this file)
  3. Untracked `AGENTS.local.md` in the repo root, **if present** (local-only build/test host info — **never** commit `AGENTS.local.md` or `*.local.md`).
- **ZH:** 开始任何开发、修复、重构或文档任务前，**必须**先阅读 [`AGENTS.md`](../AGENTS.md)、[`docs/DEVELOPMENT_RULES.md`](DEVELOPMENT_RULES.md)，以及根目录未追踪的本地文件 `AGENTS.local.md`（若存在；**严禁**提交 `AGENTS.local.md` 或 `*.local.md`）。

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

## 3. Issue Claiming & Worktree Isolation / 认领防冲突与 Worktree 隔离

- **EN:**
  - List unclaimed ready tasks with `scripts/agent-flow.sh ready`.
  - Claim with `scripts/agent-flow.sh claim <id> --agent <name>` (verifies Issue is `OPEN`, not `status:in-progress`/`status:blocked`, has no open PR referencing `#<id>`, and all `Depends on #<dep>` Issues are closed; adds `status:in-progress`, removes `status:ready`, posts a claim comment, and creates an isolated git worktree from `origin/main`).
  - **NEVER** commit, push, or force-push directly to `main`.
  - Use Conventional branch names (`feat/issue-<id>-<slug>`, `fix/issue-<id>-<slug>`, `docs/...`, `chore/...`, `refactor/...`) and Conventional Commits (`<type>(<scope>): <summary>`).
  - If you cannot finish or hit a blocker, hand off cleanly with `scripts/agent-flow.sh unclaim <id> --reason "..." [--blocked]`.
- **ZH:**
  - 使用 `scripts/agent-flow.sh ready` 查看可接单的 `status:ready` Issue。
  - 使用 `scripts/agent-flow.sh claim <id> --agent <name>` 认领（校验无冲突 PR、前置依赖已关闭，自动打 `status:in-progress`、评论认领并基于 `origin/main` 创建独立 git worktree）。
  - **严禁**向 `main` 直接 commit、push 或 force-push。
  - 分支名遵循 `feat/issue-<id>-<slug>` / `fix/...` / `docs/...` / `chore/...` / `refactor/...`，提交信息遵循 Conventional Commits。
  - 遇到阻塞或无法继续时，使用 `scripts/agent-flow.sh unclaim <id> --reason "..." [--blocked]` 释放认领并写明交接原因。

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

---

## End-to-End Quickstart / 端到端标准命令

```bash
# 1. Create a zero-context executable Issue (validated locally first)
scripts/agent-flow.sh issue-create \
  --title "feat(server): add channel name validation" \
  --area server --type enhancement --prio p1 \
  --body-file /tmp/issue.md

# 2. List ready, unclaimed Issues
scripts/agent-flow.sh ready

# 3. Claim Issue & create isolated worktree from origin/main
scripts/agent-flow.sh claim 42 --agent codex --type feat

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
- [ ] Claimed via `scripts/agent-flow.sh claim` in an isolated worktree branched from `origin/main`.
- [ ] PR title is Conventional Commit, links `Closes #<id>`, and includes real verification output.
- [ ] No forbidden files (`AGENTS.local.md`, `*.local.md`, `.DS_Store`, `.env`) or secrets committed.
- [ ] Auto-merge left enabled (unless `do-not-merge` / `status:blocked` is intentionally required).
