"""Multi-toolchain system queue, local stack & MCP probes, stall checks, orphan worktrees, and RCA."""

from __future__ import annotations

from datetime import datetime, timezone
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import time
from typing import Any
import urllib.request

from .github_data import load_governance_module

BRAIN_DIR = Path.home() / ".gemini" / "antigravity" / "brain"

HEX_ID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
TASK_ID_RE = re.compile(r"^task-\d+$")
WORKTREE_HINT_RE = re.compile(r"/(?:mumbo-wt|worktrees/[^/]+)/([^/\s]+)")

LOCK_RE = re.compile(r"Blocking waiting for file lock", re.IGNORECASE)
ERROR_RE = re.compile(
    r"(?:error: could not compile|error: failed to build archive|"
    r"No space left on device|test result:\s*FAILED|error\[E\d+\]|"
    r"--- FAIL:|^FAIL\t|fatal error:|error TS\d+:)",
    re.IGNORECASE | re.MULTILINE,
)
HUNG_TEST_RE = re.compile(
    r"(?:test\s+(\S+)\s+)?has been running for over (\d+) seconds",
    re.IGNORECASE,
)

SEVERITY_RANK = {"critical": 0, "high": 1, "medium": 2}

LOCAL_STACK_SERVICES: list[dict[str, Any]] = [
    {"key": "mumbo_server", "name": "mumbo-server", "port": 8080, "kind": "http", "path": "/healthz", "desc": "Go 控制面 & /mcp"},
    {"key": "livekit", "name": "LiveKit SFU", "port": 7880, "kind": "tcp", "desc": "WebRTC 媒体面"},
    {"key": "redis", "name": "Redis 7", "port": 6379, "kind": "tcp", "desc": "SFU/控制面状态"},
    {"key": "admin_ui", "name": "Admin Panel", "port": 8090, "kind": "tcp", "desc": "运维管理面板 (#48)"},
    {"key": "mcp_apple", "name": "Apple MCP Bridge", "port": 8081, "kind": "tcp", "desc": "clients/apple debug"},
    {"key": "mcp_desktop", "name": "Desktop/Linux MCP", "port": 8082, "kind": "tcp", "desc": "mumbo-client-mcp"},
    {"key": "mcp_android", "name": "Android MCP Bridge", "port": 8083, "kind": "tcp", "desc": "adb forward 8083"},
]


def _iso_from_ts(ts: float) -> str:
    if not ts:
        return ""
    return datetime.fromtimestamp(ts, tz=timezone.utc).isoformat()


def _parse_iso(ts: str | None) -> float:
    if not ts:
        return 0.0
    try:
        return datetime.fromisoformat(str(ts).replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0


def _parse_etime(etime: str) -> int:
    s = (etime or "").strip()
    if not s:
        return 0
    days = 0
    if "-" in s:
        d_part, s = s.split("-", 1)
        try:
            days = int(d_part)
        except ValueError:
            days = 0
    parts = s.split(":")
    try:
        nums = [int(p) for p in parts]
    except ValueError:
        return 0
    if len(nums) == 2:
        return days * 86400 + nums[0] * 60 + nums[1]
    if len(nums) == 3:
        return days * 86400 + nums[0] * 3600 + nums[1] * 60 + nums[2]
    return days * 86400


def _shorten(text: str, limit: int = 160) -> str:
    cleaned = re.sub(r"\s+", " ", text or "").strip()
    if len(cleaned) <= limit:
        return cleaned
    return cleaned[: limit - 1] + "…"


def _fmt_dur(sec: int) -> str:
    s = max(0, int(sec or 0))
    if s < 60:
        return f"{s}秒"
    m, r = divmod(s, 60)
    if m < 60:
        return f"{m}分{r}秒" if r else f"{m}分"
    h, m2 = divmod(m, 60)
    return f"{h}小时{m2}分"


def classify_build_process(args: str) -> tuple[str, str] | None:
    """Classify a process command line into (toolchain, subcmd) for Mumbo stacks."""
    cmd = (args or "").strip()
    if not cmd or "dev-dashboard" in cmd or "grep " in cmd:
        return None

    m = re.search(r"(?:^|/)(?:go)\s+(test|build|vet|run)\b", cmd)
    if m:
        return "go", m.group(1)
    if re.search(r"(?:^|/)golangci-lint\b", cmd):
        return "go", "lint"

    m = re.search(r"(?:^|/)(?:swift)\s+(test|build|run|package)\b", cmd)
    if m:
        return "swift", m.group(1)
    if re.search(r"(?:^|/)(?:swiftc|xcodebuild)\b", cmd):
        return "swift", "compile"

    m = re.search(r"(?:^|/)cargo\s+([a-z-]+)\b", cmd)
    if m:
        return "rust", m.group(1)

    if re.search(r"(?:gradlew|gradle)\b", cmd):
        return "android", "gradle"

    m = re.search(r"(?:^|/)dotnet\s+(build|test|publish|run)\b", cmd)
    if m:
        return "windows", m.group(1)

    if re.search(r"(?:qa_real_user_gate\.py|qa_win_real_user\.py|mcp_agent_e2e\.py)\b", cmd):
        return "qa", "gate"

    if "package-macos-dmg.sh" in cmd:
        return "release", "dmg"

    if re.search(r"(?:^|/)node\s+--test\b", cmd):
        return "web", "test"
    if re.search(r"\b(?:tsc|vite)\b", cmd) and ("mumbo" in cmd or "web" in cmd or "admin" in cmd):
        return "web", "build"
    if re.search(r"(?:^|/)(?:npm|pnpm)\s+(?:test|run|build)\b", cmd) and "mumbo" in cmd:
        return "web", "npm"

    if "agent-flow.sh" in cmd or "validate_governance.py" in cmd:
        return "governance", "flow"
    if re.search(r"(?:^|/)gh\s+pr\s+(?:checks|merge|create)\b", cmd):
        return "governance", "gh-pr"

    return None


def parse_ps_output(ps_text: str) -> dict[str, Any]:
    build_procs: list[dict[str, Any]] = []
    by_toolchain: dict[str, int] = {}
    rustc_count = 0
    rustc_cpu_total = 0.0

    for line in (ps_text or "").splitlines()[1:]:
        parts = line.strip().split(None, 4)
        if len(parts) < 5:
            continue
        pid_s, pcpu_s, pmem_s, etime_s, args = parts
        try:
            pid = int(pid_s)
            pcpu = float(pcpu_s)
            pmem = float(pmem_s)
        except ValueError:
            continue
        if re.search(r"(?:^|/)rustc\s+", args):
            rustc_count += 1
            rustc_cpu_total += pcpu
            continue
        cls = classify_build_process(args)
        if cls is None:
            continue
        toolchain, subcmd = cls
        m_wt = WORKTREE_HINT_RE.search(args)
        by_toolchain[toolchain] = by_toolchain.get(toolchain, 0) + 1
        build_procs.append(
            {
                "pid": pid,
                "toolchain": toolchain,
                "subcmd": subcmd,
                "pcpu": pcpu,
                "pmem": pmem,
                "etime": etime_s,
                "elapsed_sec": _parse_etime(etime_s),
                "worktree_hint": m_wt.group(1) if m_wt else "",
                "cmd": _shorten(args, 180),
            }
        )

    build_procs.sort(key=lambda p: -p["elapsed_sec"])
    return {
        "build_procs": build_procs,
        "by_toolchain": by_toolchain,
        "rustc_count": rustc_count,
        "rustc_cpu_total": round(rustc_cpu_total, 1),
    }


def collect_system_queue(repo_dir: str) -> dict[str, Any]:
    now = time.time()
    cpu_cores = os.cpu_count() or 1
    try:
        load_1m, load_5m, load_15m = os.getloadavg()
    except Exception:
        load_1m = load_5m = load_15m = 0.0
    load_ratio = round(load_1m / cpu_cores, 2) if cpu_cores > 0 else 0.0

    disk_free_gb = 0.0
    disk_total_gb = 0.0
    disk_used_pct = 0.0
    try:
        du = shutil.disk_usage(repo_dir if os.path.isdir(repo_dir) else "/")
        disk_total_gb = round(du.total / (1024**3), 1)
        disk_free_gb = round(du.free / (1024**3), 1)
        disk_used_pct = round(((du.total - du.free) / du.total) * 100, 1) if du.total else 0.0
    except Exception:
        pass

    try:
        ps_out = subprocess.check_output(
            ["ps", "-eo", "pid,pcpu,pmem,etime,args"],
            stderr=subprocess.DEVNULL,
            timeout=3,
            text=True,
        )
    except Exception:
        ps_out = ""

    parsed = parse_ps_output(ps_out)
    return {
        "collected_at": _iso_from_ts(now),
        "cpu_cores": cpu_cores,
        "load_1m": round(load_1m, 2),
        "load_5m": round(load_5m, 2),
        "load_15m": round(load_15m, 2),
        "load_ratio": load_ratio,
        "disk_free_gb": disk_free_gb,
        "disk_total_gb": disk_total_gb,
        "disk_used_pct": disk_used_pct,
        **parsed,
    }


def _probe_tcp(port: int, timeout: float = 0.2) -> bool:
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=timeout):
            return True
    except OSError:
        return False


def _probe_http_health(port: int, path: str = "/healthz", timeout: float = 0.35) -> tuple[bool, str]:
    url = f"http://127.0.0.1:{port}{path}"
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            code = getattr(resp, "status", 200)
            return 200 <= code < 400, f"HTTP {code}"
    except Exception as exc:
        if _probe_tcp(port, timeout=0.15):
            return True, f"port open ({type(exc).__name__})"
        return False, "offline"


def inspect_livekit_fork(repo_dir: str, livekit_dir: str = "") -> dict[str, Any]:
    candidate = livekit_dir.strip() or os.environ.get("LIVEKIT_SRC_DIR", "").strip()
    if not candidate:
        candidate = str(Path(os.path.normpath(repo_dir)).parent / "livekit")
    p = Path(candidate)
    if not p.is_dir() or not (p / ".git").exists():
        return {
            "exists": False,
            "path": str(p),
            "ref": "",
            "branch": "",
            "clean": None,
            "dirty_count": 0,
        }
    ref = ""
    branch = ""
    dirty_count = 0
    clean = True
    try:
        ref = subprocess.check_output(
            ["git", "-C", str(p), "describe", "--tags", "--always"],
            stderr=subprocess.DEVNULL,
            timeout=2,
            text=True,
        ).strip()
    except Exception:
        pass
    try:
        branch = subprocess.check_output(
            ["git", "-C", str(p), "branch", "--show-current"],
            stderr=subprocess.DEVNULL,
            timeout=2,
            text=True,
        ).strip()
    except Exception:
        pass
    try:
        st = subprocess.check_output(
            ["git", "-C", str(p), "status", "--porcelain"],
            stderr=subprocess.DEVNULL,
            timeout=2,
            text=True,
        )
        dirty_count = sum(1 for ln in st.splitlines() if ln.strip())
        clean = dirty_count == 0
    except Exception:
        clean = None
    return {
        "exists": True,
        "path": p.name,
        "ref": ref,
        "branch": branch or "(detached)",
        "clean": clean,
        "dirty_count": dirty_count,
    }


def collect_local_stack(repo_dir: str, livekit_dir: str = "") -> dict[str, Any]:
    services: list[dict[str, Any]] = []
    for svc in LOCAL_STACK_SERVICES:
        if svc["kind"] == "http":
            up, detail = _probe_http_health(svc["port"], svc.get("path", "/healthz"))
        else:
            up = _probe_tcp(svc["port"])
            detail = "listening" if up else "offline"
        services.append(
            {
                "key": svc["key"],
                "name": svc["name"],
                "port": svc["port"],
                "desc": svc["desc"],
                "up": up,
                "detail": detail,
            }
        )
    return {
        "collected_at": _iso_from_ts(time.time()),
        "services": services,
        "up_count": sum(1 for s in services if s["up"]),
        "total_count": len(services),
        "livekit_fork": inspect_livekit_fork(repo_dir, livekit_dir=livekit_dir),
    }


def _fallback_evaluate_stall(payload: dict[str, Any]) -> dict[str, Any]:
    ownership = str(payload.get("ownership", "unclaimed"))
    if ownership == "other":
        return {
            "verdict": "OWNED_BY_OTHER",
            "can_takeover": False,
            "reasons": ["Issue belongs to another contributor."],
        }
    stale = float(payload.get("stale_minutes", 30))
    active: list[str] = []
    for proc in list(payload.get("active_processes") or []):
        active.append(f"Active process: {proc}")
    for pr in list(payload.get("open_prs") or []):
        if int(pr.get("pending_checks") or 0) > 0:
            active.append(f"PR #{pr.get('number')} has pending checks.")
        if str(pr.get("merge_state") or "") == "CLEAN":
            active.append(f"PR #{pr.get('number')} is CLEAN.")
        age = pr.get("updated_age_minutes")
        if age is not None and float(age) < stale:
            active.append(f"PR #{pr.get('number')} updated {float(age):.1f}m ago.")
    for label, key in (
        ("Worktree dirty edit", "worktree_dirty_age_minutes"),
        ("Latest commit", "latest_commit_age_minutes"),
        ("Issue activity", "latest_issue_activity_age_minutes"),
    ):
        val = payload.get(key)
        if val is not None and float(val) < stale:
            active.append(f"{label} {float(val):.1f}m ago (< {stale:.0f}m).")
    if active:
        return {"verdict": "ACTIVE", "can_takeover": False, "reasons": active}
    return {
        "verdict": "STALLED",
        "can_takeover": True,
        "reasons": [f"No activity within {stale:.0f}m threshold."],
    }


def evaluate_self_issues_stall(
    my_issues: list[dict[str, Any]],
    open_prs: list[dict[str, Any]],
    worktrees: list[dict[str, Any]],
    agents: list[dict[str, Any]],
    repo_dir: str = "",
    stale_minutes: float = 30.0,
    now_ts: float | None = None,
) -> list[dict[str, Any]]:
    now = now_ts if now_ts is not None else time.time()
    gov = load_governance_module(repo_dir) if repo_dir else None
    evaluator = getattr(gov, "evaluate_stall_status", _fallback_evaluate_stall)

    prs_by_issue: dict[int, list[dict[str, Any]]] = {}
    for pr in open_prs:
        for num in pr.get("linked_issues") or []:
            prs_by_issue.setdefault(int(num), []).append(pr)

    wts_by_issue: dict[int, list[dict[str, Any]]] = {}
    for wt in worktrees:
        for num in wt.get("issues") or []:
            wts_by_issue.setdefault(int(num), []).append(wt)

    running_agents_by_issue: dict[int, list[str]] = {}
    for a in agents:
        if a.get("is_self") or not a.get("is_running"):
            continue
        for num in a.get("issues") or []:
            running_agents_by_issue.setdefault(int(num), []).append(
                f"agent:{a.get('short_id', '')} ({a.get('title', '')[:30]})"
            )

    for iss in my_issues:
        num = int(iss["number"])
        upd_ts = _parse_iso(iss.get("updated_at"))
        issue_age = round(max(0.0, (now - upd_ts) / 60.0), 1) if upd_ts else None

        pr_payloads: list[dict[str, Any]] = []
        for pr in prs_by_issue.get(num, []):
            p_upd = _parse_iso(pr.get("updated_at"))
            ci = pr.get("ci") or {}
            pr_payloads.append(
                {
                    "number": pr["number"],
                    "pending_checks": int(ci.get("pending") or 0),
                    "merge_state": str(pr.get("merge_state") or ""),
                    "updated_age_minutes": round(max(0.0, (now - p_upd) / 60.0), 1)
                    if p_upd
                    else None,
                }
            )

        matched_wts = wts_by_issue.get(num, [])
        dirty_ages = [
            float(w["dirty_age_minutes"])
            for w in matched_wts
            if w.get("dirty_age_minutes") is not None
        ]
        commit_ages = [
            float(w["commit_age_minutes"])
            for w in matched_wts
            if w.get("commit_age_minutes") is not None
        ]

        payload = {
            "issue": num,
            "ownership": "self",
            "other_owners": [],
            "stale_minutes": stale_minutes,
            "latest_issue_activity_age_minutes": issue_age,
            "open_prs": pr_payloads,
            "worktree_dirty_age_minutes": min(dirty_ages) if dirty_ages else None,
            "latest_commit_age_minutes": min(commit_ages) if commit_ages else None,
            "active_processes": running_agents_by_issue.get(num, []),
        }
        ev = evaluator(payload)
        iss["stall_verdict"] = str(ev.get("verdict") or "ACTIVE")
        iss["stall_reasons"] = list(ev.get("reasons") or [])
    return my_issues


def detect_orphan_worktrees(
    worktrees: list[dict[str, Any]],
    issues_by_num: dict[int, dict[str, Any]],
    merged_prs: list[dict[str, Any]],
    open_prs: list[dict[str, Any]],
    sys_queue: dict[str, Any],
) -> list[dict[str, Any]]:
    merged_by_branch = {
        str(p.get("head_branch") or ""): p
        for p in merged_prs
        if p.get("head_branch")
    }
    open_branches = {str(p.get("head_branch") or "") for p in open_prs if p.get("head_branch")}
    active_wt_hints = {
        str(p.get("worktree_hint") or "")
        for p in (sys_queue.get("build_procs") or [])
        if p.get("worktree_hint")
    }

    orphans: list[dict[str, Any]] = []
    for wt in worktrees:
        name = str(wt.get("name") or "")
        br = str(wt.get("branch") or "")
        if not name or name in active_wt_hints:
            continue
        if br and br in open_branches:
            continue
        matched_merged = merged_by_branch.get(br) if br else None
        wt_issues = [int(n) for n in (wt.get("issues") or [])]
        known_issues = [issues_by_num[n] for n in wt_issues if n in issues_by_num]
        all_closed = bool(known_issues) and all(i.get("state") == "CLOSED" for i in known_issues)

        if matched_merged or all_closed:
            pr_num = matched_merged["number"] if matched_merged else None
            path = str(wt.get("path") or "")
            cleanup_cmd = (
                f"scripts/agent-flow.sh cleanup {pr_num} {path}"
                if pr_num
                else f"git worktree remove {path}"
            )
            reason = (
                f"分支对应 PR #{pr_num} 已合入"
                if pr_num
                else f"关联 Issue {', '.join(f'#{n}' for n in wt_issues)} 已关闭"
            )
            orphans.append(
                {
                    "name": name,
                    "path": path,
                    "branch": br,
                    "issues": wt_issues,
                    "merged_pr": pr_num,
                    "dirty_count": int(wt.get("dirty_count") or 0),
                    "reason": reason,
                    "cleanup_cmd": cleanup_cmd,
                }
            )
    return orphans


def read_task_log(conv_id: str, task_id: str, max_bytes: int = 16384) -> dict[str, Any] | None:
    if not HEX_ID_RE.match(conv_id or "") or not TASK_ID_RE.match(task_id or ""):
        return None
    log_path = BRAIN_DIR / conv_id / ".system_generated" / "tasks" / f"{task_id}.log"
    if not log_path.is_file():
        return None
    try:
        st = log_path.stat()
        with log_path.open("rb") as f:
            if st.st_size > max_bytes:
                f.seek(st.st_size - max_bytes)
                raw = f.read(max_bytes)
                truncated = True
            else:
                raw = f.read()
                truncated = False
        text = raw.decode("utf-8", errors="replace")
    except Exception:
        return None

    return {
        "conv_id": conv_id,
        "task_id": task_id,
        "size_bytes": st.st_size,
        "truncated": truncated,
        "mtime_iso": _iso_from_ts(st.st_mtime),
        "tail_text": text,
        "has_lock": bool(LOCK_RE.search(text)),
        "has_error": bool(ERROR_RE.search(text)),
        "has_hung_test": bool(HUNG_TEST_RE.search(text)),
    }


def _agent_ref(a: dict[str, Any]) -> dict[str, Any]:
    return {"id": a["id"], "short_id": a["short_id"], "title": a["title"]}


def _task_log_action(owner_id: str, task_id: str, label: str = "查看实时日志", title: str = "") -> dict[str, Any]:
    return {
        "label": label,
        "kind": "task_log",
        "conv_id": owner_id,
        "task_id": task_id,
        "title": title or task_id,
    }


def _drawer_action(conv_id: str, label: str = "查看详情", focus_section: str = "") -> dict[str, Any]:
    act: dict[str, Any] = {"label": label, "kind": "drawer", "conv_id": conv_id}
    if focus_section:
        act["focus_section"] = focus_section
    return act


def _url_action(url: str, label: str) -> dict[str, Any]:
    return {"label": label, "kind": "url", "url": url}


def _tab_action(tab: str, label: str, anchor: str = "") -> dict[str, Any]:
    return {"label": label, "kind": "tab", "tab": tab, "anchor": anchor}


def _copy_action(cmd: str, label: str = "复制命令") -> dict[str, Any]:
    return {"label": label, "kind": "copy", "cmd": cmd}


def _match_agents_for_pr(pr: dict[str, Any], agents: list[dict[str, Any]]) -> list[dict[str, Any]]:
    br = pr.get("head_branch") or ""
    pr_issues = set(pr.get("linked_issues") or [])
    matched: list[dict[str, Any]] = []
    for a in agents:
        if a.get("is_self"):
            continue
        if br and any((w.get("branch") or "") == br for w in (a.get("worktrees") or [])):
            matched.append(a)
        elif pr_issues and pr_issues.intersection(a.get("issues") or []):
            matched.append(a)
    return matched


def collect_repo_quality(repo_dir: str, preview_asset_iso: str = "") -> dict[str, Any]:
    """Read-only scan of git velocity, Apple-First UI reference kits, and QA/E2E suites."""
    root = Path(repo_dir)
    head_sha = ""
    head_subject = ""
    head_at = ""
    commits_24h = 0
    commits_7d = 0
    commits_since_preview: int | None = None

    if (root / ".git").exists():
        try:
            out = subprocess.check_output(
                ["git", "-C", str(root), "log", "-1", "--format=%h|%cI|%s"],
                stderr=subprocess.DEVNULL,
                timeout=3,
                text=True,
            ).strip()
            parts = out.split("|", 2)
            if len(parts) == 3:
                head_sha, head_at, head_subject = parts[0], parts[1], _shorten(parts[2], 120)
        except Exception:
            pass
        for label, since in (("24h", "24 hours ago"), ("7d", "7 days ago")):
            try:
                cnt = subprocess.check_output(
                    ["git", "-C", str(root), "rev-list", "--count", f"--since={since}", "HEAD"],
                    stderr=subprocess.DEVNULL,
                    timeout=3,
                    text=True,
                ).strip()
                if label == "24h":
                    commits_24h = int(cnt or 0)
                else:
                    commits_7d = int(cnt or 0)
            except Exception:
                pass
        if preview_asset_iso:
            try:
                cnt = subprocess.check_output(
                    ["git", "-C", str(root), "rev-list", "--count", f"--since={preview_asset_iso}", "HEAD"],
                    stderr=subprocess.DEVNULL,
                    timeout=3,
                    text=True,
                ).strip()
                commits_since_preview = int(cnt or 0)
            except Exception:
                commits_since_preview = None

    # UI reference kits (docs/ui-reference/*)
    ui_root = root / "docs" / "ui-reference"
    kits: list[dict[str, Any]] = []
    total_shots = 0
    if ui_root.is_dir():
        for entry in sorted(ui_root.iterdir()):
            if not entry.is_dir() or entry.name.startswith("."):
                continue
            shots_dir = entry / "screenshots"
            pngs = sorted(shots_dir.rglob("*.png")) if shots_dir.is_dir() else []
            light_n = sum(1 for p in pngs if "light" in p.name.lower())
            dark_n = sum(1 for p in pngs if "dark" in p.name.lower())
            spec_docs = len(list(entry.glob("*.md")))
            latest_mtime = 0.0
            for candidate in list(entry.glob("*.md")) + pngs:
                try:
                    latest_mtime = max(latest_mtime, candidate.stat().st_mtime)
                except OSError:
                    pass
            total_shots += len(pngs)
            kits.append(
                {
                    "slug": entry.name,
                    "has_readme": (entry / "README.md").is_file(),
                    "spec_docs": spec_docs,
                    "screenshots_total": len(pngs),
                    "screenshots_light": light_n,
                    "screenshots_dark": dark_n,
                    "updated_at": _iso_from_ts(latest_mtime) if latest_mtime else "",
                }
            )
    kits.sort(key=lambda k: (-k["screenshots_total"], k["slug"]))

    # QA & MCP verification suites inventory
    suite_defs = [
        {
            "key": "real_user_gate",
            "name": "5-Gate 真人发布门禁 (Offline)",
            "file": "scripts/test_qa_real_user_gate.py",
            "cmd": "make test-real-user-gate",
            "desc": "校验 Launch / SSE / Presence / Audio / LiveKit 门禁逻辑",
        },
        {
            "key": "real_user_live",
            "name": "5-Gate 真人发布门禁 (Local Stack)",
            "file": "scripts/qa_real_user_gate.py",
            "cmd": "python3 -B scripts/qa_real_user_gate.py --server-url http://127.0.0.1:8080 --livekit-url http://127.0.0.1:7880 --skip-release-binaries",
            "desc": "对运行中控制面与 LiveKit SFU 执行 Tier A/B 实时门禁",
        },
        {
            "key": "win_qa",
            "name": "Windows 双客户端真人探测",
            "file": "scripts/qa_win_real_user.py",
            "cmd": "python3 -B scripts/qa_win_real_user.py --help",
            "desc": "W-U0..W-U3 & W-M1 远端 WinUI 3 双端实时探测",
        },
        {
            "key": "mcp_e2e",
            "name": "AI-Agent MCP E2E 全功能测试",
            "file": "scripts/mcp_agent_e2e.py",
            "cmd": "make test-mcp-agent",
            "desc": "验证控制面与多端 MCP 契约与核心调用链路",
        },
        {
            "key": "all_tests",
            "name": "全栈联合测试",
            "file": "Makefile",
            "cmd": "make test-all",
            "desc": "server + admin + apple + core + governance + mcp-agent",
        },
    ]
    qa_suites = [
        {**s, "present": (root / s["file"]).is_file()}
        for s in suite_defs
    ]

    return {
        "collected_at": _iso_from_ts(time.time()),
        "git": {
            "head_sha": head_sha,
            "head_subject": head_subject,
            "head_at": head_at,
            "commits_24h": commits_24h,
            "commits_7d": commits_7d,
            "commits_since_preview": commits_since_preview,
        },
        "ui_reference": {
            "kit_count": len(kits),
            "kits_with_screenshots": sum(1 for k in kits if k["screenshots_total"] > 0),
            "total_screenshots": total_shots,
            "kits": kits,
        },
        "qa_suites": qa_suites,
    }


def analyze_root_causes(
    agents: list[dict[str, Any]],
    open_prs: list[dict[str, Any]],
    gh_runs: list[dict[str, Any]],
    sys_queue: dict[str, Any],
    my_issues: list[dict[str, Any]] | None = None,
    orphan_worktrees: list[dict[str, Any]] | None = None,
    remaining_issues: list[dict[str, Any]] | None = None,
    me: str = "HOTXIANG",
    now_ts: float | None = None,
    release_status: dict[str, Any] | None = None,
    repo_quality: dict[str, Any] | None = None,
    remaining_claimable: int | None = None,
) -> tuple[dict[str, Any], dict[str, dict[str, Any]]]:
    now = now_ts if now_ts is not None else time.time()
    items: list[dict[str, Any]] = []
    active_agents = [a for a in agents if a.get("is_active") and not a.get("is_self")]

    cpu_cores = sys_queue.get("cpu_cores") or 1
    load_1m = float(sys_queue.get("load_1m") or 0.0)
    load_ratio = float(sys_queue.get("load_ratio") or 0.0)
    build_procs = sys_queue.get("build_procs") or []
    by_tc = sys_queue.get("by_toolchain") or {}
    rustc_count = int(sys_queue.get("rustc_count") or 0)
    disk_free_gb = float(sys_queue.get("disk_free_gb") or 999.0)

    worker_entries: list[tuple[dict[str, Any], str, str, dict[str, Any]]] = []
    build_storm_agents: dict[str, dict[str, Any]] = {}
    for a in active_agents:
        p_st = a.get("stage") or {}
        if p_st.get("substage") == "bg_task" or p_st.get("stage") in (
            "compile",
            "test",
            "pr_ci_merge",
            "ai_thinking",
        ):
            worker_entries.append((a, "coordinator" if a.get("is_swarm") else "主会话", a["id"], p_st))
        for w in a.get("workers") or []:
            if w.get("killed") or w.get("name") == "monitor":
                continue
            worker_entries.append((a, w["name"], w.get("conversation_id") or a["id"], w.get("stage") or {}))
        for s in a.get("subagents") or []:
            if s.get("killed"):
                continue
            worker_entries.append((a, s["name"], s.get("conversation_id") or a["id"], s.get("stage") or {}))

    for parent, _name, _cid, st in worker_entries:
        if st.get("substage") == "bg_task" and st.get("stage") in ("compile", "test", "pr_ci_merge"):
            build_storm_agents[parent["id"]] = parent

    # 1. Disk low (tuned thresholds for modern macOS SSDs)
    if disk_free_gb < 30:
        items.append(
            {
                "id": "disk_low",
                "category": "disk_low",
                "severity": "critical" if disk_free_gb < 15 else "high",
                "title": f"本机磁盘剩余空间偏低（仅 {disk_free_gb:.1f} GB）",
                "summary": f"已用 {sys_queue.get('disk_used_pct', 0)}%，Go/Rust/Swift 多端构建缓存易触发写入失败。",
                "evidence": f"可用 {disk_free_gb:.1f} GB / 总计 {sys_queue.get('disk_total_gb', 0):.1f} GB",
                "chain": ["多工具链 target/.build 增长", "磁盘余量低于阈值", "可能导致链接/归档失败"],
                "elapsed_sec": 0,
                "started_at": sys_queue.get("collected_at", ""),
                "affected_agents": [],
                "actions": [_tab_action("rca", "查看系统健康", "liveQueuePanel")],
            }
        )

    # 2. Multi-toolchain CPU / Build storm
    heavy_builds = [p for p in build_procs if p.get("toolchain") in ("go", "swift", "rust", "android", "web")]
    if load_ratio >= 2.0 or len(heavy_builds) >= 5:
        tc_desc = " · ".join(f"{k}={v}" for k, v in sorted(by_tc.items())) or f"builds={len(heavy_builds)}"
        max_el = max((int(p.get("elapsed_sec") or 0) for p in heavy_builds), default=0)
        items.append(
            {
                "id": "cpu_build_storm",
                "category": "cpu_build_storm",
                "severity": "critical" if (load_ratio >= 4.0 or len(heavy_builds) >= 8) else "high",
                "title": f"多工具链编译并发过载（负载 {load_1m:.1f} / {cpu_cores} 核，{load_ratio:.1f}x）",
                "summary": f"本机同时运行 {len(heavy_builds)} 个构建/测试进程（{tc_desc}，rustc={rustc_count}）。",
                "evidence": f"load={load_1m:.2f}/{sys_queue.get('load_5m',0):.2f} · {tc_desc} · rustc={rustc_count}",
                "chain": [f"{len(heavy_builds)} 个跨语言构建并发", f"CPU 负载升至 {load_ratio:.1f}x 核心数", "各端测试与编译耗时显著拉长"],
                "elapsed_sec": max_el,
                "started_at": "",
                "affected_agents": [_agent_ref(a) for a in build_storm_agents.values()][:10],
                "actions": [_tab_action("rca", "查看并发队列", "liveQueuePanel")],
            }
        )

    # 3. Cargo lock / hung test / build error
    for parent, name, cid, st in worker_entries:
        if st.get("substage") != "bg_task":
            continue
        if st.get("log_has_lock"):
            acts = []
            if st.get("task_id") and st.get("task_owner_id"):
                acts.append(_task_log_action(st["task_owner_id"], st["task_id"], "查看锁等待日志", f"{parent['title']} · {name}"))
            acts.append(_drawer_action(cid, f"查看 {name}"))
            items.append(
                {
                    "id": f"lock:{cid}",
                    "category": "cargo_file_lock",
                    "severity": "high",
                    "title": f"Cargo 文件锁等待：{parent['title']} · {name}",
                    "summary": "Rust 构建正在等待另一个 cargo 进程释放锁。",
                    "evidence": st.get("log_error_line") or "Blocking waiting for file lock",
                    "chain": [f"{name} 发起 cargo 构建", "命中文件锁争抢", "排队等待锁释放"],
                    "elapsed_sec": int(st.get("elapsed_sec") or 0),
                    "started_at": st.get("started_at", ""),
                    "affected_agents": [_agent_ref(parent)],
                    "actions": acts,
                }
            )
        if st.get("log_has_hung_test"):
            acts = []
            if st.get("task_id") and st.get("task_owner_id"):
                acts.append(_task_log_action(st["task_owner_id"], st["task_id"], "查看单测日志", f"{parent['title']} · {name}"))
            acts.append(_drawer_action(cid, f"查看 {name}"))
            items.append(
                {
                    "id": f"hung_test:{cid}",
                    "category": "hung_test",
                    "severity": "high",
                    "title": f"单测疑似卡死：{parent['title']} · {name}",
                    "summary": "测试输出提示有用例运行超过 60 秒。",
                    "evidence": st.get("log_error_line") or st.get("detail") or "",
                    "chain": [f"{name} 运行测试", "触发 >60s 未完成告警", "可能存在死锁或 CPU 饥饿"],
                    "elapsed_sec": int(st.get("elapsed_sec") or 0),
                    "started_at": st.get("started_at", ""),
                    "affected_agents": [_agent_ref(parent)],
                    "actions": acts,
                }
            )
        if st.get("log_has_error"):
            acts = []
            if st.get("task_id") and st.get("task_owner_id"):
                acts.append(_task_log_action(st["task_owner_id"], st["task_id"], "查看报错日志", f"{parent['title']} · {name}"))
            acts.append(_drawer_action(cid, f"查看 {name}"))
            items.append(
                {
                    "id": f"build_err:{cid}",
                    "category": "build_test_error",
                    "severity": "critical",
                    "title": f"本地编译/测试报错：{parent['title']} · {name}",
                    "summary": "后台任务日志已捕获编译或测试失败。",
                    "evidence": st.get("log_error_line") or st.get("detail") or "",
                    "chain": [f"{name} 执行验证", "捕获 error / FAIL", "修复后才能提交或通过 CI"],
                    "elapsed_sec": int(st.get("elapsed_sec") or 0),
                    "started_at": st.get("started_at", ""),
                    "affected_agents": [_agent_ref(parent)],
                    "actions": acts,
                }
            )

    # 4. PR Governance / Module CI / Merge Conflict / Ready without Auto-Merge
    for pr in open_prs:
        if not pr.get("is_mine"):
            continue
        ci = pr.get("ci") or {}
        st_name = ci.get("state")
        matched_agents = _match_agents_for_pr(pr, agents)
        aff = [_agent_ref(a) for a in matched_agents[:4]]
        actions = [_url_action(pr["url"], f"打开 PR #{pr['number']}")]
        if matched_agents:
            actions.append(_drawer_action(matched_agents[0]["id"], "查看关联会话"))

        if pr.get("merge_state") == "DIRTY":
            items.append(
                {
                    "id": f"pr_dirty:{pr['number']}",
                    "category": "pr_conflict_dirty",
                    "severity": "critical",
                    "title": f"PR #{pr['number']} 与 main 存在代码冲突（DIRTY）",
                    "summary": pr.get("title", ""),
                    "evidence": f"分支 {pr.get('head_branch','')} · mergeStateStatus=DIRTY",
                    "chain": ["main 已前进并修改同一文件", "PR mergeStateStatus=DIRTY", "需合并最新 origin/main 并重新通过 CI"],
                    "elapsed_sec": 0,
                    "started_at": pr.get("updated_at", ""),
                    "affected_agents": aff,
                    "actions": actions,
                }
            )

        if st_name == "failure":
            failed_links = ci.get("failed_check_links") or []
            if failed_links and failed_links[0].get("url"):
                actions.insert(0, _url_action(failed_links[0]["url"], "直达失败 CI"))
            completed_at = ci.get("completed_at") or pr.get("updated_at") or ""
            el = max(0, int(now - _parse_iso(completed_at))) if completed_at else 0
            fnames = ", ".join((ci.get("failed_checks") or [])[:3])
            is_gov = bool(ci.get("governance_failed") or ci.get("hygiene_failed"))
            items.append(
                {
                    "id": f"ci_fail:{pr['number']}",
                    "category": "pr_governance_failed" if is_gov else "ci_failed",
                    "severity": "critical",
                    "title": (
                        f"PR #{pr['number']} 治理/规范校验失败"
                        if is_gov
                        else f"PR #{pr['number']} CI 检查失败阻塞合入"
                    ),
                    "summary": pr.get("title", ""),
                    "evidence": f"失败检查：{fnames or '未知'}（已阻塞 {_fmt_dur(el)}）",
                    "chain": [
                        f"PR #{pr['number']} ({pr.get('head_branch','')})",
                        f"校验失败: {fnames or 'check failed'}",
                        "CI Gate 未通过，自动合入已阻塞",
                    ],
                    "elapsed_sec": el,
                    "started_at": completed_at,
                    "affected_agents": aff,
                    "actions": actions,
                }
            )
        elif st_name == "success" and not pr.get("is_draft") and not pr.get("auto_merge_enabled"):
            completed_at = ci.get("completed_at") or pr.get("updated_at") or ""
            el = max(0, int(now - _parse_iso(completed_at))) if completed_at else 0
            reason = "带有 do-not-merge/status:blocked 标签" if pr.get("do_not_merge") else "未开启 auto-merge"
            items.append(
                {
                    "id": f"pr_no_am:{pr['number']}",
                    "category": "pr_ready_no_automerge",
                    "severity": "high" if el >= 600 else "medium",
                    "title": f"PR #{pr['number']} CI 全绿但未自动合入（{reason}）",
                    "summary": pr.get("title", ""),
                    "evidence": f"分支 {pr.get('head_branch','')} · mergeState={pr.get('merge_state','')} · auto_merge=false",
                    "chain": [f"PR #{pr['number']} 检查全绿", reason, "停留在人工确认/待合入状态"],
                    "elapsed_sec": el,
                    "started_at": completed_at,
                    "affected_agents": aff,
                    "actions": actions,
                }
            )
        elif st_name == "pending":
            el = int(ci.get("elapsed_sec") or 0)
            if el >= 300:
                pending_links = ci.get("pending_check_links") or []
                if pending_links and pending_links[0].get("url"):
                    actions.insert(0, _url_action(pending_links[0]["url"], "查看运行中 CI"))
                items.append(
                    {
                        "id": f"ci_pending:{pr['number']}",
                        "category": "ci_queue",
                        "severity": "medium",
                        "title": f"PR #{pr['number']} CI 耗时较长（已跑 {_fmt_dur(el)}）",
                        "summary": pr.get("title", ""),
                        "evidence": f"待完成：{', '.join((ci.get('pending_checks') or [])[:3])}",
                        "chain": [f"PR #{pr['number']} 等待 GitHub Actions", f"{ci.get('pending', 0)} 项检查进行中", "通过后触发 squash auto-merge"],
                        "elapsed_sec": el,
                        "started_at": ci.get("started_at", ""),
                        "affected_agents": aff,
                        "actions": actions,
                    }
                )

    # 5. GitHub Actions queued runs
    queued_runs = [r for r in gh_runs if r.get("status") == "queued"]
    if queued_runs:
        first_q = queued_runs[0]
        el = max(0, int(now - _parse_iso(first_q.get("createdAt")))) if first_q.get("createdAt") else 0
        acts = [_url_action(first_q["url"], "打开排队 Run")] if first_q.get("url") else []
        acts.append(_tab_action("rca", "查看 CI 队列", "liveQueuePanel"))
        items.append(
            {
                "id": "gh_actions_queue",
                "category": "ci_queue",
                "severity": "high" if len(queued_runs) >= 3 else "medium",
                "title": f"GitHub Actions 存在 {len(queued_runs)} 个排队任务",
                "summary": f"最新排队：{first_q.get('workflowName','')} / {first_q.get('headBranch','')}",
                "evidence": f"queued={len(queued_runs)} · in_progress={sum(1 for r in gh_runs if r.get('status') == 'in_progress')}",
                "chain": [f"{len(queued_runs)} 个 Workflow 处于 queued", "等待 Runner 调度", "拉长 PR 反馈与自动合入周期"],
                "elapsed_sec": el,
                "started_at": first_q.get("createdAt", ""),
                "affected_agents": [],
                "actions": acts,
            }
        )

    # 6. Stalled self-owned issues
    for iss in my_issues or []:
        if iss.get("stall_verdict") == "STALLED":
            cmd = f"scripts/agent-flow.sh inspect {iss['number']} --owner {me}"
            upd_ts = _parse_iso(iss.get("updated_at"))
            el = max(0, int(now - upd_ts)) if upd_ts else 0
            items.append(
                {
                    "id": f"stalled_issue:{iss['number']}",
                    "category": "stalled_self_issue",
                    "severity": "high",
                    "title": f"我方认领 Issue #{iss['number']} 疑似卡死（STALLED）",
                    "summary": iss.get("title", ""),
                    "evidence": "; ".join((iss.get("stall_reasons") or [])[:2]),
                    "chain": [f"带有 {me} 与 status:in-progress", ">30m 无活跃进程/CI/提交", "建议先 inspect 再决定 takeover 或释放"],
                    "elapsed_sec": el,
                    "started_at": iss.get("updated_at", ""),
                    "affected_agents": [],
                    "actions": [
                        _url_action(iss.get("url", ""), f"打开 #{iss['number']}"),
                        _copy_action(cmd, "复制 inspect 命令"),
                    ],
                }
            )

    # 7. Orphan post-merge worktrees
    if orphan_worktrees:
        sample = orphan_worktrees[:3]
        names = ", ".join(o["name"] for o in sample)
        items.append(
            {
                "id": "orphan_worktrees",
                "category": "orphan_worktree",
                "severity": "medium",
                "title": f"发现 {len(orphan_worktrees)} 个待清理的已合入/已关单 Worktree",
                "summary": f"例如：{names}{'…' if len(orphan_worktrees) > 3 else ''}",
                "evidence": f"orphan_count={len(orphan_worktrees)}",
                "chain": ["关联 PR 已合入或 Issue 已关闭", "本地 worktree 未清理", "占用磁盘并干扰巡检"],
                "elapsed_sec": 0,
                "started_at": "",
                "affected_agents": [],
                "actions": [
                    _tab_action("agents", "查看待清理列表", "orphanWtPanel"),
                    _copy_action(sample[0]["cleanup_cmd"], f"复制清理 {sample[0]['name'][:18]}"),
                ],
            }
        )

    # 8. Needs-spec backlog notice
    needs_spec = [i for i in (remaining_issues or []) if i.get("backlog_bucket") == "needs_spec"]
    if len(needs_spec) >= 3:
        items.append(
            {
                "id": "needs_spec_backlog",
                "category": "needs_spec_backlog",
                "severity": "medium",
                "title": f"存在 {len(needs_spec)} 个待补规范 Issue（status:needs-spec）",
                "summary": "未通过 issue-readiness.yml 零上下文可执行检查，需补充代码入口/验收标准/验证命令。",
                "evidence": "样例：" + ", ".join(f"#{i['number']}" for i in needs_spec[:6]),
                "chain": ["缺少必要规范章节", "被打上 status:needs-spec", "冷启动 Agent 无法直接认领"],
                "elapsed_sec": 0,
                "started_at": "",
                "affected_agents": [],
                "actions": [_tab_action("remaining", "筛选待补规范 Issue")],
            }
        )

    # 8b. Rolling Preview release drift / failure
    rel_runs = (release_status or {}).get("release_runs") or []
    rel_in_flight = any(r.get("status") in ("in_progress", "queued") for r in rel_runs)
    if rel_runs and rel_runs[0].get("status") == "completed" and rel_runs[0].get("conclusion") == "failure":
        fr = rel_runs[0]
        items.append(
            {
                "id": f"release_failed:{fr.get('id', '')}",
                "category": "release_workflow_failed",
                "severity": "high",
                "title": f"发版流水线失败：{fr.get('workflow', 'Release')}",
                "summary": f"分支 {fr.get('branch', 'main')} 最新发版运行失败，preview 产物可能未更新。",
                "evidence": f"workflow={fr.get('workflow', '')} · conclusion=failure",
                "chain": ["触发 Rolling Preview / Release", "构建或上传阶段失败", "需修复后重新发布"],
                "elapsed_sec": 0,
                "started_at": fr.get("updated_at", ""),
                "affected_agents": [],
                "actions": [_url_action(fr.get("url", ""), "打开失败 Run")] if fr.get("url") else [],
            }
        )
    behind = ((repo_quality or {}).get("git") or {}).get("commits_since_preview")
    if behind is not None and behind >= 10 and not rel_in_flight:
        items.append(
            {
                "id": "preview_release_stale",
                "category": "preview_release_stale",
                "severity": "medium",
                "title": f"Rolling Preview 产物落后 main {behind} 个提交",
                "summary": "建议在关键修复合入后手动触发 Rolling Preview Release，供真人测试使用最新产物。",
                "evidence": f"commits_since_preview={behind}",
                "chain": [f"main 已合入 {behind} 个新提交", "无运行中的发版流水线", "preview 资产待刷新"],
                "elapsed_sec": 0,
                "started_at": "",
                "affected_agents": [],
                "actions": [_tab_action("projects", "查看发版产物", "releasePanel")],
            }
        )

    # 9. Swarm handoff stalls & slow AI thinking
    for a in active_agents:
        sw = a.get("swarm")
        if not sw:
            continue
        non_mon_alive = [w for w in (sw.get("workers") or []) if not w.get("killed") and w.get("name") != "monitor"]
        last_act_ts = _parse_iso(a.get("last_activity_iso"))
        if not non_mon_alive and last_act_ts and (now - last_act_ts) > 1800:
            continue
        stall = sw.get("stall_info") or {}
        target_name = ""
        from_name = ""
        evidence = ""
        elapsed = 0
        if stall.get("latest_stall"):
            ls = stall["latest_stall"]
            target_name = ls.get("target") or ""
            from_name = "monitor"
            evidence = ls.get("text") or ""
            elapsed = int(ls.get("elapsed_sec") or 0)
        elif stall.get("unanswered_mentions"):
            um = stall["unanswered_mentions"][0]
            if int(um.get("elapsed_sec") or 0) >= 300:
                target_name = um.get("to") or ""
                from_name = um.get("from") or ""
                evidence = f"#{um.get('seq')} {from_name} → @{target_name}: {um.get('text','')}"
                elapsed = int(um.get("elapsed_sec") or 0)
        if evidence and elapsed >= 180:
            # Avoid noisy high alerts when an idle coordinator simply has 0 claimable tasks left
            if not non_mon_alive and target_name == "coordinator" and remaining_claimable == 0:
                sev = "medium"
            else:
                sev = "high" if elapsed >= 600 else "medium"
            target_cid = a["id"]
            if target_name and target_name != "coordinator":
                tw = next((w for w in (sw.get("workers") or []) if w.get("name") == target_name), None)
                if tw and tw.get("conversation_id"):
                    target_cid = tw["conversation_id"]
            items.append(
                {
                    "id": f"swarm_stall:{a['id']}",
                    "category": "swarm_stall",
                    "severity": sev,
                    "title": f"Swarm 交接停滞：{a['title']}（等 @{target_name or '成员'}）",
                    "summary": f"超过 {_fmt_dur(elapsed)} 未在 Board 看到响应。",
                    "evidence": evidence,
                    "chain": [f"{from_name or '协作方'} @ {target_name or '成员'}", f"已等待 {_fmt_dur(elapsed)} 无回复", "协作链阻塞在交接环节"],
                    "elapsed_sec": elapsed,
                    "started_at": "",
                    "affected_agents": [_agent_ref(a)],
                    "actions": [
                        _drawer_action(target_cid, f"查看 {target_name or '目标'}"),
                        _drawer_action(a["id"], "查看 Swarm Board", focus_section="board"),
                    ],
                }
            )

    for parent, name, cid, st in worker_entries:
        if st.get("stage") == "ai_thinking" and st.get("substage") != "idle":
            el = int(st.get("elapsed_sec") or 0)
            if el >= 180:
                items.append(
                    {
                        "id": f"ai_slow:{cid}",
                        "category": "ai_thinking_slow",
                        "severity": "medium",
                        "title": f"AI 思考/输出耗时较长：{parent['title']} · {name}",
                        "summary": f"当前单轮已持续 {_fmt_dur(el)}。",
                        "evidence": st.get("detail") or "LLM thinking",
                        "chain": [f"{name} 处于 AI 思考阶段", f"持续 {_fmt_dur(el)}", "可能为长上下文或工具等待"],
                        "elapsed_sec": el,
                        "started_at": st.get("started_at", ""),
                        "affected_agents": [_agent_ref(parent)],
                        "actions": [_drawer_action(cid, f"查看 {name}")],
                    }
                )

    items.sort(key=lambda it: (SEVERITY_RANK.get(it["severity"], 9), -int(it.get("elapsed_sec") or 0)))

    per_agent: dict[str, dict[str, Any]] = {}
    for it in items:
        for aff in it.get("affected_agents") or []:
            aid = aff["id"]
            if aid not in per_agent:
                per_agent[aid] = {
                    "id": it["id"],
                    "category": it["category"],
                    "severity": it["severity"],
                    "title": it["title"],
                    "chain": it["chain"],
                    "elapsed_sec": it["elapsed_sec"],
                    "actions": it["actions"][:3],
                }

    counts_sev = {
        "critical": sum(1 for it in items if it["severity"] == "critical"),
        "high": sum(1 for it in items if it["severity"] == "high"),
        "medium": sum(1 for it in items if it["severity"] == "medium"),
    }
    gh_runs_summary = {
        "total": len(gh_runs),
        "queued": sum(1 for r in gh_runs if r.get("status") == "queued"),
        "in_progress": sum(1 for r in gh_runs if r.get("status") == "in_progress"),
        "runs": gh_runs[:15],
    }

    return (
        {
            "counts_by_severity": counts_sev,
            "total": len(items),
            "critical_high": counts_sev["critical"] + counts_sev["high"],
            "items": items,
            "system_queue": sys_queue,
            "gh_runs_summary": gh_runs_summary,
        },
        per_agent,
    )
