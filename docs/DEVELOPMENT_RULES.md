# Development Rules / 开发规范

These rules are **mandatory** for every human contributor and automated coding agent working in `HOTXIANG/mumbo`.

本规范对所有参与 `HOTXIANG/mumbo` 仓库的人类贡献者与自动化 AI Agent **强制生效**。

---

## 1. Mandatory Pre-Read / 开发前必读

- **EN:** Every agent and contributor **MUST** read [`AGENTS.md`](../AGENTS.md) and [`docs/DEVELOPMENT_RULES.md`](DEVELOPMENT_RULES.md) before starting any development, refactoring, bug fix, or documentation task. If an untracked `AGENTS.local.md` exists in the repository root, also read it for local-only development/build machines and environment notes (**never** commit `AGENTS.local.md` or `*.local.md`).
- **ZH:** 所有 Agent 与贡献者在开始任何开发、重构、缺陷修复或文档任务前，**必须**先阅读 [`AGENTS.md`](../AGENTS.md) 与 [`docs/DEVELOPMENT_RULES.md`](DEVELOPMENT_RULES.md)。如果仓库根目录存在未追踪的本地文件 `AGENTS.local.md`，也必须一并阅读其中的本机环境与远程构建/测试机说明（**严禁**提交 `AGENTS.local.md` 或 `*.local.md`）。

## 2. Issue-First / 先提 Issue 再开发

- **EN:** All requirements, features, bug fixes, migrations, and rule/documentation changes **MUST** have a GitHub Issue created **first**—with clear scope, acceptance criteria, and appropriate labels—before writing code or editing docs.
  - Reuse the Issue forms in `.github/ISSUE_TEMPLATE/` where applicable.
  - Do not start implementation without a tracked Issue number.
- **ZH:** 所有需求、新功能、Bug 修复、迁移工作及规范/文档变更，在编写代码或修改文档前**必须先创建 GitHub Issue**，明确范围（scope）、验收标准（acceptance criteria）与标签（labels）。
  - 优先使用 `.github/ISSUE_TEMPLATE/` 中的模板。
  - 无对应 Issue 编号时不得启动实现。

## 3. Branch & PR Only / 仅通过分支与 PR 提交

- **EN:**
  - **NEVER** commit directly to `main`.
  - **NEVER** push directly to `main`.
  - **NEVER** force-push (`--force` / `--force-with-lease`) to `main`.
  - Always branch from the latest `origin/main` (use an isolated git worktree when running parallel tasks).
  - Use Conventional branch names: `feat/...`, `fix/...`, `docs/...`, `chore/...`, `refactor/...`.
  - Follow [Conventional Commits](https://www.conventionalcommits.org/) for commit messages (`<type>(<scope>): <summary>`).
  - Open a Pull Request targeting `main` and link the Issue (`Closes #<id>` or `Part of #<id>`).
- **ZH:**
  - **严禁**直接向 `main` 提交（commit）。
  - **严禁**直接向 `main` 推送（push）。
  - **严禁**向 `main` 强推（force-push）。
  - 必须基于最新 `origin/main` 切出工作分支（并行任务应使用独立 git worktree 隔离）。
  - 分支命名遵循约定前缀：`feat/...`、`fix/...`、`docs/...`、`chore/...`、`refactor/...`。
  - 提交信息遵循 Conventional Commits（`<type>(<scope>): <summary>`）。
  - 所有改动必须通过 Pull Request 提至 `main`，并关联对应 Issue（`Closes #<id>` 或 `Part of #<id>`）。

## 4. No Direct Merge to `main` / 禁止直接合并进主分支

- **EN:**
  - Automated agents **MUST NOT** merge PRs directly into `main` on their own (no `gh pr merge`, no local merge+push to `main`).
  - Every PR **MUST** pass required CI checks and wait for **explicit maintainer/user review and merge approval** before merging.
- **ZH:**
  - 自动化 Agent **严禁**自行将 PR 合并进 `main`（禁止擅自执行 `gh pr merge` 或本地合并后推送至 `main`）。
  - 每个 PR **必须**通过所有必需的 CI 检查，并等待**维护者或用户明确审查与批准合并**后方可合入。

## 5. Contract Sync & Verification / 契约同步与验证

- **EN:**
  - Keep `protocol/openapi.yaml`, `server/`, `core/crates/mumbo-core`, and affected clients synchronized in the same PR whenever API schemas or shared models change.
  - Run the relevant module verification commands listed in [`AGENTS.md`](../AGENTS.md) (`go vet`/`go test -race`/`golangci-lint`, `swift test`, `cargo fmt`/`clippy`/`test`, YAML/shell checks).
  - Record concrete commands and verification results in the PR body using `.github/PULL_REQUEST_TEMPLATE.md`.
  - Never commit generated build artifacts, stray binaries, or real secrets (only the well-known local dev pair `devkey` / `secret` is allowed in dev-only configs).
- **ZH:**
  - 当 API 结构或共享模型变更时，必须在同一 PR 内保持 `protocol/openapi.yaml`、`server/`、`core/crates/mumbo-core` 与相关客户端同步。
  - 运行 [`AGENTS.md`](../AGENTS.md) 中列出的对应模块验证命令（`go vet`/`go test -race`/`golangci-lint`、`swift test`、`cargo fmt`/`clippy`/`test`、YAML/shell 校验）。
  - 使用 `.github/PULL_REQUEST_TEMPLATE.md`，在 PR 描述中贴出具体的验证命令与结果摘要。
  - 禁止提交构建产物、多余二进制文件或真实密钥（仅允许在本地开发配置中使用约定的 `devkey` / `secret`）。

---

## Quick Checklist / 提交前快速自查

- [ ] Read `AGENTS.md`, `docs/DEVELOPMENT_RULES.md`, and local `AGENTS.local.md` (if present) before starting / 开发前已阅读必读规范及本地 `AGENTS.local.md`（如有）
- [ ] GitHub Issue created first with scope, acceptance criteria, and labels / 已先创建 Issue 并明确范围与验收标准
- [ ] Working on a Conventional branch created from `origin/main` / 在基于 `origin/main` 的规范分支上开发
- [ ] PR links the Issue (`Closes #<id>` or `Part of #<id>`) / PR 已关联 Issue
- [ ] Relevant checks executed and evidence pasted into the PR / 已执行相关检查并附上验证结果
- [ ] Waiting for CI + explicit maintainer/user approval before merging to `main` / 等待 CI 通过及维护者/用户明确批准后再合并
