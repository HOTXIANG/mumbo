# GitHub Copilot Instructions — mumbo-org/mumbo

Read [`AGENTS.md`](../AGENTS.md), [`docs/DEVELOPMENT_RULES.md`](../docs/DEVELOPMENT_RULES.md), and (for client UI tasks) [`docs/UI_DESIGN_RULES.md`](../docs/UI_DESIGN_RULES.md) before starting any task. If an untracked `AGENTS.local.md` exists in the repo root, read it for local-only environment notes (**never commit it**).

## Mandatory Workflow

1. **Issue-First & Zero-Context Executable:** Every task requires a self-contained GitHub Issue first (Background & Goal, Scope & exact Code Entrypoints, explicit Non-Goals, Acceptance Criteria checkboxes, copy-pasteable Verification Commands). No chat-only references.
2. **Claim, Owner ID & Isolate:** Use `scripts/agent-flow.sh ready --owner <ID>` and `scripts/agent-flow.sh claim <id> --owner <ID> --agent copilot` (adds `status:in-progress` + personal ID label such as `HOTXIANG`). Skip any Issue with another contributor's ID label. For stalled self-owned Issues, run `scripts/agent-flow.sh inspect <id>` first and use `--takeover --reason "..."` only when confirmed `STALLED`. Never commit, push, or force-push directly to `main`.
3. **Verify & Sync Contracts:** Run relevant module checks listed in `AGENTS.md` (`make test-server`, `make test-apple`, `make test-core`, `make test-governance`, YAML validation). Keep `protocol/openapi.yaml`, `protocol/mcp.yaml`, `server/`, `core/`, and clients aligned.
4. **PR Governance & CI-Gated Auto-Merge:** Use Conventional Commit PR titles, link `Closes #<id>` / `Part of #<id>`, and paste real verification output. Non-draft same-repo PRs automatically squash-merge once `Repo Hygiene & YAML Validation` and `CI Gate` pass unless labeled `do-not-merge` or `status:blocked`.
5. **No Secrets / No Stray Artifacts:** Never commit `AGENTS.local.md`, `*.local.md`, `.DS_Store`, `.env`, credentials, or build outputs.
6. **Apple-First UI Design & Replication:** Follow [`docs/UI_DESIGN_RULES.md`](../docs/UI_DESIGN_RULES.md) — design/build UI on `clients/apple/` first per Apple HIG, aesthetics, and ergonomics; record Light/Dark screenshots and layout/interaction specs under `docs/ui-reference/`; then faithfully replicate Apple's visual look and interaction logic on Android, Windows, Linux, and Web using each platform's native UI SDK.
