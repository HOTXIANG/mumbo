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
                "url": "https://github.com/mumbo-org/mumbo/issues/1",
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
                "url": "https://github.com/mumbo-org/mumbo/issues/66",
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
                "url": "https://github.com/mumbo-org/mumbo/issues/67",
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
                "url": "https://github.com/mumbo-org/mumbo/issues/80",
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
                "url": "https://github.com/mumbo-org/mumbo/issues/78",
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
                "url": "https://github.com/mumbo-org/mumbo/pull/70",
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
            repo_slug="mumbo-org/mumbo",
            repo_dir=str(REPO_ROOT),
            now_ts=1798127000.0,
        )
        self.assertEqual(len(snap["modules"]), 10)
        self.assertIn("admin", [m["key"] for m in snap["modules"]])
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

    def test_closed_epics_admin_module_velocity_and_release(self) -> None:
        now = 1798127000.0
        raw_issues = [
            {
                "number": 10,
                "title": "feat(server): add admin RBAC",
                "state": "CLOSED",
                "body": "",
                "labels": [{"name": "area:server"}],
                "assignees": [],
                "milestone": None,
                "updatedAt": "2026-12-24T15:00:00Z",
                "createdAt": "2026-12-24T14:00:00Z",
                "closedAt": "2026-12-24T15:00:00Z",
                "url": "https://github.com/mumbo-org/mumbo/issues/10",
            },
            {
                "number": 11,
                "title": "feat(web): admin ops panel",
                "state": "CLOSED",
                "body": "",
                "labels": [{"name": "area:web"}],
                "assignees": [],
                "milestone": None,
                "updatedAt": "2026-12-24T15:00:00Z",
                "createdAt": "2026-12-24T14:00:00Z",
                "closedAt": "2026-12-24T15:00:00Z",
                "url": "https://github.com/mumbo-org/mumbo/issues/11",
            },
            {
                "number": 12,
                "title": "feat(ci): release check",
                "state": "CLOSED",
                "body": "",
                "labels": [{"name": "area:ci"}],
                "assignees": [],
                "milestone": None,
                "updatedAt": "2026-12-24T15:00:00Z",
                "createdAt": "2026-12-24T14:00:00Z",
                "closedAt": "2026-12-24T15:00:00Z",
                "url": "https://github.com/mumbo-org/mumbo/issues/12",
            },
            {
                "number": 48,
                "title": "feat(ops): web operations panel tracking epic",
                "state": "CLOSED",
                "body": "- [x] #10 RBAC\n- [x] #11 Ops UI\n- [x] #12 Release\n",
                "labels": [{"name": "area:web"}],
                "assignees": [],
                "milestone": None,
                "updatedAt": "2026-12-24T15:10:00Z",
                "createdAt": "2026-12-24T14:00:00Z",
                "closedAt": "2026-12-24T15:10:00Z",
                "url": "https://github.com/mumbo-org/mumbo/issues/48",
            },
        ]
        # 24h merged PRs
        from datetime import datetime, timezone
        iso_recent = datetime.fromtimestamp(now - 600, tz=timezone.utc).isoformat()
        iso_older = datetime.fromtimestamp(now - 7200, tz=timezone.utc).isoformat()
        raw_merged = [
            {"number": 201, "title": "feat(apple): audio prefs", "author": {"login": "HOTXIANG"}, "headRefName": "feat/1", "mergedAt": iso_recent, "url": "https://example.com/201"},
            {"number": 202, "title": "fix(windows/voice): crash", "author": {"login": "kalijerry"}, "headRefName": "fix/2", "mergedAt": iso_older, "url": "https://example.com/202"},
        ]
        raw_preview = {
            "tagName": "preview",
            "name": "Rolling Preview",
            "publishedAt": iso_older,
            "url": "https://example.com/release/preview",
            "assets": [
                {"name": "mumbo-linux-x64.tar.gz", "size": 10 * 1024 * 1024, "updatedAt": iso_recent, "url": "https://example.com/a1"},
                {"name": "mumbo-server-darwin-arm64", "size": 20 * 1024 * 1024, "updatedAt": iso_recent, "url": "https://example.com/a2"},
                {"name": "SHA256SUMS", "size": 512, "updatedAt": iso_recent, "url": "https://example.com/a3"},
            ],
        }
        raw_runs = [
            {"databaseId": 99, "workflowName": "Rolling Preview Release", "status": "completed", "conclusion": "failure", "headBranch": "main", "event": "workflow_dispatch", "createdAt": iso_older, "updatedAt": iso_recent, "url": "https://example.com/run/99"},
        ]
        snap = github_data.assemble_github_snapshot(
            raw_issues=raw_issues,
            raw_open_prs=[],
            raw_merged_prs=raw_merged,
            raw_milestones=[],
            raw_gh_runs=raw_runs,
            roadmap_sections=[],
            me="HOTXIANG",
            repo_slug="mumbo-org/mumbo",
            repo_dir=str(REPO_ROOT),
            now_ts=now,
            raw_releases=[],
            raw_preview=raw_preview,
        )
        self.assertEqual(snap["epics_closed_count"], 1)
        self.assertEqual(snap["epics_open_count"], 0)
        self.assertEqual(snap["epics"][0]["state"], "CLOSED")
        self.assertEqual(snap["epics"][0]["percent"], 100)
        self.assertEqual(snap["overall_issue_percent"], 100)

        admin_mod = next(m for m in snap["modules"] if m["key"] == "admin")
        self.assertEqual(admin_mod["total"], 3)
        self.assertEqual(admin_mod["closed"], 3)

        self.assertEqual(snap["velocity_24h"]["total"], 2)
        self.assertEqual(snap["velocity_24h"]["by_author"], {"HOTXIANG": 1, "kalijerry": 1})
        self.assertEqual(snap["merged_1h"]["mine"], 1)
        self.assertEqual(snap["release_status"]["preview"]["asset_count"], 3)
        self.assertIn("Linux", snap["release_status"]["preview"]["platforms_present"])
        self.assertIn("macOS", snap["release_status"]["preview"]["platforms_present"])
        self.assertEqual(len(snap["release_status"]["release_runs"]), 1)

        # CI Gate recognizes admin check
        ci = github_data.summarize_ci(
            [{"__typename": "CheckRun", "name": "admin", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": iso_older, "completedAt": iso_recent}]
        )
        self.assertEqual([c["name"] for c in ci["module_checks"]], ["admin"])


class TestAgentsAndDiagnostics(unittest.TestCase):
    def test_multi_toolchain_stage_classification(self) -> None:
        self.assertEqual(agents.classify_stage("go test -race ./..."), "test")
        self.assertEqual(agents.classify_stage("swift build --product MumboAppleMCP"), "compile")
        self.assertEqual(agents.classify_stage("cargo clippy -- -D warnings"), "compile")
        self.assertEqual(agents.classify_stage("node --test clients/web/test/mcp.test.ts"), "test")
        self.assertEqual(agents.classify_stage("scripts/agent-flow.sh pr-submit --issue 85"), "pr_ci_merge")
        self.assertEqual(agents.classify_stage("python3 -B scripts/qa_real_user_gate.py"), "test")
        self.assertEqual(agents.classify_stage("make test-mcp-agent"), "test")
        self.assertEqual(agents.classify_stage("dotnet build clients/windows"), "compile")
        self.assertEqual(agents.classify_stage("./scripts/package-macos-dmg.sh"), "compile")
        self.assertEqual(agents.classify_stage("waiting for a message"), "waiting")

    def test_stale_monitor_only_swarm_is_recent_not_active(self) -> None:
        now = 1798127000.0
        # Monitor-only swarm idle for 3h -> recent
        st_stale = agents.classify_activity_state(
            parent_running=False,
            child_running=False,
            is_swarm=True,
            alive_workers=[{"name": "monitor", "phase": "RUNNING"}],
            alive_subs=[],
            last_activity_ts=now - 10800,
            now_ts=now,
        )
        self.assertEqual(st_stale, "recent")
        # Swarm with non-monitor rider within 2h -> swarm_active
        st_active = agents.classify_activity_state(
            parent_running=False,
            child_running=False,
            is_swarm=True,
            alive_workers=[{"name": "monitor", "phase": "RUNNING"}, {"name": "rider-376", "phase": "RUNNING"}],
            alive_subs=[],
            last_activity_ts=now - 300,
            now_ts=now,
        )
        self.assertEqual(st_active, "swarm_active")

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
            repo_slug="mumbo-org/mumbo",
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
                " 1006 25.0  1.0   00:15 dotnet build Mumbo.sln",
                " 1007 10.0  0.5   00:08 python3 -B scripts/qa_real_user_gate.py",
                " 1008  8.0  0.4   00:05 bash scripts/package-macos-dmg.sh",
            ]
        )
        parsed = diagnostics.parse_ps_output(ps)
        self.assertEqual(parsed["rustc_count"], 1)
        self.assertEqual(
            parsed["by_toolchain"],
            {"go": 1, "swift": 1, "rust": 1, "governance": 1, "windows": 1, "qa": 1, "release": 1},
        )
        self.assertEqual(len(parsed["build_procs"]), 7)

    def test_collect_repo_quality_and_release_rca(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            root = Path(tmpdir)
            kit_dir = root / "docs" / "ui-reference" / "audio-prefs"
            shots_dir = kit_dir / "screenshots"
            shots_dir.mkdir(parents=True)
            (kit_dir / "README.md").write_text("# Spec\n", encoding="utf-8")
            (shots_dir / "prefs-light.png").write_bytes(b"png")
            (shots_dir / "prefs-dark.png").write_bytes(b"png")
            (root / "scripts").mkdir(parents=True)
            (root / "scripts" / "mcp_agent_e2e.py").write_text("", encoding="utf-8")

            rq = diagnostics.collect_repo_quality(str(root))
            self.assertEqual(rq["ui_reference"]["kit_count"], 1)
            self.assertEqual(rq["ui_reference"]["total_screenshots"], 2)
            self.assertEqual(rq["ui_reference"]["kits"][0]["screenshots_light"], 1)
            self.assertEqual(rq["ui_reference"]["kits"][0]["screenshots_dark"], 1)
            mcp_suite = next(s for s in rq["qa_suites"] if s["key"] == "mcp_e2e")
            self.assertTrue(mcp_suite["present"])

        # Release stale + release failed + tuned disk threshold (40 GB should NOT alert)
        rca, _ = diagnostics.analyze_root_causes(
            agents=[],
            open_prs=[],
            gh_runs=[],
            sys_queue={"cpu_cores": 8, "load_1m": 1.0, "load_ratio": 0.12, "disk_free_gb": 40.0, "build_procs": []},
            release_status={
                "release_runs": [
                    {"id": 1, "workflow": "Rolling Preview Release", "status": "completed", "conclusion": "failure", "branch": "main", "url": "https://example.com/r1"}
                ]
            },
            repo_quality={"git": {"commits_since_preview": 15}},
            remaining_claimable=0,
        )
        cats = {it["category"] for it in rca["items"]}
        self.assertNotIn("disk_low", cats)
        self.assertIn("release_workflow_failed", cats)
        self.assertIn("preview_release_stale", cats)

    def test_stall_orphan_and_rca(self) -> None:
        now = 1798127000.0
        my_issues = [
            {
                "number": 66,
                "title": "pin LiveKit",
                "url": "https://github.com/mumbo-org/mumbo/issues/66",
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
                    "url": "https://github.com/mumbo-org/mumbo/pull/83",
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
            self.assertIn("开发进度与发版简报", md)
            self.assertIn("Rolling Preview 发版态势", md)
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
                    self.assertIn("release_status", data)
                    self.assertIn("repo_quality", data)
                    self.assertIn("velocity_24h", data)

                with urlopen(f"http://127.0.0.1:{port}/api/report.md", timeout=3) as resp:
                    self.assertEqual(resp.status, 200)
                    self.assertIn("开发进度与发版简报", resp.read().decode("utf-8"))

                with urlopen(f"http://127.0.0.1:{port}/", timeout=3) as resp:
                    self.assertEqual(resp.status, 200)
                    self.assertIn("Mumbo · 开发进度与发版看板", resp.read().decode("utf-8"))

                with self.assertRaises(HTTPError) as ctx:
                    urlopen(f"http://127.0.0.1:{port}/static/../server.py", timeout=3)
                self.assertIn(ctx.exception.code, (400, 403, 404))
            finally:
                httpd.shutdown()
                httpd.server_close()


if __name__ == "__main__":
    unittest.main()
