#!/usr/bin/env python3
"""Local/LAN read-only web dashboard for Mumbo development progress and Antigravity agents."""

from __future__ import annotations

import argparse
from copy import deepcopy
from datetime import datetime, timezone
from http import HTTPStatus
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import mimetypes
import os
from pathlib import Path
import re
import subprocess
import threading
import time
from typing import Any
from urllib.parse import urlparse

from collectors.agents import collect_agents, get_agent_detail
from collectors.diagnostics import (
    analyze_root_causes,
    collect_local_stack,
    collect_repo_quality,
    collect_system_queue,
    detect_orphan_worktrees,
    evaluate_self_issues_stall,
    read_task_log,
)
from collectors.github_data import collect_github, detect_conflicts
from collectors.report import build_markdown_report

BASE_DIR = Path(__file__).resolve().parent
DEFAULT_REPO_DIR = str(BASE_DIR.parents[1])
STATIC_DIR = BASE_DIR / "static"

AGENT_REFRESH_SEC = 8.0
GITHUB_REFRESH_SEC = 60.0


def _iso_now() -> str:
    return datetime.now(tz=timezone.utc).isoformat()


def _parse_iso(val: str | None) -> float:
    if not val:
        return 0.0
    try:
        return datetime.fromisoformat(str(val).replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0


class DashboardStore:
    def __init__(
        self,
        repo_dir: str,
        livekit_dir: str = "",
        all_projects: bool = False,
        start_with_defaults: bool = True,
    ) -> None:
        self.repo_dir = os.path.normpath(repo_dir)
        self.livekit_dir = livekit_dir
        self.all_projects = all_projects
        self._lock = threading.Lock()
        self._agent_data: dict[str, Any] = {
            "ls_api_online": False,
            "ls_error": "initializing" if start_with_defaults else "offline",
            "scope_mode": "all_projects" if all_projects else "repo_only",
            "filtered_out_count": 0,
            "collected_at": "",
            "summary": {
                "total": 0,
                "running_top": 0,
                "running_top_excl_self": 0,
                "active_agents": 0,
                "active_swarms": 0,
                "recent_24h": 0,
                "swarms": 0,
                "active_workers": 0,
                "running_workers": 0,
                "bg_running_workers": 0,
                "subagents_alive": 0,
                "subagents_total": 0,
                "standalone_worktrees": 0,
                "mumbo_worktrees": 0,
            },
            "agents": [],
            "standalone_worktrees": [],
            "mumbo_worktrees": [],
        }
        self._gh_data: dict[str, Any] = {
            "me": os.environ.get("DASHBOARD_ME", os.environ.get("MUMBO_OWNER_ID", "HOTXIANG")),
            "repo": "mumbo-org/mumbo",
            "collected_at": "",
            "errors": ["initializing"] if start_with_defaults else [],
            "all_issues_count": 0,
            "open_issues_count": 0,
            "closed_issues_count": 0,
            "overall_issue_percent": 0,
            "issues_by_num": {},
            "milestones": [],
            "milestone_avg_percent": 0,
            "modules": [],
            "epics": [],
            "epic_avg_percent": 0,
            "epics_open_count": 0,
            "epics_closed_count": 0,
            "mine": {
                "issues": [],
                "open_prs": [],
                "ci_summary": {"success": 0, "failure": 0, "pending": 0, "auto_merge": 0},
            },
            "remaining": {
                "total": 0,
                "claimable": 0,
                "waiting_dep": 0,
                "needs_spec": 0,
                "open_decision": 0,
                "blocked": 0,
                "by_priority": {},
                "by_area": {},
                "by_type": {},
                "by_milestone": {},
                "issues": [],
            },
            "others": {"issue_count": 0, "pr_count": 0, "contributors": []},
            "merged_prs": [],
            "gh_runs": [],
            "velocity_24h": {"total": 0, "by_author": {}, "by_scope": {}, "by_hour": []},
            "release_status": {
                "latest_release": None,
                "preview": {
                    "exists": False,
                    "tag": "preview",
                    "name": "",
                    "url": "",
                    "published_at": "",
                    "latest_asset_at": "",
                    "asset_count": 0,
                    "platforms_present": [],
                    "assets": [],
                },
                "release_runs": [],
            },
            "merged_1h": {"mine": 0, "others": 0},
            "merged_24h": {"mine": 0, "others": 0},
            "conflicts": [],
        }
        self._repo_quality: dict[str, Any] = {
            "collected_at": "",
            "git": {
                "head_sha": "",
                "head_subject": "",
                "head_at": "",
                "commits_24h": 0,
                "commits_7d": 0,
                "commits_since_preview": None,
            },
            "ui_reference": {
                "kit_count": 0,
                "kits_with_screenshots": 0,
                "total_screenshots": 0,
                "kits": [],
            },
            "qa_suites": [],
        }
        self._sys_queue: dict[str, Any] = {
            "collected_at": "",
            "cpu_cores": os.cpu_count() or 1,
            "load_1m": 0.0,
            "load_5m": 0.0,
            "load_15m": 0.0,
            "load_ratio": 0.0,
            "disk_free_gb": 0.0,
            "disk_total_gb": 0.0,
            "disk_used_pct": 0.0,
            "build_procs": [],
            "by_toolchain": {},
            "rustc_count": 0,
            "rustc_cpu_total": 0.0,
        }
        self._local_stack: dict[str, Any] = {
            "collected_at": "",
            "services": [],
            "up_count": 0,
            "total_count": 0,
            "livekit_fork": {"exists": False, "path": "", "ref": "", "branch": "", "clean": None, "dirty_count": 0},
        }
        self._refresh_lock = threading.Lock()
        self._stop_event = threading.Event()
        self._last_manual_refresh_ts = 0.0

    def _refresh_repo_quality(self) -> None:
        with self._lock:
            prev_asset = (
                ((self._gh_data.get("release_status") or {}).get("preview") or {}).get("latest_asset_at")
                or ""
            )
        try:
            rq = collect_repo_quality(self.repo_dir, preview_asset_iso=prev_asset)
            with self._lock:
                self._repo_quality = rq
        except Exception:
            pass

    def refresh_agents(self) -> None:
        try:
            sq = collect_system_queue(self.repo_dir)
            with self._lock:
                self._sys_queue = sq
        except Exception:
            pass
        try:
            ls = collect_local_stack(self.repo_dir, livekit_dir=self.livekit_dir)
            with self._lock:
                self._local_stack = ls
        except Exception:
            pass
        self._refresh_repo_quality()
        try:
            data = collect_agents(self.repo_dir, all_projects=self.all_projects)
        except Exception as exc:
            with self._lock:
                self._agent_data["ls_api_online"] = False
                self._agent_data["ls_error"] = str(exc)[:200]
            return
        with self._lock:
            self._agent_data = data

    def refresh_github(self) -> None:
        try:
            data = collect_github(self.repo_dir)
        except Exception as exc:
            with self._lock:
                self._gh_data["errors"] = [str(exc)[:200]]
            return
        with self._lock:
            self._gh_data = data
        self._refresh_repo_quality()

    def refresh_all_now(self, force: bool = False) -> dict[str, Any]:
        with self._refresh_lock:
            now = time.time()
            if not force and self._last_manual_refresh_ts and (now - self._last_manual_refresh_ts) < 5.0:
                return self.get_snapshot()
            t1 = threading.Thread(target=self.refresh_agents, daemon=True)
            t2 = threading.Thread(target=self.refresh_github, daemon=True)
            t1.start()
            t2.start()
            t1.join(timeout=12)
            t2.join(timeout=25)
            self._last_manual_refresh_ts = time.time()
        return self.get_snapshot()

    def start_loops(self) -> None:
        def agent_loop() -> None:
            while not self._stop_event.is_set():
                self.refresh_agents()
                self._stop_event.wait(AGENT_REFRESH_SEC)

        def gh_loop() -> None:
            while not self._stop_event.is_set():
                self.refresh_github()
                self._stop_event.wait(GITHUB_REFRESH_SEC)

        threading.Thread(target=agent_loop, name="mumbo-agent-poller", daemon=True).start()
        threading.Thread(target=gh_loop, name="mumbo-gh-poller", daemon=True).start()

    def stop(self) -> None:
        self._stop_event.set()

    def get_snapshot(self) -> dict[str, Any]:
        with self._lock:
            agent_data = deepcopy(self._agent_data)
            gh_data = deepcopy(self._gh_data)
            sys_queue = deepcopy(self._sys_queue)
            local_stack = deepcopy(self._local_stack)
            repo_quality = deepcopy(self._repo_quality)

        agents = agent_data.get("agents") or []
        mumbo_wts = agent_data.get("mumbo_worktrees") or []
        issues_by_num: dict[int, dict[str, Any]] = gh_data.get("issues_by_num") or {}
        me = gh_data.get("me", "HOTXIANG")
        repo = gh_data.get("repo", "mumbo-org/mumbo")

        my_open_prs = (gh_data.get("mine") or {}).get("open_prs") or []
        others_open_prs: list[dict[str, Any]] = []
        for c in (gh_data.get("others") or {}).get("contributors") or []:
            others_open_prs.extend(c.get("open_prs") or [])
        all_open_prs = my_open_prs + others_open_prs
        all_issues = list(issues_by_num.values())
        merged_prs = gh_data.get("merged_prs") or []

        prs_by_issue: dict[int, list[dict[str, Any]]] = {}
        prs_by_branch: dict[str, dict[str, Any]] = {}
        for pr in all_open_prs:
            br = pr.get("head_branch") or ""
            if br:
                prs_by_branch[br] = pr
            for num in pr.get("linked_issues") or []:
                prs_by_issue.setdefault(int(num), []).append(pr)

        stage_keys = ("ai_thinking", "compile", "test", "pr_ci_merge", "waiting")
        stage_priority = ("pr_ci_merge", "test", "compile", "ai_thinking")
        now_ts = time.time()

        agents_by_issue: dict[int, list[dict[str, Any]]] = {}
        agent_by_id: dict[str, dict[str, Any]] = {}
        for a in agents:
            agent_by_id[a["id"]] = a
            matched_prs: dict[int, dict[str, Any]] = {}
            for wt in a.get("worktrees") or []:
                br = wt.get("branch") or ""
                if br in prs_by_branch:
                    pr = prs_by_branch[br]
                    matched_prs[pr["number"]] = pr
            for num in a.get("issues") or []:
                for pr in prs_by_issue.get(int(num), []):
                    matched_prs[pr["number"]] = pr
            linked_pr_list = list(matched_prs.values())

            total_stats = {k: 0 for k in stage_keys}
            p_stage = a.get("stage") or {}
            for k in stage_keys:
                total_stats[k] += int((p_stage.get("stats") or {}).get(k) or 0)

            candidates: list[dict[str, Any]] = []
            if p_stage.get("stage") and p_stage["stage"] != "waiting":
                candidates.append(
                    {
                        "stage": p_stage["stage"],
                        "substage": p_stage.get("substage", ""),
                        "actor": "coordinator" if a.get("is_swarm") else "主会话",
                        "detail": p_stage.get("detail", ""),
                        "started_at": p_stage.get("started_at", ""),
                        "elapsed_sec": int(p_stage.get("elapsed_sec") or 0),
                    }
                )

            for w in a.get("workers") or []:
                if w.get("killed"):
                    continue
                ws = w.get("stage") or {}
                for k in stage_keys:
                    total_stats[k] += int((ws.get("stats") or {}).get(k) or 0)
                if w.get("name") == "monitor":
                    continue
                if ws.get("stage") and ws["stage"] != "waiting" and w.get("status") in ("running", "bg_running"):
                    candidates.append(
                        {
                            "stage": ws["stage"],
                            "substage": ws.get("substage", ""),
                            "actor": w.get("name", "worker"),
                            "detail": ws.get("detail", ""),
                            "started_at": ws.get("started_at", ""),
                            "elapsed_sec": int(ws.get("elapsed_sec") or 0),
                        }
                    )

            for s in a.get("subagents") or []:
                if s.get("killed"):
                    continue
                ss = s.get("stage") or {}
                for k in stage_keys:
                    total_stats[k] += int((ss.get("stats") or {}).get(k) or 0)
                if ss.get("stage") and ss["stage"] != "waiting" and s.get("status") in ("running", "bg_running"):
                    candidates.append(
                        {
                            "stage": ss["stage"],
                            "substage": ss.get("substage", ""),
                            "actor": s.get("name", "subagent"),
                            "detail": ss.get("detail", ""),
                            "started_at": ss.get("started_at", ""),
                            "elapsed_sec": int(ss.get("elapsed_sec") or 0),
                        }
                    )

            chosen: dict[str, Any] | None = None
            for st_key in stage_priority:
                group = [c for c in candidates if c["stage"] == st_key]
                if group:
                    chosen = max(group, key=lambda c: c["elapsed_sec"])
                    break

            if chosen is None and linked_pr_list:
                pending_prs = [p for p in linked_pr_list if (p.get("ci") or {}).get("state") == "pending"]
                failed_prs = [p for p in linked_pr_list if (p.get("ci") or {}).get("state") == "failure"]
                ready_prs = [p for p in linked_pr_list if (p.get("ci") or {}).get("state") == "success"]
                if pending_prs:
                    pr = max(pending_prs, key=lambda p: (p.get("ci") or {}).get("elapsed_sec", 0))
                    ci = pr.get("ci") or {}
                    chosen = {
                        "stage": "pr_ci_merge",
                        "substage": "ci_pending",
                        "actor": f"PR #{pr['number']}",
                        "detail": f"PR #{pr['number']} CI 运行中 ({ci.get('pending', 0)} 项待完)",
                        "started_at": ci.get("started_at") or pr.get("updated_at") or "",
                        "elapsed_sec": int(ci.get("elapsed_sec") or 0),
                    }
                elif failed_prs:
                    pr = failed_prs[0]
                    ci = pr.get("ci") or {}
                    st_iso = ci.get("completed_at") or pr.get("updated_at") or ""
                    fnames = ", ".join((ci.get("failed_checks") or [])[:2])
                    chosen = {
                        "stage": "pr_ci_merge",
                        "substage": "ci_failed",
                        "actor": f"PR #{pr['number']}",
                        "detail": f"PR #{pr['number']} CI 失败{f': {fnames}' if fnames else ''}",
                        "started_at": st_iso,
                        "elapsed_sec": max(0, int(now_ts - _parse_iso(st_iso))) if st_iso else 0,
                    }
                elif ready_prs:
                    pr = ready_prs[0]
                    ci = pr.get("ci") or {}
                    st_iso = ci.get("completed_at") or pr.get("updated_at") or ""
                    chosen = {
                        "stage": "pr_ci_merge",
                        "substage": "ready_to_merge",
                        "actor": f"PR #{pr['number']}",
                        "detail": f"PR #{pr['number']} CI 全绿待合入",
                        "started_at": st_iso,
                        "elapsed_sec": max(0, int(now_ts - _parse_iso(st_iso))) if st_iso else 0,
                    }

            if chosen is None:
                st_iso = a.get("last_activity_iso") or ""
                chosen = {
                    "stage": "waiting",
                    "substage": "idle",
                    "actor": "",
                    "detail": "等待消息/下一轮调度" if a.get("is_active") else "",
                    "started_at": st_iso,
                    "elapsed_sec": max(0, int(now_ts - _parse_iso(st_iso))) if st_iso else 0,
                }

            total_active_sec = sum(
                total_stats[k] for k in ("ai_thinking", "compile", "test", "pr_ci_merge")
            )
            a["bottleneck"] = {
                **chosen,
                "stats": total_stats,
                "total_active_sec": total_active_sec,
            }

            if a.get("is_self"):
                continue
            enriched_refs = []
            for num in a.get("issues") or []:
                iss = issues_by_num.get(num)
                if iss:
                    enriched_refs.append(
                        {
                            "number": num,
                            "title": iss["title"],
                            "url": iss["url"],
                            "state": iss["state"],
                            "claimed_by_me": iss["claimed_by_me"],
                            "other_owners": iss["other_owners"],
                            "is_tracking_epic": iss["is_tracking_epic"],
                        }
                    )
                else:
                    enriched_refs.append(
                        {
                            "number": num,
                            "title": "",
                            "url": f"https://github.com/{repo}/issues/{num}",
                            "state": "",
                            "claimed_by_me": False,
                            "other_owners": [],
                            "is_tracking_epic": False,
                        }
                    )
                if a.get("is_active") or a.get("recent_24h"):
                    agents_by_issue.setdefault(num, []).append(
                        {
                            "id": a["id"],
                            "short_id": a["short_id"],
                            "title": a["title"],
                            "is_running": a["is_running"],
                            "is_active": a.get("is_active", False),
                            "activity_state": a.get("activity_state", "recent"),
                        }
                    )
            # Prioritize OPEN issues before CLOSED issues on agent chips
            enriched_refs.sort(key=lambda r: (r.get("state") != "OPEN", -int(r.get("number") or 0)))
            a["issue_details"] = enriched_refs

        # Bottlenecks rollup
        bn_counts = {k: 0 for k in stage_keys}
        bn_time = {k: 0 for k in stage_keys}
        stuck_candidates: list[dict[str, Any]] = []
        for a in agents:
            if a.get("is_self") or not a.get("is_active"):
                continue
            bn = a.get("bottleneck") or {}
            st_key = bn.get("stage", "waiting")
            if st_key in bn_counts:
                bn_counts[st_key] += 1
            for k in stage_keys:
                bn_time[k] += int((bn.get("stats") or {}).get(k) or 0)
            stuck_candidates.append(
                {
                    "id": a["id"],
                    "short_id": a["short_id"],
                    "title": a["title"],
                    "stage": st_key,
                    "substage": bn.get("substage", ""),
                    "actor": bn.get("actor", ""),
                    "detail": bn.get("detail", ""),
                    "started_at": bn.get("started_at", ""),
                    "elapsed_sec": int(bn.get("elapsed_sec") or 0),
                }
            )
        stuck_candidates.sort(key=lambda x: (x["stage"] == "waiting", -x["elapsed_sec"]))
        bottlenecks_summary = {
            "counts": bn_counts,
            "total_time_sec": bn_time,
            "total_active_sec": sum(
                bn_time[k] for k in ("ai_thinking", "compile", "test", "pr_ci_merge")
            ),
            "top_stuck": stuck_candidates[:8],
        }

        # Attach local agents to epics & my issues
        epics = gh_data.get("epics") or []
        for ep in epics:
            ep_nums = {ep["number"]} | {it["issue"] for it in ep.get("items") or [] if it.get("issue")}
            matched: dict[str, dict[str, Any]] = {}
            for num in ep_nums:
                for ag in agents_by_issue.get(num, []):
                    matched[ag["id"]] = ag
            ep["local_agents"] = sorted(
                matched.values(),
                key=lambda x: (not x["is_running"], not x.get("is_active"), x["title"]),
            )
            ep_bn = None
            for ag in ep["local_agents"]:
                full_ag = agent_by_id.get(ag["id"])
                if full_ag and (full_ag.get("bottleneck") or {}).get("stage") != "waiting":
                    ep_bn = full_ag["bottleneck"]
                    break
            ep["bottleneck"] = ep_bn

        my_issues = (gh_data.get("mine") or {}).get("issues") or []
        for iss in my_issues:
            iss["local_agents"] = agents_by_issue.get(iss["number"], [])

        # Stall evaluation & orphan worktrees
        evaluate_self_issues_stall(
            my_issues,
            all_open_prs,
            mumbo_wts,
            agents,
            repo_dir=self.repo_dir,
            now_ts=now_ts,
        )
        orphan_wts = detect_orphan_worktrees(
            mumbo_wts, issues_by_num, merged_prs, all_open_prs, sys_queue
        )

        # Conflicts & Root Cause Analysis
        conflicts = detect_conflicts(all_issues, all_open_prs, me, agents)
        gh_runs = gh_data.get("gh_runs") or []
        rem = gh_data.get("remaining") or {}
        release_status = gh_data.get("release_status") or {}
        velocity_24h = gh_data.get("velocity_24h") or {"total": 0, "by_author": {}, "by_scope": {}, "by_hour": []}
        global_rca, per_agent_rca = analyze_root_causes(
            agents,
            all_open_prs,
            gh_runs,
            sys_queue,
            my_issues=my_issues,
            orphan_worktrees=orphan_wts,
            remaining_issues=rem.get("issues") or [],
            me=me,
            now_ts=now_ts,
            release_status=release_status,
            repo_quality=repo_quality,
            remaining_claimable=rem.get("claimable", 0),
        )
        for a in agents:
            a["root_cause"] = per_agent_rca.get(a["id"])

        ag_sum = agent_data.get("summary") or {}
        ci_sum = (gh_data.get("mine") or {}).get("ci_summary") or {}
        merged_1h = gh_data.get("merged_1h") or {"mine": 0, "others": 0}
        merged_24h = gh_data.get("merged_24h") or {"mine": 0, "others": 0}
        stalled_count = sum(1 for i in my_issues if i.get("stall_verdict") == "STALLED")
        preview = release_status.get("preview") or {}
        ui_ref = repo_quality.get("ui_reference") or {}

        kpis = {
            "running_agents": ag_sum.get("running_top", 0),
            "running_agents_excl_self": ag_sum.get("running_top_excl_self", 0),
            "active_agents": ag_sum.get("active_agents", 0),
            "active_swarms": ag_sum.get("active_swarms", 0),
            "active_workers": ag_sum.get("active_workers", 0),
            "running_workers": ag_sum.get("running_workers", 0),
            "bg_running_workers": ag_sum.get("bg_running_workers", 0),
            "subagents_alive": ag_sum.get("subagents_alive", 0),
            "subagents_total": ag_sum.get("subagents_total", 0),
            "recent_24h_agents": ag_sum.get("recent_24h", 0),
            "rca_critical_high": global_rca.get("critical_high", 0),
            "my_issues": len(my_issues),
            "my_stalled_issues": stalled_count,
            "my_prs": len(my_open_prs),
            "my_ci_ok": ci_sum.get("success", 0),
            "my_ci_fail": ci_sum.get("failure", 0),
            "my_ci_pending": ci_sum.get("pending", 0),
            "my_auto_merge": ci_sum.get("auto_merge", 0),
            "overall_issue_percent": gh_data.get("overall_issue_percent", 0),
            "milestone_avg_percent": gh_data.get("milestone_avg_percent", 0),
            "epics_count": len([e for e in epics if e.get("total", 0) > 0]),
            "epics_open_count": gh_data.get("epics_open_count", 0),
            "epics_closed_count": gh_data.get("epics_closed_count", 0),
            "epic_avg_percent": gh_data.get("epic_avg_percent", 0),
            "remaining_total": rem.get("total", 0),
            "remaining_claimable": rem.get("claimable", 0),
            "remaining_waiting_dep": rem.get("waiting_dep", 0),
            "remaining_needs_spec": rem.get("needs_spec", 0),
            "remaining_open_decision": rem.get("open_decision", 0),
            "remaining_blocked": rem.get("blocked", 0),
            "others_issues": (gh_data.get("others") or {}).get("issue_count", 0),
            "others_prs": (gh_data.get("others") or {}).get("pr_count", 0),
            "merged_1h_total": merged_1h.get("mine", 0) + merged_1h.get("others", 0),
            "merged_24h_mine": merged_24h.get("mine", 0),
            "merged_24h_others": merged_24h.get("others", 0),
            "merged_24h_total": merged_24h.get("mine", 0) + merged_24h.get("others", 0),
            "preview_assets_count": preview.get("asset_count", 0),
            "commits_since_preview": (repo_quality.get("git") or {}).get("commits_since_preview"),
            "ui_ref_kits_count": ui_ref.get("kit_count", 0),
            "ui_ref_screenshots_count": ui_ref.get("total_screenshots", 0),
            "orphan_worktrees": len(orphan_wts),
            "conflicts": len(conflicts),
        }

        return {
            "meta": {
                "repo": repo,
                "me": me,
                "server_time": _iso_now(),
                "scope_mode": agent_data.get("scope_mode", "repo_only"),
                "filtered_out_count": agent_data.get("filtered_out_count", 0),
                "ls_api_online": bool(agent_data.get("ls_api_online")),
                "ls_error": agent_data.get("ls_error", ""),
                "agents_collected_at": agent_data.get("collected_at", ""),
                "github_collected_at": gh_data.get("collected_at", ""),
                "github_errors": gh_data.get("errors") or [],
                "all_issues_count": gh_data.get("all_issues_count", 0),
                "open_issues_count": gh_data.get("open_issues_count", 0),
                "closed_issues_count": gh_data.get("closed_issues_count", 0),
                "agent_refresh_sec": AGENT_REFRESH_SEC,
                "github_refresh_sec": GITHUB_REFRESH_SEC,
            },
            "kpis": kpis,
            "bottlenecks": bottlenecks_summary,
            "local_stack": local_stack,
            "repo_quality": repo_quality,
            "release_status": release_status,
            "velocity_24h": velocity_24h,
            "root_causes": global_rca,
            "conflicts": conflicts,
            "agents_summary": ag_sum,
            "agents": agents,
            "standalone_worktrees": agent_data.get("standalone_worktrees") or [],
            "mumbo_worktrees": mumbo_wts,
            "orphan_worktrees": orphan_wts,
            "milestones": gh_data.get("milestones") or [],
            "modules": gh_data.get("modules") or [],
            "epics": epics,
            "mine": gh_data.get("mine") or {},
            "remaining": rem,
            "others": gh_data.get("others") or {},
            "merged_prs": merged_prs,
        }


def make_handler(store: DashboardStore):
    static_root = STATIC_DIR.resolve()

    class DashboardHandler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: Any) -> None:
            return

        def _send_bytes(self, code: int, content_type: str, data: bytes) -> None:
            self.send_response(code)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            self.wfile.write(data)

        def _send_json(self, code: int, payload: Any) -> None:
            body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
            self._send_bytes(code, "application/json; charset=utf-8", body)

        def do_GET(self) -> None:
            parsed = urlparse(self.path)
            path = parsed.path

            if path == "/" or path == "/index.html":
                self._serve_static("index.html")
                return

            if path.startswith("/static/"):
                self._serve_static(path[len("/static/") :])
                return

            if path == "/api/dashboard":
                self._send_json(HTTPStatus.OK, store.get_snapshot())
                return

            if path.startswith("/api/agent/"):
                conv_id = path[len("/api/agent/") :].strip("/")
                detail = get_agent_detail(conv_id, store.repo_dir)
                if detail is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "agent not found"})
                    return
                self._send_json(HTTPStatus.OK, detail)
                return

            if path.startswith("/api/task-log/"):
                parts = [p for p in path[len("/api/task-log/") :].split("/") if p]
                if len(parts) != 2:
                    self._send_json(HTTPStatus.BAD_REQUEST, {"error": "invalid task log path"})
                    return
                log_data = read_task_log(parts[0], parts[1])
                if log_data is None:
                    self._send_json(HTTPStatus.NOT_FOUND, {"error": "task log not found"})
                    return
                self._send_json(HTTPStatus.OK, log_data)
                return

            if path == "/api/report.md":
                md = build_markdown_report(store.get_snapshot())
                self._send_bytes(
                    HTTPStatus.OK,
                    "text/markdown; charset=utf-8",
                    md.encode("utf-8"),
                )
                return

            if path == "/api/health":
                self._send_json(HTTPStatus.OK, {"ok": True})
                return

            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})

        def do_POST(self) -> None:
            parsed = urlparse(self.path)
            if parsed.path == "/api/refresh":
                snap = store.refresh_all_now()
                self._send_json(HTTPStatus.OK, snap)
                return
            self._send_json(HTTPStatus.NOT_FOUND, {"error": "not found"})

        def _serve_static(self, rel_path: str) -> None:
            if not rel_path or ".." in rel_path or rel_path.startswith("/") or "\\" in rel_path:
                self._send_json(HTTPStatus.BAD_REQUEST, {"error": "invalid path"})
                return
            target = (STATIC_DIR / rel_path).resolve()
            if not str(target).startswith(str(static_root) + os.sep):
                self._send_json(HTTPStatus.FORBIDDEN, {"error": "forbidden"})
                return
            if not target.is_file():
                self._send_json(HTTPStatus.NOT_FOUND, {"error": "file not found"})
                return
            mime, _ = mimetypes.guess_type(str(target))
            ct = mime or "application/octet-stream"
            if ct.startswith("text/") or ct in ("application/javascript", "application/json"):
                ct += "; charset=utf-8"
            self._send_bytes(HTTPStatus.OK, ct, target.read_bytes())

    return DashboardHandler


class ReuseThreadingHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True


def _detect_lan_urls(port: int) -> list[str]:
    urls: list[str] = []
    seen: set[str] = set()
    try:
        out = subprocess.check_output(["ifconfig"], stderr=subprocess.DEVNULL, timeout=3, text=True)
        for m in re.finditer(r"\binet\s+(\d+\.\d+\.\d+\.\d+)\b", out):
            ip = m.group(1)
            if ip.startswith(("127.", "169.254.")):
                continue
            if ip not in seen:
                seen.add(ip)
                urls.append(f"http://{ip}:{port}")
    except Exception:
        pass
    try:
        host = subprocess.check_output(
            ["scutil", "--get", "LocalHostName"], stderr=subprocess.DEVNULL, timeout=2, text=True
        ).strip()
        if host:
            urls.append(f"http://{host}.local:{port}")
    except Exception:
        pass
    return urls


def main() -> None:
    parser = argparse.ArgumentParser(description="Mumbo Development Progress & Agent Web Dashboard")
    parser.add_argument(
        "--host",
        default=os.environ.get("MUMBO_DASHBOARD_HOST", "127.0.0.1"),
        help="Bind host (default: 127.0.0.1; use 0.0.0.0 for LAN access)",
    )
    parser.add_argument(
        "--port",
        type=int,
        default=int(os.environ.get("MUMBO_DASHBOARD_PORT", "8788")),
        help="Bind port (default: 8788)",
    )
    parser.add_argument(
        "--repo-dir",
        default=DEFAULT_REPO_DIR,
        help="Path to Mumbo git repository",
    )
    parser.add_argument(
        "--livekit-dir",
        default=os.environ.get("LIVEKIT_SRC_DIR", ""),
        help="Optional path to sibling LiveKit fork repository",
    )
    parser.add_argument(
        "--all-projects",
        action="store_true",
        help="Show all Antigravity conversations instead of scoping to Mumbo",
    )
    args = parser.parse_args()

    store = DashboardStore(
        repo_dir=args.repo_dir,
        livekit_dir=args.livekit_dir,
        all_projects=args.all_projects,
    )
    store.refresh_all_now(force=True)
    store.start_loops()

    server = ReuseThreadingHTTPServer((args.host, args.port), make_handler(store))
    print(f"Mumbo Dev Dashboard listening on {args.host}:{args.port}", flush=True)
    print(f"  Local: http://127.0.0.1:{args.port}", flush=True)
    if args.host in ("0.0.0.0", "::", ""):
        for url in _detect_lan_urls(args.port):
            print(f"  LAN:   {url}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        store.stop()
        server.server_close()


if __name__ == "__main__":
    main()
