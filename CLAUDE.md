# CLAUDE.md

Claude Code entrypoint for `mumbo-org/mumbo`.

Before making any change, read:
1. [`AGENTS.md`](AGENTS.md) — module layout, verification commands, native-first & MCP rules.
2. [`docs/DEVELOPMENT_RULES.md`](docs/DEVELOPMENT_RULES.md) — mandatory multi-agent workflow.
3. [`docs/UI_DESIGN_RULES.md`](docs/UI_DESIGN_RULES.md) — mandatory for client UI tasks (Apple-first design & cross-platform visual replication).
4. `AGENTS.local.md` (if present, untracked local-only build host notes — **never commit**).

## Mandatory 5-Step Workflow

1. **Issue-First (Zero-Context Executable):** Create a self-contained Issue (`scripts/agent-flow.sh issue-create ...`) with Background & Goal, Scope & Code Entrypoints, Non-Goals, Acceptance Criteria (`- [ ]`), and Verification Commands before editing code or docs.
2. **Claim, Owner ID & Isolate:** Check `scripts/agent-flow.sh ready --owner <ID>` and claim with `scripts/agent-flow.sh claim <id> --owner <ID> --agent claude` (adds `status:in-progress` + personal ID label such as `HOTXIANG`). Skip any Issue carrying another contributor's ID label. For stalled self-owned Issues, run `scripts/agent-flow.sh inspect <id>` first and take over with `--takeover --reason "..."` only when confirmed `STALLED`. Work only inside the created git worktree branched from `origin/main`. Never commit/push/force-push to `main`.
3. **Implement & Verify:** Keep contracts synced (`protocol/`, `server/`, `core/`, clients), follow [`docs/UI_DESIGN_RULES.md`](docs/UI_DESIGN_RULES.md) for any UI change (Apple first -> `docs/ui-reference/` screenshots & layout/logic spec -> faithful native-SDK replication on Android/Windows/Linux/Web), and run module checks from `AGENTS.md` (plus `make test-governance` when touching `scripts/` or `.github/`).
4. **Submit PR (CI-Gated Auto-Merge):** Run `scripts/agent-flow.sh pr-submit --issue <id> --title "<type>(<scope>): <summary>" --body-file <pr.md>`. Same-repo non-draft PRs auto-merge (squash) once `Repo Hygiene & YAML Validation` and `CI Gate` pass (opt out only with `do-not-merge` / `status:blocked`).
5. **Cleanup:** After merge, run `scripts/agent-flow.sh cleanup <pr> <worktree-path>`.
