#!/usr/bin/env python3
"""Unit tests for scripts/validate_governance.py."""

from __future__ import annotations

import importlib.util
import sys
import unittest
from pathlib import Path

MODULE_PATH = Path(__file__).resolve().parent / "validate_governance.py"
SPEC = importlib.util.spec_from_file_location("validate_governance", MODULE_PATH)
assert SPEC and SPEC.loader
vg = importlib.util.module_from_spec(SPEC)
sys.modules["validate_governance"] = vg
SPEC.loader.exec_module(vg)


VALID_ISSUE_EN = """## Background & Goal

Add webhook signature verification regression tests so invalid signatures always return HTTP 401.

## Scope & Code Entrypoints

- `server/internal/api/router.go`
- `server/internal/api/router_test.go`

## Non-Goals

- Do not modify `protocol/openapi.yaml` or client SDKs.

## Acceptance Criteria

- [ ] Invalid signature returns HTTP 401 without mutating channel state.
- [ ] Unit tests cover missing and tampered signature headers.

## Verification Commands

```bash
cd server && go test -race ./internal/api/...
```
"""

VALID_ISSUE_ZH = """## 背景与目标

为频道树接口补齐空名称参数校验，避免写入非法频道节点。

## 范围与代码入口

- `server/internal/channel/store.go`
- `server/internal/api/router.go`

## 非目标

- 不修改客户端 UI 或 `protocol/openapi.yaml` 的现有字段。

## 验收标准

- [ ] 空频道名称返回 HTTP 400。

## 验证命令

```bash
cd server && go vet ./... && go test -race ./...
```
"""

VALID_ISSUE_FORM = """### Primary Platform / Component

Go Server

### Background & Goal

Ensure `/healthz` returns JSON with `status: ok`.

### Scope & Exact Code Entrypoints

- `server/internal/api/router.go`

### Explicit Non-Goals

- Do not change LiveKit token minting.

### Acceptance Criteria

- [ ] `/healthz` returns HTTP 200 with JSON body.

### Verification Commands

`cd server && go test ./...`
"""

VALID_PR_BODY = """## Summary

Add regression tests for LiveKit webhook signature verification.

## Linked Issue

- Closes #12
- Part of #7

## Verification & Test Evidence

```text
cd server && go test -race ./internal/api/... -> PASS
```
"""


class TestCheckIssue(unittest.TestCase):
    def test_valid_english_issue(self) -> None:
        res = vg.check_issue(VALID_ISSUE_EN)
        self.assertTrue(res["ok"], res["errors"])

    def test_valid_chinese_issue(self) -> None:
        res = vg.check_issue(VALID_ISSUE_ZH)
        self.assertTrue(res["ok"], res["errors"])

    def test_valid_github_form_h3_issue(self) -> None:
        res = vg.check_issue(VALID_ISSUE_FORM)
        self.assertTrue(res["ok"], res["errors"])

    def test_missing_goal_fails(self) -> None:
        body = VALID_ISSUE_EN.replace(
            "Add webhook signature verification regression tests so invalid signatures always return HTTP 401.",
            "TBD",
        )
        res = vg.check_issue(body)
        self.assertFalse(res["ok"])
        self.assertTrue(any("Background & Goal" in e for e in res["errors"]))

    def test_missing_code_entrypoints_path_fails(self) -> None:
        body = VALID_ISSUE_EN.replace(
            "- `server/internal/api/router.go`\n- `server/internal/api/router_test.go`",
            "- Update the backend router to handle webhooks safely.",
        )
        res = vg.check_issue(body)
        self.assertFalse(res["ok"])
        self.assertTrue(any("concrete repo path" in e for e in res["errors"]))

    def test_missing_non_goals_fails(self) -> None:
        body = VALID_ISSUE_EN.replace(
            "## Non-Goals\n\n- Do not modify `protocol/openapi.yaml` or client SDKs.\n\n",
            "",
        )
        res = vg.check_issue(body)
        self.assertFalse(res["ok"])
        self.assertTrue(any("Non-Goals" in e for e in res["errors"]))

    def test_missing_acceptance_checkbox_fails(self) -> None:
        body = VALID_ISSUE_EN.replace("- [ ] ", "- ")
        res = vg.check_issue(body)
        self.assertFalse(res["ok"])
        self.assertTrue(any("checkbox" in e for e in res["errors"]))

    def test_missing_verification_commands_fails(self) -> None:
        body = VALID_ISSUE_EN.replace(
            "```bash\ncd server && go test -race ./internal/api/...\n```",
            "Run the relevant tests.",
        )
        res = vg.check_issue(body)
        self.assertFalse(res["ok"])
        self.assertTrue(any("Verification Commands" in e for e in res["errors"]))

    def test_opaque_chat_reference_fails(self) -> None:
        body = VALID_ISSUE_EN + "\nImplement this as discussed earlier.\n"
        res = vg.check_issue(body)
        self.assertFalse(res["ok"])
        self.assertTrue(any("opaque chat-only" in e for e in res["errors"]))

    def test_opaque_chinese_chat_reference_fails(self) -> None:
        body = VALID_ISSUE_ZH + "\n细节如刚才所说。\n"
        res = vg.check_issue(body)
        self.assertFalse(res["ok"])
        self.assertTrue(any("opaque chat-only" in e for e in res["errors"]))


class TestCheckPR(unittest.TestCase):
    def test_valid_pr(self) -> None:
        res = vg.check_pr(
            "test(server): add webhook signature regression tests",
            VALID_PR_BODY,
            ["server/internal/api/router_test.go", "docs/DEVELOPMENT_RULES.md"],
        )
        self.assertTrue(res["ok"], res["errors"])
        self.assertEqual(res["issue_numbers"], [7, 12])

    def test_invalid_pr_title_fails(self) -> None:
        res = vg.check_pr("Update router tests", VALID_PR_BODY)
        self.assertFalse(res["ok"])
        self.assertTrue(any("Conventional Commits" in e for e in res["errors"]))

    def test_missing_issue_link_fails(self) -> None:
        body = VALID_PR_BODY.replace("- Closes #12\n- Part of #7", "- None")
        res = vg.check_pr("test(server): add regression tests", body)
        self.assertFalse(res["ok"])
        self.assertTrue(any("link an Issue" in e for e in res["errors"]))

    def test_placeholder_verification_fails(self) -> None:
        body = """## Summary

Fix formatting.

## Linked Issue

- Fixes #19

## Verification & Test Evidence

<!-- Paste commands run and summarized results. -->

```text
# e.g.
# make test-server -> PASS
```
"""
        res = vg.check_pr("fix(server): handle empty channel name", body)
        self.assertFalse(res["ok"])
        self.assertTrue(any("Verification" in e for e in res["errors"]))

    def test_forbidden_files_fail(self) -> None:
        for bad in ("AGENTS.local.md", "notes/dev.local.md", ".DS_Store", ".env", "server/.env.prod"):
            res = vg.check_pr("chore(ci): update config", VALID_PR_BODY, [bad])
            self.assertFalse(res["ok"], f"expected {bad} to fail")
            self.assertTrue(any("Forbidden file" in e for e in res["errors"]), res["errors"])

    def test_env_example_allowed(self) -> None:
        res = vg.check_pr("chore(deploy): add env example", VALID_PR_BODY, [".env.example"])
        self.assertTrue(res["ok"], res["errors"])


class TestOwnershipAndStall(unittest.TestCase):
    def test_is_owner_label(self) -> None:
        for owner in ("HOTXIANG", "kalijerry", "alice-dev"):
            self.assertTrue(vg.is_owner_label(owner), f"expected owner label: {owner}")
        for system in (
            "area:server",
            "status:in-progress",
            "prio:p1",
            "type:migration",
            "cat:audio",
            "diff:small",
            "phase:1",
            "ci:fast",
            "bug",
            "enhancement",
            "documentation",
            "do-not-merge",
            "handoff",
            "ready",
            "",
        ):
            self.assertFalse(vg.is_owner_label(system), f"expected system label: {system}")

    def test_classify_issue_ownership(self) -> None:
        res_unclaimed = vg.classify_issue_ownership(["area:server", "status:ready"], "HOTXIANG")
        self.assertEqual(res_unclaimed["ownership"], "unclaimed")

        res_self = vg.classify_issue_ownership(["area:server", "hotxiang", "status:in-progress"], "HOTXIANG")
        self.assertEqual(res_self["ownership"], "self")
        self.assertEqual(res_self["self_owners"], ["hotxiang"])

        res_other = vg.classify_issue_ownership(["bug", "kalijerry"], "HOTXIANG")
        self.assertEqual(res_other["ownership"], "other")
        self.assertEqual(res_other["other_owners"], ["kalijerry"])

        res_mixed = vg.classify_issue_ownership(["HOTXIANG", "kalijerry"], "HOTXIANG")
        self.assertEqual(res_mixed["ownership"], "other")
        self.assertEqual(res_mixed["other_owners"], ["kalijerry"])

    def test_evaluate_stall_owned_by_other(self) -> None:
        res = vg.evaluate_stall_status(
            {"ownership": "other", "other_owners": ["kalijerry"], "stale_minutes": 30}
        )
        self.assertEqual(res["verdict"], "OWNED_BY_OTHER")
        self.assertFalse(res["can_takeover"])

    def test_evaluate_stall_active_signals(self) -> None:
        base = {
            "ownership": "self",
            "other_owners": [],
            "stale_minutes": 30,
            "active_processes": [],
            "open_prs": [],
            "worktree_dirty_age_minutes": None,
            "latest_commit_age_minutes": None,
            "latest_issue_activity_age_minutes": None,
        }
        cases = [
            {**base, "active_processes": ["1234 go test ./..."]},
            {**base, "worktree_dirty_age_minutes": 5},
            {**base, "latest_commit_age_minutes": 10},
            {**base, "latest_issue_activity_age_minutes": 12},
            {**base, "open_prs": [{"number": 9, "updated_age_minutes": 5, "pending_checks": 0, "merge_state": "BLOCKED"}]},
            {**base, "open_prs": [{"number": 9, "updated_age_minutes": 120, "pending_checks": 2, "merge_state": "BLOCKED"}]},
            {**base, "open_prs": [{"number": 9, "updated_age_minutes": 120, "pending_checks": 0, "merge_state": "CLEAN"}]},
        ]
        for payload in cases:
            res = vg.evaluate_stall_status(payload)
            self.assertEqual(res["verdict"], "ACTIVE", f"expected ACTIVE for {payload}")
            self.assertFalse(res["can_takeover"])

    def test_evaluate_stall_stalled(self) -> None:
        res = vg.evaluate_stall_status(
            {
                "ownership": "self",
                "other_owners": [],
                "stale_minutes": 30,
                "active_processes": [],
                "open_prs": [
                    {
                        "number": 9,
                        "updated_age_minutes": 95,
                        "pending_checks": 0,
                        "merge_state": "DIRTY",
                    }
                ],
                "worktree_dirty_age_minutes": 60,
                "latest_commit_age_minutes": 90,
                "latest_issue_activity_age_minutes": 120,
            }
        )
        self.assertEqual(res["verdict"], "STALLED")
        self.assertTrue(res["can_takeover"])

    def test_evaluate_stall_stale_draft_clean_is_stalled(self) -> None:
        res = vg.evaluate_stall_status(
            {
                "ownership": "self",
                "other_owners": [],
                "stale_minutes": 30,
                "active_processes": [],
                "open_prs": [
                    {
                        "number": 953,
                        "updated_age_minutes": 45,
                        "pending_checks": 0,
                        "merge_state": "CLEAN",
                        "is_draft": True,
                    }
                ],
                "worktree_dirty_age_minutes": 60,
                "latest_commit_age_minutes": 90,
                "latest_issue_activity_age_minutes": 120,
            }
        )
        self.assertEqual(res["verdict"], "STALLED")
        self.assertTrue(res["can_takeover"])

    def test_evaluate_stall_draft_recent_or_pending_is_active(self) -> None:
        base = {
            "ownership": "self",
            "other_owners": [],
            "stale_minutes": 30,
            "active_processes": [],
            "worktree_dirty_age_minutes": 60,
            "latest_commit_age_minutes": 90,
            "latest_issue_activity_age_minutes": 120,
        }
        cases = [
            {
                **base,
                "open_prs": [
                    {
                        "number": 953,
                        "updated_age_minutes": 10,
                        "pending_checks": 0,
                        "merge_state": "CLEAN",
                        "is_draft": True,
                    }
                ],
            },
            {
                **base,
                "open_prs": [
                    {
                        "number": 953,
                        "updated_age_minutes": 95,
                        "pending_checks": 1,
                        "merge_state": "CLEAN",
                        "is_draft": True,
                    }
                ],
            },
        ]
        for payload in cases:
            res = vg.evaluate_stall_status(payload)
            self.assertEqual(res["verdict"], "ACTIVE", f"expected ACTIVE for {payload}")
            self.assertFalse(res["can_takeover"])

    def test_evaluate_stall_nondraft_clean_is_active(self) -> None:
        base = {
            "ownership": "self",
            "other_owners": [],
            "stale_minutes": 30,
            "active_processes": [],
            "worktree_dirty_age_minutes": 60,
            "latest_commit_age_minutes": 90,
            "latest_issue_activity_age_minutes": 120,
        }
        cases = [
            {
                **base,
                "open_prs": [
                    {
                        "number": 954,
                        "updated_age_minutes": 95,
                        "pending_checks": 0,
                        "merge_state": "CLEAN",
                        "is_draft": False,
                    }
                ],
            },
            {
                **base,
                "open_prs": [
                    {
                        "number": 954,
                        "updated_age_minutes": 95,
                        "pending_checks": 0,
                        "merge_state": "CLEAN",
                    }
                ],
            },
        ]
        for payload in cases:
            res = vg.evaluate_stall_status(payload)
            self.assertEqual(res["verdict"], "ACTIVE", f"expected ACTIVE for {payload}")
            self.assertFalse(res["can_takeover"])
            self.assertTrue(any("CLEAN and ready to merge" in r for r in res["reasons"]))


class TestAutoMergeWorkflow(unittest.TestCase):
    def test_auto_merge_workflow_closes_linked_issues_safely(self) -> None:
        workflow_path = (
            Path(__file__).resolve().parent.parent
            / ".github"
            / "workflows"
            / "auto-merge.yml"
        )
        text = workflow_path.read_text(encoding="utf-8")
        self.assertIn("issues: write", text)
        self.assertIn("closed", text)
        self.assertIn("close-linked-issues:", text)
        self.assertIn("github.event.action != 'closed'", text)
        self.assertIn("github.event.pull_request.merged == true", text)
        self.assertIn('gh pr view "$PR_NUMBER"', text)
        self.assertNotIn("github.event.pull_request.body", text)
        self.assertIn("status:in-progress", text)
        self.assertIn("status:needs-spec", text)


if __name__ == "__main__":
    unittest.main()
