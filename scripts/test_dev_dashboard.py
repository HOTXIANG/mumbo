"""Offline unit tests for tools/dev-dashboard."""

from __future__ import annotations

import json
from pathlib import Path
import sys
import tempfile
import threading
import unittest
from urllib.error import HTTPError
from urllib.request import urlopen

REPO_ROOT = Path(__file__).resolve().parents[1]
DASHBOARD_DIR = REPO_ROOT / "tools" / "dev-dashboard"
if str(DASHBOARD_DIR) not in sys.path:
    sys.path.insert(0, str(DASHBOARD_DIR))

from collectors import agents, diagnostics, github_data, report  # noqa: E402
import server as dashboard_server  # noqa: E402


class TestGitHubData(unittest.TestCase):
    def test_extract_issue_refs_and_depends(self) -> None:
        self.assertEqual(github_data.extract_issue_refs("feat/issue-44-admin-panel"), [44])
        self.assertEqual(github_data.extract_issue_refs("feat/43-ban-allowlist"), [43])
        self.assertEqual(github_data.extract_issue_refs("feat/issue-2-3-apple-mvp"), [2, 3])
        self.assertEqual(github_data.extract_issue_refs("Closes #1 and #82"), [1, 82])
        self.assertEqual(
            github_data.extract_depends_on("Depends on #66\nAlso depends on #67."),
            [66, 67],
        )

    def test_classify_labels_mumbo_conventions(self) -> None:
        cls = github_data.classify_labels(
            labels=[
                {"name": "area:server"},
                {"name": "area:protocol"},
                {"name": "prio:P1"},
                {"name": "status:in-progress"},
                {"name": "HOTXIANG"},
                {"name": "kalijerry"},
            ],
            assignees=[],
            me_lower="hotxiang",
            repo_dir=str(REPO_ROOT),
        )
        self.assertTrue(cls["claimed_by_me"])
        self.assertEqual(cls["other_owners"], ["kalijerry"])
        self.assertEqual(cls["priority"], "prio:p1")
        self.assertEqual(cls["areas"], ["area:protocol", "area:server"])
        self.assertTrue(cls["is_in_progress"])

    def test_assemble_snapshot_dag_milestones_modules_epics(self) -> None:
        raw_issues = [
            {
                "number": 1,
                "title": "feat(server): bootstrap control plane",
                "state": "CLOSED",
                "body": "",
                "labels": [{"name": "area:server"}, {"name": "prio:p0"}],
                "assignees": [],
                "milestone": {"title": "M1: Control Plane & LiveKit MVP"},
                "updatedAt": "2026-12-24T10:00:00Z",
                "createdAt": "2026-12-24T08:00:00Z",
                "closedAt": "2026-12-24T10:00:00Z",
                "url": "https://github.com/HOTXIANG/mumbo/issues/1",
            },
            {
                "number": 66,
                "title": "chore(livekit): pin v1.14.1",
                "state": "OPEN",
                "body": "Depends on: None",
                "labels": [
                    {"name": "area:livekit"},
                    {"name": "prio:p0"},
                    {"name": "status:in-progress"},
                    {"name": "HOTXIANG"},
                ],
                "assignees": [],
                "milestone": {"title": "M1: Control Plane & LiveKit MVP"},
                "updatedAt": "2026-12-24T15:00:00Z",
                "createdAt": "2026-12-24T14:00:00Z",
                "url": "https://github.com/HOTXIANG/mumbo/issues/66",
            },
            {
                "number": 67,
                "title": "feat(server): fine-grained grants",
                "state": "OPEN",
                "body": "Depends on #66",
                "labels": [{"name": "area:server"}, {"name": "prio:p1"}, {"name": "status:ready"}],
                "assignees": [],
                "milestone": None,
                "updatedAt": "2026-12-24T15:10:00Z",
                "createdAt": "2026-12-24T14:10:00Z",
                "url": "https://github.com/HOTXIANG/mumbo/issues/67",
            },
            {
                "number": 80,
                "title": "ci: manual rolling preview",
                "state": "OPEN",
                "body": "",
                "labels": [{"name": "area:ci"}, {"name": "status:needs-spec"}],
                "assignees": [],
                "milestone": None,
                "updatedAt": "2026-12-24T15:20:00Z",
                "createdAt": "2026-12-24T15:20:00Z",
                "url": "https://github.com/HOTXIANG/mumbo/issues/80",
            },
            {
                "number": 78,
                "title": "feat(livekit): LiveKit v1.14 roadmap & dependency index",
                "state": "OPEN",
                "body": (
                    "| # | Item |\n"
                    "| --- | --- |\n"
                    "| #1 | Server bootstrap |\n"
                    "| #66 | Pin LiveKit |\n"
                    "| #67 | Grants |\n"
                    "- [ ] #80 manual rolling preview\n"
                ),
                "labels": [{"name": "area:livekit"}, {"name": "prio:p0"}, {"name": "status:ready"}],
                "assignees": [],
                "milestone": None,
                "updatedAt": "2026-12-24T15:30:00Z",
                "createdAt": "2026-12-24T15:00:00Z",
                "url": "https://github.com/HOTXIANG/mumbo/issues/78",
            },
        ]
        raw_open_prs = [
            {
                "number": 70,
                "title": "feat(server): enforce ban list",
                "author": {"login": "HOTXIANG"},
                "headRefName": "feat/issue-67-grants",
                "labels": [{"name": "do-not-merge"}],
                "isDraft": False,
                "autoMergeRequest": None,
                "mergeStateStatus": "CLEAN",
                "updatedAt": "2026-12-24T15:40:00Z",
                "url": "https://github.com/HOTXIANG/mumbo/pull/70",
                "statusCheckRollup": [
                    {
                        "__typename": "CheckRun",
                        "name": "PR Governance",
                        "status": "COMPLETED",
                        "conclusion": "FAILURE",
                        "startedAt": "2026-12-24T15:35:00Z",
                        "completedAt": "2026-12-24T15:36:00Z",
                        "detailsUrl": "https://example.com/run/1",
                    },
                    {
                        "__typename": "CheckRun",
                        "name": "CI Gate",
                        "status": "COMPLETED",
                        "conclusion": "FAILURE",
                        "startedAt": "2026-12-24T15:36:00Z",
                        "completedAt": "2026-12-24T15:37:00Z",
                        "detailsUrl": "https://example.com/run/2",
                    },
                ],
            }
        ]
        roadmap = github_data.parse_roadmap(str(REPO_ROOT))
        snap = github_data.assemble_github_snapshot(
            raw_issues=raw_issues,
            raw_open_prs=raw_open_prs,
            raw_merged_prs=[],
            raw_milestones=[],
            raw_gh_runs=[],
            roadmap_sections=roadmap,
            me="HOTXIANG",
            repo_slug="HOTXIANG/mumbo",
            repo_dir=str(REPO_ROOT),
            now_ts=1798127000.0,
        )
        self.assertEqual(len(snap["modules"]), 9)
        self.assertGreaterEqual(len(snap["milestones"]), 6)
        m1 = next(m for m in snap["milestones"] if m["key"] == "M1")
        self.assertEqual(m1["closed_issues"], 1)
        self.assertEqual(m1["open_issues"], 1)
        self.assertEqual(m1["percent"], 50)

        self.assertEqual(len(snap["epics"]), 1)
        epic78 = snap["epics"][0]
        self.assertEqual(epic78["number"], 78)
        self.assertEqual(epic78["total"], 4)
        self.assertEqual(epic78["done"], 1)

        iss67 = snap["issues_by_num"][67]
        self.assertEqual(iss67["open_blockers"], [66])
        self.assertEqual(iss67["backlog_bucket"], "waiting_dep")
        self.assertEqual(snap["issues_by_num"][66]["blocks"], [67])

        self.assertEqual(snap["remaining"]["needs_spec"], 1)
        pr70 = snap["mine"]["open_prs"][0]
        self.assertTrue(pr70["do_not_merge"])
        self.assertTrue(pr70["ci"]["governance_failed"])
        self.assertEqual(pr70["ci"]["ci_gate_state"], "failure")


class TestAgentsAndDiagnostics(unittest.TestCase):
    def test_multi_toolchain_stage_classification(self) -> None:
        self.assertEqual(agents.classify_stage("go test -race ./..."), "test")
        self.assertEqual(agents.classify_stage("swift build --product MumboAppleMCP"), "compile")
        self.assertEqual(agents.classify_stage("cargo clippy -- -D warnings"), "compile")
        self.assertEqual(agents.classify_stage("node --test clients/web/test/mcp.test.ts"), "test")
        self.assertEqual(agents.classify_stage("scripts/agent-flow.sh pr-submit --issue 85"), "pr_ci_merge")
        self.assertEqual(agents.classify_stage("waiting for a message"), "waiting")

    def test_filter_conversations_for_repo(self) -> None:
        convs = [
            {
                "id": "11111111-1111-1111-1111-111111111111",
                "metadata": {"projectId": "proj-mumbo"},
                "annotations": {"title": "Mumbo Server MVP"},
                "state": {"summary": ""},
            },
            {
                "id": "22222222-2222-2222-2222-222222222222",
                "metadata": {"projectId": "proj-mumbo"},
                "annotations": {"title": "Follow-up UI work"},
                "state": {"summary": ""},
            },
            {
                "id": "33333333-3333-3333-3333-333333333333",
                "metadata": {"projectId": "proj-mw"},
                "annotations": {"title": "mw-game armor mechanics"},
                "state": {"summary": ""},
            },
            {
                "id": "44444444-4444-4444-4444-444444444444",
                "metadata": {"projectId": "proj-mw"},
                "annotations": {"title": "mw-game PR CI checks"},
                "state": {"summary": ""},
            },
            {
                "id": "55555555-5555-5555-5555-555555555555",
                "metadata": {"projectId": "proj-mw"},
                "annotations": {"title": "Discuss mumbo migration"},
                "state": {"summary": ""},
            },
        ]
        # Clear scope cache before test
        agents._SCOPE_CACHE.clear()
        filtered, mode, dropped = agents.filter_conversations_for_repo(
            convs,
            repo_dir="/tmp/workspace/mumbo",
            repo_slug="HOTXIANG/mumbo",
            wt_by_conv={},
            self_conv_id=convs[0]["id"],
            all_projects=False,
        )
        self.assertEqual(mode, "repo_only")
        self.assertEqual(dropped, 2)
        self.assertEqual(
            [c["id"] for c in filtered],
            [convs[0]["id"], convs[1]["id"], convs[4]["id"]],
        )

    def test_parse_ps_output_multi_toolchain(self) -> None:
        ps = "\n".join(
            [
                "  PID %CPU %MEM ELAPSED ARGS",
                " 1001 50.0  1.2   01:30 /usr/local/go/bin/go test -race ./...",
                " 1002 35.0  2.0   00:45 swift build --product MumboAppleMCP",
                " 1003 12.0  0.8   02:00 /opt/cargo/bin/cargo clippy --all",
                " 1004 99.0  3.0   00:20 /opt/cargo/bin/rustc --crate-name mumbo_core",
                " 1005  1.0  0.2   00:10 bash scripts/agent-flow.sh inspect 66",
            ]
        )
        parsed = diagnostics.parse_ps_output(ps)
        self.assertEqual(parsed["rustc_count"], 1)
        self.assertEqual(parsed["by_toolchain"], {"go": 1, "swift": 1, "rust": 1, "governance": 1})
        self.assertEqual(len(parsed["build_procs"]), 4)

    def test_stall_orphan_and_rca(self) -> None:
        now = 1798127000.0
        my_issues = [
            {
                "number": 66,
                "title": "pin LiveKit",
                "url": "https://github.com/HOTXIANG/mumbo/issues/66",
                "updated_at": "2026-12-20T00:00:00Z",
            }
        ]
        diagnostics.evaluate_self_issues_stall(
            my_issues, open_prs=[], worktrees=[], agents=[], repo_dir=str(REPO_ROOT), now_ts=now
        )
        self.assertEqual(my_issues[0]["stall_verdict"], "STALLED")

        orphans = diagnostics.detect_orphan_worktrees(
            worktrees=[
                {
                    "name": "feat-issue-42",
                    "path": "/tmp/mumbo-wt/feat-issue-42",
                    "branch": "feat/issue-42-audit",
                    "issues": [42],
                    "dirty_count": 0,
                }
            ],
            issues_by_num={42: {"state": "CLOSED"}},
            merged_prs=[{"number": 63, "head_branch": "feat/issue-42-audit"}],
            open_prs=[],
            sys_queue={"build_procs": []},
        )
        self.assertEqual(len(orphans), 1)
        self.assertEqual(orphans[0]["merged_pr"], 63)

        rca, _ = diagnostics.analyze_root_causes(
            agents=[],
            open_prs=[
                {
                    "number": 83,
                    "title": "feat(admin): scaffold",
                    "is_mine": True,
                    "is_draft": False,
                    "auto_merge_enabled": False,
                    "do_not_merge": True,
                    "merge_state": "DIRTY",
                    "head_branch": "feat/issue-44-admin",
                    "url": "https://github.com/HOTXIANG/mumbo/pull/83",
                    "linked_issues": [44],
                    "ci": {
                        "state": "failure",
                        "governance_failed": True,
                        "hygiene_failed": False,
                        "failed_checks": ["PR Governance"],
                        "failed_check_links": [],
                        "pending_checks": [],
                        "pending_check_links": [],
                        "completed_at": "2026-12-24T15:00:00Z",
                    },
                }
            ],
            gh_runs=[],
            sys_queue={"cpu_cores": 8, "load_1m": 2.0, "load_ratio": 0.25, "disk_free_gb": 100.0, "build_procs": []},
            my_issues=my_issues,
            orphan_worktrees=orphans,
            remaining_issues=[{"number": 1, "backlog_bucket": "needs_spec"}, {"number": 2, "backlog_bucket": "needs_spec"}, {"number": 3, "backlog_bucket": "needs_spec"}],
            me="HOTXIANG",
            now_ts=now,
        )
        cats = {it["category"] for it in rca["items"]}
        self.assertIn("pr_conflict_dirty", cats)
        self.assertIn("pr_governance_failed", cats)
        self.assertIn("stalled_self_issue", cats)
        self.assertIn("orphan_worktree", cats)
        self.assertIn("needs_spec_backlog", cats)


class TestServerAndReport(unittest.TestCase):
    def test_report_and_http_endpoints(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            store = dashboard_server.DashboardStore(repo_dir=tmpdir, start_with_defaults=False)
            snap = store.get_snapshot()
            md = report.build_markdown_report(snap)
            self.assertIn("开发进度与 Agent 简报", md)
            self.assertIn("可直接认领任务", md)

            httpd = dashboard_server.ReuseThreadingHTTPServer(
                ("127.0.0.1", 0), dashboard_server.make_handler(store)
            )
            port = httpd.server_address[1]
            t = threading.Thread(target=httpd.serve_forever, daemon=True)
            t.start()
            try:
                with urlopen(f"http://127.0.0.1:{port}/api/health", timeout=3) as resp:
                    self.assertEqual(resp.status, 200)
                    self.assertTrue(json.loads(resp.read().decode())["ok"])

                with urlopen(f"http://127.0.0.1:{port}/api/dashboard", timeout=3) as resp:
                    self.assertEqual(resp.status, 200)
                    data = json.loads(resp.read().decode())
                    self.assertIn("milestones", data)
                    self.assertIn("modules", data)
                    self.assertIn("local_stack", data)

                with urlopen(f"http://127.0.0.1:{port}/api/report.md", timeout=3) as resp:
                    self.assertEqual(resp.status, 200)
                    self.assertIn("开发进度与 Agent 简报", resp.read().decode("utf-8"))

                with urlopen(f"http://127.0.0.1:{port}/", timeout=3) as resp:
                    self.assertEqual(resp.status, 200)
                    self.assertIn("Mumbo · 开发进度与 Agent 看板", resp.read().decode("utf-8"))

                with self.assertRaises(HTTPError) as ctx:
                    urlopen(f"http://127.0.0.1:{port}/static/../server.py", timeout=3)
                self.assertIn(ctx.exception.code, (400, 403, 404))
            finally:
                httpd.shutdown()
                httpd.server_close()


if __name__ == "__main__":
    unittest.main()
