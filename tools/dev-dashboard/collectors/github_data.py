"""Collect Mumbo GitHub issues, milestones, ROADMAP, module matrix, dependency DAG, PRs, and conflicts."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import time
from typing import Any

# Fallback system labels synced with scripts/validate_governance.py
_FALLBACK_SYSTEM_PREFIXES = (
    "area:",
    "prio:",
    "type:",
    "status:",
    "cat:",
    "diff:",
    "phase:",
    "ci:",
)
_FALLBACK_SYSTEM_LABELS = {
    "bug",
    "enhancement",
    "documentation",
    "duplicate",
    "good first issue",
    "help wanted",
    "invalid",
    "question",
    "wontfix",
    "accessibility",
    "do-not-merge",
    "handoff",
    "ready",
    "overview",
    "epic",
}

MUMBO_MODULES: list[dict[str, str]] = [
    {"key": "server", "label": "area:server", "name": "Control Plane", "stack": "Go + HTTP/SSE/MCP"},
    {"key": "admin", "label": "area:admin", "name": "Admin Ops Panel", "stack": "Vite + Preact + embed.FS"},
    {"key": "apple", "label": "area:apple", "name": "Apple Client", "stack": "SwiftUI + LiveKit Swift"},
    {"key": "android", "label": "area:android", "name": "Android Client", "stack": "Kotlin + Compose"},
    {"key": "windows", "label": "area:windows", "name": "Windows Client", "stack": "WinUI 3 + mumbo-core/voice"},
    {"key": "linux", "label": "area:linux", "name": "Linux Client", "stack": "GTK4 + mumbo-core/voice"},
    {"key": "web", "label": "area:web", "name": "Web Client", "stack": "TypeScript + LiveKit JS"},
    {"key": "livekit", "label": "area:livekit", "name": "LiveKit SFU", "stack": "Clean Fork + WebRTC"},
    {"key": "protocol", "label": "area:protocol", "name": "Protocol / MCP", "stack": "OpenAPI 3.1 + MCP"},
    {"key": "ci", "label": "area:ci", "name": "CI & Tooling", "stack": "Actions + Governance"},
]

ADMIN_MATCH_RE = re.compile(r"(?i)\b(?:admin|adminui|ops\s+panel|operations\s+panel)\b")
CONV_SCOPE_RE = re.compile(r"^[a-z]+\(([^)]+)\)!?:")
RELEASE_WF_RE = re.compile(r"(?i)(?:rolling\s+preview|release)")

ISSUE_REF_RE = re.compile(r"(?<![A-Za-z0-9_])#(\d{1,5})\b")
BRANCH_ISSUE_RE = re.compile(
    r"\b(?:feat|fix|docs|chore|refactor|test|ci|perf|build)/(?:issue-)?(\d{1,5})(?:[-/]|$)",
    re.IGNORECASE,
)
BRANCH_MULTI_ISSUE_RE = re.compile(
    r"\b(?:feat|fix|docs|chore|refactor|test|ci|perf|build)/issue-(\d{1,5}(?:-\d{1,5})+)(?=-|$)",
    re.IGNORECASE,
)
DEPENDS_RE = re.compile(r"(?i)depends\s+on\s+#(\d{1,5})\b")
CHECKBOX_RE = re.compile(r"^\s*[-*]\s+\[([ xX])\]\s+(.*)$")
MILESTONE_HEADING_RE = re.compile(r"^##\s+(M\d+)\s*[:：]\s*(.+?)\s*$")
EPIC_TITLE_RE = re.compile(
    r"(?i)(tracking\s+epic|roadmap|decomposition|dependency\s+index|(?:project|tracking)\s+overview|总览|路线图)"
)
REPO_URL_RE = re.compile(r"github\.com[:/]([^/]+/[^/.]+?)(?:\.git)?$")

_ME_CACHE: str | None = None
_REPO_CACHE: dict[str, str] = {}
_GOV_MOD_CACHE: dict[str, Any] = {}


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


def load_governance_module(repo_dir: str) -> Any | None:
    norm = os.path.normpath(repo_dir)
    if norm in _GOV_MOD_CACHE:
        return _GOV_MOD_CACHE[norm]
    vg_path = Path(repo_dir) / "scripts" / "validate_governance.py"
    if not vg_path.is_file():
        return None
    try:
        spec = importlib.util.spec_from_file_location("mumbo_validate_governance", str(vg_path))
        if spec is None or spec.loader is None:
            return None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _GOV_MOD_CACHE[norm] = mod
        return mod
    except Exception:
        return None


def is_owner_label(label: str, repo_dir: str = "") -> bool:
    name = (label or "").strip()
    if not name:
        return False
    lower = name.lower()
    if lower in ("overview", "epic"):
        return False
    if repo_dir:
        gov = load_governance_module(repo_dir)
        if gov is not None and hasattr(gov, "is_owner_label"):
            try:
                return bool(gov.is_owner_label(name))
            except Exception:
                pass
    if lower in _FALLBACK_SYSTEM_LABELS:
        return False
    if any(lower.startswith(p) for p in _FALLBACK_SYSTEM_PREFIXES):
        return False
    return True


def _run_gh(args: list[str], cwd: str, timeout: int = 25) -> tuple[bool, Any]:
    try:
        out = subprocess.check_output(
            ["gh", *args],
            cwd=cwd,
            stderr=subprocess.PIPE,
            timeout=timeout,
            text=True,
        )
        return True, json.loads(out)
    except subprocess.CalledProcessError as exc:
        err = (exc.stderr or str(exc)).strip()
        return False, err[:240]
    except Exception as exc:
        return False, str(exc)[:240]


def get_me(repo_dir: str) -> str:
    global _ME_CACHE
    env_me = os.environ.get("DASHBOARD_ME", "").strip() or os.environ.get("MUMBO_OWNER_ID", "").strip()
    if env_me:
        return env_me
    if _ME_CACHE:
        return _ME_CACHE
    try:
        out = subprocess.check_output(
            ["gh", "api", "user", "--jq", ".login"],
            cwd=repo_dir,
            stderr=subprocess.DEVNULL,
            timeout=8,
            text=True,
        ).strip()
        if out:
            _ME_CACHE = out
            return out
    except Exception:
        pass
    return "HOTXIANG"


def get_repo_slug(repo_dir: str) -> str:
    norm = os.path.normpath(repo_dir)
    if norm in _REPO_CACHE:
        return _REPO_CACHE[norm]
    try:
        url = subprocess.check_output(
            ["git", "-C", repo_dir, "remote", "get-url", "origin"],
            stderr=subprocess.DEVNULL,
            timeout=4,
            text=True,
        ).strip()
        m = REPO_URL_RE.search(url)
        if m:
            _REPO_CACHE[norm] = m.group(1)
            return m.group(1)
    except Exception:
        pass
    return "mumbo-org/mumbo"


def extract_issue_refs(*texts: str | None) -> list[int]:
    found: set[int] = set()
    for text in texts:
        if not text:
            continue
        for m in ISSUE_REF_RE.finditer(text):
            found.add(int(m.group(1)))
        for m in BRANCH_MULTI_ISSUE_RE.finditer(text):
            for part in m.group(1).split("-"):
                if part.isdigit():
                    found.add(int(part))
        for m in BRANCH_ISSUE_RE.finditer(text):
            found.add(int(m.group(1)))
    return sorted(found)


def extract_depends_on(body: str | None) -> list[int]:
    if not body:
        return []
    return sorted({int(m.group(1)) for m in DEPENDS_RE.finditer(body)})


def summarize_ci(rollup: list[dict[str, Any]] | None) -> dict[str, Any]:
    base: dict[str, Any] = {
        "state": "none",
        "total": 0,
        "success": 0,
        "failure": 0,
        "pending": 0,
        "failed_checks": [],
        "failed_check_links": [],
        "pending_checks": [],
        "pending_check_links": [],
        "module_checks": [],
        "governance_failed": False,
        "hygiene_failed": False,
        "ci_gate_state": "none",
        "started_at": "",
        "completed_at": "",
        "elapsed_sec": 0,
    }
    if not rollup:
        return base

    now = time.time()
    success = 0
    failure = 0
    pending = 0
    failed_checks: list[str] = []
    failed_check_links: list[dict[str, str]] = []
    pending_checks: list[str] = []
    pending_check_links: list[dict[str, str]] = []
    module_checks: list[dict[str, str]] = []
    governance_failed = False
    hygiene_failed = False
    ci_gate_state = "none"
    start_ts_list: list[float] = []
    end_ts_list: list[float] = []

    for item in rollup:
        if not isinstance(item, dict):
            continue
        name = str(item.get("name") or item.get("context") or "check")
        url = str(item.get("detailsUrl") or item.get("targetUrl") or "")
        st_ts = _parse_iso(item.get("startedAt"))
        en_ts = _parse_iso(item.get("completedAt"))
        if st_ts > 0:
            start_ts_list.append(st_ts)
        if en_ts > 0:
            end_ts_list.append(en_ts)

        typename = item.get("__typename", "")
        if typename == "StatusContext":
            st = str(item.get("state") or "").upper()
            if st == "SUCCESS":
                outcome = "success"
            elif st in ("FAILURE", "ERROR"):
                outcome = "failure"
            else:
                outcome = "pending"
        else:
            status = str(item.get("status") or "").upper()
            conclusion = str(item.get("conclusion") or "").upper()
            if status != "COMPLETED":
                outcome = "pending"
            elif conclusion in ("SUCCESS", "NEUTRAL", "SKIPPED"):
                outcome = "success"
            elif conclusion in (
                "FAILURE",
                "TIMED_OUT",
                "CANCELLED",
                "ACTION_REQUIRED",
                "STARTUP_FAILURE",
            ):
                outcome = "failure"
            else:
                outcome = "pending"

        low = name.lower()
        if outcome == "success":
            success += 1
        elif outcome == "failure":
            failure += 1
            failed_checks.append(name)
            failed_check_links.append({"name": name, "url": url})
            if "pr governance" in low:
                governance_failed = True
            if "repo hygiene" in low or "yaml validation" in low:
                hygiene_failed = True
        else:
            pending += 1
            pending_checks.append(name)
            pending_check_links.append({"name": name, "url": url})

        if low == "ci gate":
            ci_gate_state = outcome
        elif low in (
            "server",
            "admin",
            "apple",
            "desktop",
            "android",
            "web",
            "pr governance",
            "repo hygiene & yaml validation",
        ):
            module_checks.append({"name": name, "state": outcome, "url": url})

    if failure > 0:
        state = "failure"
    elif pending > 0:
        state = "pending"
    elif success > 0:
        state = "success"
    else:
        state = "none"

    min_start = min(start_ts_list) if start_ts_list else 0.0
    max_end = max(end_ts_list) if end_ts_list else 0.0
    if state == "pending" and min_start > 0:
        elapsed_sec = max(0, int(now - min_start))
    elif min_start > 0 and max_end >= min_start:
        elapsed_sec = max(0, int(max_end - min_start))
    else:
        elapsed_sec = 0

    return {
        "state": state,
        "total": success + failure + pending,
        "success": success,
        "failure": failure,
        "pending": pending,
        "failed_checks": failed_checks,
        "failed_check_links": failed_check_links,
        "pending_checks": pending_checks,
        "pending_check_links": pending_check_links,
        "module_checks": module_checks,
        "governance_failed": governance_failed,
        "hygiene_failed": hygiene_failed,
        "ci_gate_state": ci_gate_state,
        "started_at": _iso_from_ts(min_start) if min_start > 0 else "",
        "completed_at": _iso_from_ts(max_end) if max_end > 0 else "",
        "elapsed_sec": elapsed_sec,
    }


def classify_labels(
    labels: list[dict[str, Any]],
    assignees: list[dict[str, Any]],
    me_lower: str,
    repo_dir: str = "",
) -> dict[str, Any]:
    label_names = [str(l.get("name") or "") for l in labels if l.get("name")]
    label_colors = {
        str(l.get("name") or ""): str(l.get("color") or "57606a")
        for l in labels
        if l.get("name")
    }
    mine = False
    other_owners: set[str] = set()

    for name in label_names:
        if not is_owner_label(name, repo_dir=repo_dir):
            continue
        if name.lower() == me_lower:
            mine = True
        else:
            other_owners.add(name)

    for a in assignees or []:
        login = str(a.get("login") or "").strip()
        if not login:
            continue
        if login.lower() == me_lower:
            mine = True
        else:
            other_owners.add(login)

    prio = ""
    for n in label_names:
        if n.lower().startswith("prio:"):
            prio = "prio:" + n.split(":", 1)[1].lower()
            break

    status_label = next((n for n in label_names if n.lower().startswith("status:")), "")
    areas = sorted({n for n in label_names if n.lower().startswith("area:")})
    types: list[str] = []
    for n in label_names:
        low = n.lower()
        if low.startswith("type:") or low in ("enhancement", "bug", "documentation", "question"):
            types.append(n)

    return {
        "labels": label_names,
        "label_colors": label_colors,
        "claimed_by_me": mine,
        "other_owners": sorted(other_owners),
        "areas": areas,
        "types": sorted(set(types)),
        "priority": prio,
        "status_label": status_label,
        "is_overview": any(n.lower() in ("overview", "epic") for n in label_names),
        "is_blocked": status_label.lower() == "status:blocked",
        "is_needs_spec": status_label.lower() == "status:needs-spec",
        "is_in_progress": status_label.lower() == "status:in-progress",
        "is_ready": status_label.lower() in ("status:ready", "ready"),
        "is_question": any(n.lower() == "question" for n in label_names),
        "is_do_not_merge": any(n.lower() == "do-not-merge" for n in label_names),
    }


def parse_roadmap(repo_dir: str) -> list[dict[str, Any]]:
    path = Path(repo_dir) / "docs" / "ROADMAP.md"
    if not path.is_file():
        return []
    try:
        text = path.read_text(encoding="utf-8")
    except Exception:
        return []

    milestones: list[dict[str, Any]] = []
    cur: dict[str, Any] | None = None
    for raw_line in text.splitlines():
        s = raw_line.strip()
        m = MILESTONE_HEADING_RE.match(s)
        if m:
            if cur is not None:
                milestones.append(cur)
            cur = {
                "key": m.group(1),
                "title": f"{m.group(1)}: {m.group(2).strip()}",
                "acceptance": "",
                "items": [],
            }
            continue
        if cur is None:
            continue
        if s.startswith("## "):
            milestones.append(cur)
            cur = None
            continue
        if s.startswith("- **Acceptance**:") or s.startswith("**Acceptance**:"):
            cur["acceptance"] = re.sub(r"^-?\s*\*\*Acceptance\*\*:\s*", "", s).strip()
            continue
        cb = CHECKBOX_RE.match(raw_line)
        if cb:
            cur["items"].append(
                {
                    "text": cb.group(2).strip(),
                    "checked": cb.group(1).lower() == "x",
                }
            )
        elif s.startswith("- "):
            cur["items"].append({"text": s[2:].strip(), "checked": False})
    if cur is not None:
        milestones.append(cur)
    return milestones


def _milestone_key(title: str) -> str:
    m = re.match(r"^(M\d+)\b", (title or "").strip(), re.IGNORECASE)
    return m.group(1).upper() if m else (title or "").strip()


def _is_tracking_epic(issue: dict[str, Any], body: str) -> bool:
    if issue.get("is_overview"):
        return True
    title = str(issue.get("title") or "")
    if not EPIC_TITLE_RE.search(title):
        return False
    refs = set(extract_issue_refs(body)) - {int(issue["number"])}
    return len(refs) >= 3


def _status_for_sub_issue(
    sub_num: int | None,
    checked: bool,
    issues_by_num: dict[int, dict[str, Any]],
    me: str,
) -> tuple[str, list[str], list[dict[str, Any]], str]:
    if sub_num is None:
        return ("done" if checked else "todo"), [], [], ""
    sub = issues_by_num.get(sub_num)
    if sub is None:
        return ("done" if checked else "open"), [], [], ""
    sub_url = sub["url"]
    sub_prs = sub.get("linked_prs") or []
    if checked or sub.get("state") == "CLOSED":
        return "done", [], sub_prs, sub_url
    if sub.get("claimed_by_me") or any(pr.get("is_mine") for pr in sub_prs):
        return "in_progress_me", [me], sub_prs, sub_url
    if sub.get("other_owners") or any(not pr.get("is_mine") for pr in sub_prs):
        owners = list(sub.get("other_owners") or []) or [
            pr["author"] for pr in sub_prs if not pr.get("is_mine")
        ]
        return "in_progress_other", sorted(set(owners)), sub_prs, sub_url
    if sub.get("is_blocked"):
        return "blocked", [], sub_prs, sub_url
    if sub.get("is_needs_spec"):
        return "needs_spec", [], sub_prs, sub_url
    if sub.get("open_blockers"):
        return "waiting_dep", [], sub_prs, sub_url
    if sub.get("is_ready"):
        return "ready", [], sub_prs, sub_url
    return "open", [], sub_prs, sub_url


def parse_epic_items(
    epic_num: int,
    body: str,
    issues_by_num: dict[int, dict[str, Any]],
    me: str,
    repo_slug: str,
) -> list[dict[str, Any]]:
    items: list[dict[str, Any]] = []
    seen_subs: set[int] = set()

    def _clean(text: str) -> str:
        t = re.sub(r"\*\*([^*]+)\*\*", r"\1", text)
        t = re.sub(r"`([^`]+)`", r"\1", t)
        return t.strip()[:180]

    # 1. Checkbox items
    for line in (body or "").splitlines():
        m = CHECKBOX_RE.match(line)
        if not m:
            continue
        checked = m.group(1).lower() == "x"
        text = _clean(m.group(2))
        ref_m = ISSUE_REF_RE.search(text)
        sub_num = int(ref_m.group(1)) if ref_m else None
        if sub_num == epic_num:
            continue
        if sub_num is not None:
            if sub_num in seen_subs:
                continue
            seen_subs.add(sub_num)
        status, owners, sub_prs, sub_url = _status_for_sub_issue(
            sub_num, checked, issues_by_num, me
        )
        if not sub_url and sub_num is not None:
            sub_url = f"https://github.com/{repo_slug}/issues/{sub_num}"
        items.append(
            {
                "issue": sub_num,
                "url": sub_url,
                "text": text,
                "checked": status == "done",
                "status": status,
                "owners": owners,
                "linked_prs": sub_prs,
            }
        )

    # 2. Markdown table rows referencing #<id>
    for line in (body or "").splitlines():
        s = line.strip()
        if not s.startswith("|") or "---" in s:
            continue
        cols = [c.strip() for c in s.strip("|").split("|")]
        if not cols:
            continue
        ref_m = ISSUE_REF_RE.search(s)
        if not ref_m:
            continue
        sub_num = int(ref_m.group(1))
        if sub_num == epic_num or sub_num in seen_subs:
            continue
        if sub_num not in issues_by_num:
            continue
        seen_subs.add(sub_num)
        sub = issues_by_num[sub_num]
        status, owners, sub_prs, sub_url = _status_for_sub_issue(
            sub_num, False, issues_by_num, me
        )
        desc = next(
            (c for c in cols if len(c) > 6 and not ISSUE_REF_RE.fullmatch(c.strip())),
            sub["title"],
        )
        items.append(
            {
                "issue": sub_num,
                "url": sub_url,
                "text": _clean(desc or sub["title"]),
                "checked": status == "done",
                "status": status,
                "owners": owners,
                "linked_prs": sub_prs,
            }
        )

    # 3. Fallback: extract referenced known issue IDs
    if not items:
        for ref in extract_issue_refs(body):
            if ref == epic_num or ref in seen_subs or ref not in issues_by_num:
                continue
            sub = issues_by_num[ref]
            if sub.get("is_tracking_epic"):
                continue
            seen_subs.add(ref)
            status, owners, sub_prs, sub_url = _status_for_sub_issue(
                ref, False, issues_by_num, me
            )
            items.append(
                {
                    "issue": ref,
                    "url": sub_url,
                    "text": _clean(sub["title"]),
                    "checked": status == "done",
                    "status": status,
                    "owners": owners,
                    "linked_prs": sub_prs,
                }
            )
            if len(items) >= 30:
                break

    return items


def build_milestones(
    gh_milestones: list[dict[str, Any]],
    roadmap_sections: list[dict[str, Any]],
    all_issues: list[dict[str, Any]],
) -> tuple[list[dict[str, Any]], int]:
    by_key: dict[str, dict[str, Any]] = {}

    for rm in roadmap_sections:
        key = rm["key"].upper()
        by_key[key] = {
            "key": key,
            "number": None,
            "title": rm["title"],
            "state": "roadmap",
            "open_issues": 0,
            "closed_issues": 0,
            "total_issues": 0,
            "percent": 0,
            "acceptance": rm.get("acceptance", ""),
            "roadmap_items": rm.get("items") or [],
            "issues": [],
            "url": "",
        }

    for ms in gh_milestones or []:
        title = str(ms.get("title") or "")
        key = _milestone_key(title)
        entry = by_key.setdefault(
            key,
            {
                "key": key,
                "number": None,
                "title": title,
                "state": "open",
                "open_issues": 0,
                "closed_issues": 0,
                "total_issues": 0,
                "percent": 0,
                "acceptance": "",
                "roadmap_items": [],
                "issues": [],
                "url": "",
            },
        )
        entry["number"] = ms.get("number")
        entry["title"] = title or entry["title"]
        entry["state"] = str(ms.get("state") or "open")
        entry["url"] = str(ms.get("html_url") or "")
        # Seed from GitHub counts if no issues match
        entry["_gh_open"] = int(ms.get("open_issues") or 0)
        entry["_gh_closed"] = int(ms.get("closed_issues") or 0)

    for iss in all_issues:
        ms_title = str(iss.get("milestone") or "").strip()
        if not ms_title:
            continue
        key = _milestone_key(ms_title)
        if key not in by_key:
            continue
        entry = by_key[key]
        if iss["state"] == "CLOSED":
            entry["closed_issues"] += 1
        else:
            entry["open_issues"] += 1
        entry["issues"].append(
            {
                "number": iss["number"],
                "title": iss["title"],
                "state": iss["state"],
                "url": iss["url"],
                "priority": iss["priority"],
                "backlog_bucket": iss.get("backlog_bucket", ""),
                "claimed_by_me": iss["claimed_by_me"],
                "other_owners": iss["other_owners"],
            }
        )

    milestones: list[dict[str, Any]] = []
    for key in sorted(by_key.keys()):
        entry = by_key[key]
        total_linked = entry["open_issues"] + entry["closed_issues"]
        if total_linked == 0 and (entry.get("_gh_open") or entry.get("_gh_closed")):
            entry["open_issues"] = entry.get("_gh_open", 0)
            entry["closed_issues"] = entry.get("_gh_closed", 0)
            total_linked = entry["open_issues"] + entry["closed_issues"]
        entry.pop("_gh_open", None)
        entry.pop("_gh_closed", None)
        entry["total_issues"] = total_linked
        if total_linked > 0:
            entry["percent"] = round((entry["closed_issues"] / total_linked) * 100)
        elif entry["roadmap_items"]:
            done_rm = sum(1 for it in entry["roadmap_items"] if it.get("checked"))
            entry["percent"] = round((done_rm / len(entry["roadmap_items"])) * 100)
        else:
            entry["percent"] = 0
        entry["issues"].sort(key=lambda x: (x["state"] == "CLOSED", x["number"]))
        milestones.append(entry)

    active_ms = [m for m in milestones if m["total_issues"] > 0]
    if active_ms:
        total_c = sum(m["closed_issues"] for m in active_ms)
        total_a = sum(m["total_issues"] for m in active_ms)
        avg_pct = round((total_c / total_a) * 100) if total_a else 0
    else:
        avg_pct = 0
    return milestones, avg_pct


def _classify_asset_platform(name: str) -> str:
    low = (name or "").lower()
    if "sha256" in low or "checksum" in low:
        return "Checksums"
    if "darwin" in low or "macos" in low or low.endswith(".dmg"):
        return "macOS"
    if "windows" in low or "win-" in low or low.endswith(".exe") or low.endswith(".msix"):
        return "Windows"
    if "linux" in low or low.endswith(".appimage"):
        return "Linux"
    if "android" in low or low.endswith(".apk"):
        return "Android"
    if "server" in low:
        return "Server"
    return "Other"


def build_release_status(
    raw_releases: list[dict[str, Any]] | None,
    raw_preview: dict[str, Any] | None,
    raw_gh_runs: list[dict[str, Any]] | None,
) -> dict[str, Any]:
    latest_release = None
    if raw_releases:
        r0 = raw_releases[0]
        latest_release = {
            "tag": str(r0.get("tagName") or ""),
            "name": str(r0.get("name") or r0.get("tagName") or ""),
            "is_prerelease": bool(r0.get("isPrerelease")),
            "published_at": str(r0.get("publishedAt") or ""),
            "url": str(r0.get("url") or ""),
        }

    preview_obj: dict[str, Any] = {
        "exists": False,
        "tag": "preview",
        "name": "",
        "url": "",
        "published_at": "",
        "latest_asset_at": "",
        "asset_count": 0,
        "platforms_present": [],
        "assets": [],
    }
    if isinstance(raw_preview, dict) and raw_preview.get("tagName"):
        assets_out: list[dict[str, Any]] = []
        platforms: list[str] = []
        latest_ts = 0.0
        latest_iso = ""
        for a in raw_preview.get("assets") or []:
            if not isinstance(a, dict):
                continue
            aname = str(a.get("name") or "")
            upd = str(a.get("updatedAt") or a.get("createdAt") or "")
            upd_ts = _parse_iso(upd)
            if upd_ts > latest_ts:
                latest_ts = upd_ts
                latest_iso = upd
            size_b = int(a.get("size") or 0)
            plat = _classify_asset_platform(aname)
            if plat not in platforms:
                platforms.append(plat)
            assets_out.append(
                {
                    "name": aname,
                    "platform": plat,
                    "size": size_b,
                    "size_mb": round(size_b / (1024 * 1024), 1),
                    "updated_at": upd,
                    "url": str(a.get("url") or ""),
                }
            )
        assets_out.sort(key=lambda x: (x["platform"] == "Checksums", x["platform"], x["name"]))
        pub = str(raw_preview.get("publishedAt") or "")
        preview_obj = {
            "exists": True,
            "tag": str(raw_preview.get("tagName") or "preview"),
            "name": str(raw_preview.get("name") or "Rolling Preview"),
            "url": str(raw_preview.get("url") or ""),
            "published_at": pub,
            "latest_asset_at": latest_iso or pub,
            "asset_count": len(assets_out),
            "platforms_present": platforms,
            "assets": assets_out,
        }
        if latest_release is None:
            latest_release = {
                "tag": preview_obj["tag"],
                "name": preview_obj["name"],
                "is_prerelease": True,
                "published_at": preview_obj["published_at"],
                "url": preview_obj["url"],
            }

    release_runs = [
        {
            "id": r.get("databaseId"),
            "workflow": str(r.get("workflowName") or ""),
            "status": str(r.get("status") or ""),
            "conclusion": str(r.get("conclusion") or ""),
            "branch": str(r.get("headBranch") or ""),
            "event": str(r.get("event") or ""),
            "created_at": str(r.get("createdAt") or ""),
            "updated_at": str(r.get("updatedAt") or ""),
            "url": str(r.get("url") or ""),
        }
        for r in (raw_gh_runs or [])
        if RELEASE_WF_RE.search(str(r.get("workflowName") or ""))
    ][:5]

    return {
        "latest_release": latest_release,
        "preview": preview_obj,
        "release_runs": release_runs,
    }


def build_velocity_24h(
    merged_prs: list[dict[str, Any]],
    now_ts: float,
    hours: int = 12,
) -> dict[str, Any]:
    in_24h = [p for p in merged_prs if p.get("merged_24h")]
    by_author: dict[str, int] = {}
    by_scope: dict[str, int] = {}
    for p in in_24h:
        author = str(p.get("author") or "unknown")
        by_author[author] = by_author.get(author, 0) + 1
        title = str(p.get("title") or "")
        m = CONV_SCOPE_RE.match(title)
        if m:
            raw_scope = m.group(1).strip().lower()
            parts = [s.strip() for s in re.split(r"[,/]", raw_scope) if s.strip()]
            for sc in parts[:2]:
                by_scope[sc] = by_scope.get(sc, 0) + 1
        else:
            by_scope["other"] = by_scope.get("other", 0) + 1

    # Hourly buckets ending at current hour (UTC converted to local label on client or HH:00)
    buckets: list[dict[str, Any]] = []
    hour_sec = 3600
    anchor = int(now_ts // hour_sec) * hour_sec
    counts = [0] * hours
    for p in in_24h:
        ts = _parse_iso(p.get("merged_at"))
        if not ts:
            continue
        delta = int((anchor + hour_sec - 1 - ts) // hour_sec)
        if 0 <= delta < hours:
            counts[hours - 1 - delta] += 1
    for i in range(hours):
        b_ts = anchor - (hours - 1 - i) * hour_sec
        dt = datetime.fromtimestamp(b_ts, tz=timezone.utc)
        buckets.append(
            {
                "iso": dt.isoformat(),
                "label": dt.strftime("%H:00"),
                "count": counts[i],
            }
        )

    return {
        "total": len(in_24h),
        "by_author": dict(sorted(by_author.items(), key=lambda kv: (-kv[1], kv[0].lower()))),
        "by_scope": dict(sorted(by_scope.items(), key=lambda kv: (-kv[1], kv[0]))),
        "by_hour": buckets,
    }


def build_module_matrix(
    all_issues: list[dict[str, Any]],
    open_prs: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    # Map PRs to areas via labels or head branch / linked issue areas
    issues_by_num = {i["number"]: i for i in all_issues}
    area_prs: dict[str, set[int]] = {m["label"]: set() for m in MUMBO_MODULES}
    for pr in open_prs:
        pr_num = int(pr["number"])
        matched_areas: set[str] = set()
        for lbl in pr.get("labels") or []:
            if lbl.startswith("area:"):
                matched_areas.add(lbl)
        for inum in pr.get("linked_issues") or []:
            iss = issues_by_num.get(inum)
            if iss:
                matched_areas.update(iss.get("areas") or [])
        br = (pr.get("head_branch") or "").lower()
        title_br = f"{pr.get('title', '')} {br}"
        for m in MUMBO_MODULES:
            if m["key"] in br:
                matched_areas.add(m["label"])
        if ADMIN_MATCH_RE.search(title_br):
            matched_areas.add("area:admin")
        for a in matched_areas:
            if a in area_prs:
                area_prs[a].add(pr_num)

    matrix: list[dict[str, Any]] = []
    for mod in MUMBO_MODULES:
        lbl = mod["label"]
        if mod["key"] == "admin":
            scoped = [
                i for i in all_issues
                if (
                    lbl in (i.get("areas") or [])
                    or ADMIN_MATCH_RE.search(str(i.get("title") or ""))
                )
            ]
        else:
            scoped = [
                i for i in all_issues
                if lbl in (i.get("areas") or []) and not i.get("is_tracking_epic")
            ]
        closed = sum(1 for i in scoped if i["state"] == "CLOSED")
        open_iss = [i for i in scoped if i["state"] == "OPEN"]
        in_prog = sum(
            1 for i in open_iss
            if i.get("claimed_by_me") or i.get("other_owners") or i.get("is_in_progress")
        )
        claimable = sum(1 for i in open_iss if i.get("backlog_bucket") == "claimable")
        waiting_dep = sum(1 for i in open_iss if i.get("backlog_bucket") == "waiting_dep")
        needs_spec = sum(1 for i in open_iss if i.get("backlog_bucket") == "needs_spec")
        total = len(scoped)
        matrix.append(
            {
                "key": mod["key"],
                "label": lbl,
                "name": mod["name"],
                "stack": mod["stack"],
                "total": total,
                "closed": closed,
                "open": len(open_iss),
                "in_progress": in_prog,
                "claimable": claimable,
                "waiting_dep": waiting_dep,
                "needs_spec": needs_spec,
                "open_prs": len(area_prs[lbl]),
                "percent": round((closed / total) * 100) if total else 0,
            }
        )
    return matrix


def detect_conflicts(
    all_issues: list[dict[str, Any]],
    open_prs: list[dict[str, Any]],
    me: str,
    agents: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    conflicts: list[dict[str, Any]] = []
    seen_keys: set[tuple[str, int]] = set()

    agent_issues: dict[int, list[str]] = {}
    for a in agents:
        if not a.get("is_running") or a.get("is_self"):
            continue
        for num in a.get("issues") or []:
            agent_issues.setdefault(int(num), []).append(a.get("title") or a.get("short_id") or "")

    for i in all_issues:
        if i.get("state") != "OPEN":
            continue
        num = int(i["number"])
        if not i.get("other_owners"):
            continue
        if i.get("claimed_by_me"):
            key = ("dual_label", num)
            if key not in seen_keys:
                seen_keys.add(key)
                conflicts.append(
                    {
                        "type": "dual_label",
                        "severity": "high",
                        "issue": num,
                        "title": i["title"],
                        "url": i["url"],
                        "detail": f"同时带有 {me} 与 {', '.join(i['other_owners'])} 认领标签",
                    }
                )
        my_prs = [p for p in i.get("linked_prs") or [] if p.get("is_mine")]
        if my_prs:
            key = ("pr_vs_claim", num)
            if key not in seen_keys:
                seen_keys.add(key)
                pr_str = ", ".join(f"#{p['number']}" for p in my_prs)
                conflicts.append(
                    {
                        "type": "pr_vs_claim",
                        "severity": "high",
                        "issue": num,
                        "title": i["title"],
                        "url": i["url"],
                        "detail": f"他人 ({', '.join(i['other_owners'])}) 已认领，但我方有 Open PR {pr_str}",
                    }
                )
        if num in agent_issues:
            key = ("agent_vs_claim", num)
            if key not in seen_keys:
                seen_keys.add(key)
                conflicts.append(
                    {
                        "type": "agent_vs_claim",
                        "severity": "medium",
                        "issue": num,
                        "title": i["title"],
                        "url": i["url"],
                        "detail": f"他人 ({', '.join(i['other_owners'])}) 已认领，但本地运行中 Agent 引用了该单 ({', '.join(agent_issues[num][:2])})",
                    }
                )
    return conflicts


def assemble_github_snapshot(
    raw_issues: list[dict[str, Any]],
    raw_open_prs: list[dict[str, Any]],
    raw_merged_prs: list[dict[str, Any]],
    raw_milestones: list[dict[str, Any]],
    raw_gh_runs: list[dict[str, Any]],
    roadmap_sections: list[dict[str, Any]],
    me: str,
    repo_slug: str,
    repo_dir: str = "",
    errors: list[str] | None = None,
    now_ts: float | None = None,
    raw_releases: list[dict[str, Any]] | None = None,
    raw_preview: dict[str, Any] | None = None,
) -> dict[str, Any]:
    now = now_ts if now_ts is not None else time.time()
    me_lower = me.lower()

    # Open PRs
    open_prs: list[dict[str, Any]] = []
    prs_by_issue: dict[int, list[dict[str, Any]]] = {}
    for p in raw_open_prs:
        author = str((p.get("author") or {}).get("login") or "unknown")
        is_mine = author.lower() == me_lower
        ci = summarize_ci(p.get("statusCheckRollup"))
        labels = [str(l.get("name") or "") for l in (p.get("labels") or []) if l.get("name")]
        issues_ref = extract_issue_refs(p.get("title"), p.get("headRefName"))
        do_not_merge = any(l.lower() in ("do-not-merge", "status:blocked") for l in labels)
        pr_obj = {
            "number": int(p["number"]),
            "title": str(p.get("title") or ""),
            "author": author,
            "is_mine": is_mine,
            "head_branch": str(p.get("headRefName") or ""),
            "is_draft": bool(p.get("isDraft")),
            "labels": labels,
            "do_not_merge": do_not_merge,
            "auto_merge_enabled": bool(p.get("autoMergeRequest")),
            "merge_state": str(p.get("mergeStateStatus") or ""),
            "updated_at": str(p.get("updatedAt") or ""),
            "url": str(p.get("url") or f"https://github.com/{repo_slug}/pull/{p['number']}"),
            "ci": ci,
            "linked_issues": issues_ref,
        }
        open_prs.append(pr_obj)
        for inum in issues_ref:
            prs_by_issue.setdefault(inum, []).append(pr_obj)

    open_prs.sort(key=lambda x: _parse_iso(x["updated_at"]), reverse=True)

    # Merged PRs
    merged_prs: list[dict[str, Any]] = []
    for p in raw_merged_prs:
        author = str((p.get("author") or {}).get("login") or "unknown")
        merged_at = str(p.get("mergedAt") or "")
        merged_ts = _parse_iso(merged_at)
        merged_prs.append(
            {
                "number": int(p["number"]),
                "title": str(p.get("title") or ""),
                "author": author,
                "is_mine": author.lower() == me_lower,
                "head_branch": str(p.get("headRefName") or ""),
                "merged_at": merged_at,
                "merged_24h": (now - merged_ts) <= 86400 if merged_ts else False,
                "merged_1h": (now - merged_ts) <= 3600 if merged_ts else False,
                "url": str(p.get("url") or f"https://github.com/{repo_slug}/pull/{p['number']}"),
                "linked_issues": extract_issue_refs(p.get("title"), p.get("headRefName")),
            }
        )
    merged_prs.sort(key=lambda x: _parse_iso(x["merged_at"]), reverse=True)

    # All issues (open + closed)
    issues_by_num: dict[int, dict[str, Any]] = {}
    all_issues: list[dict[str, Any]] = []
    bodies_by_num: dict[int, str] = {}
    for i in raw_issues:
        num = int(i["number"])
        body = str(i.get("body") or "")
        bodies_by_num[num] = body
        state = str(i.get("state") or "OPEN").upper()
        cls = classify_labels(
            i.get("labels") or [],
            i.get("assignees") or [],
            me_lower,
            repo_dir=repo_dir,
        )
        linked_prs = [
            {
                "number": pr["number"],
                "author": pr["author"],
                "is_mine": pr["is_mine"],
                "ci_state": pr["ci"]["state"],
                "auto_merge_enabled": pr["auto_merge_enabled"],
                "url": pr["url"],
            }
            for pr in prs_by_issue.get(num, [])
        ]
        issue_obj: dict[str, Any] = {
            "number": num,
            "title": str(i.get("title") or ""),
            "state": state,
            "url": str(i.get("url") or f"https://github.com/{repo_slug}/issues/{num}"),
            "updated_at": str(i.get("updatedAt") or ""),
            "created_at": str(i.get("createdAt") or ""),
            "closed_at": str(i.get("closedAt") or ""),
            "milestone": str((i.get("milestone") or {}).get("title") or ""),
            "linked_prs": linked_prs,
            "depends_on": extract_depends_on(body),
            "open_blockers": [],
            "closed_deps": [],
            "blocks": [],
            "backlog_bucket": "",
            "is_tracking_epic": False,
            **cls,
        }
        issue_obj["is_tracking_epic"] = _is_tracking_epic(issue_obj, body)
        issues_by_num[num] = issue_obj
        all_issues.append(issue_obj)

    # Dependency DAG resolution
    for iss in all_issues:
        if iss["state"] != "OPEN":
            continue
        open_blockers: list[int] = []
        closed_deps: list[int] = []
        for dep in iss["depends_on"]:
            if dep == iss["number"]:
                continue
            dep_obj = issues_by_num.get(dep)
            if dep_obj is None:
                continue
            if dep_obj["state"] == "OPEN":
                open_blockers.append(dep)
                dep_obj["blocks"].append(iss["number"])
            else:
                closed_deps.append(dep)
        iss["open_blockers"] = sorted(set(open_blockers))
        iss["closed_deps"] = sorted(set(closed_deps))

    for iss in all_issues:
        iss["blocks"] = sorted(set(iss["blocks"]))
        if iss["state"] == "OPEN":
            if iss["is_blocked"]:
                iss["backlog_bucket"] = "blocked"
            elif iss["is_needs_spec"]:
                iss["backlog_bucket"] = "needs_spec"
            elif iss["open_blockers"]:
                iss["backlog_bucket"] = "waiting_dep"
            elif iss["is_question"] and not iss["is_ready"]:
                iss["backlog_bucket"] = "open_decision"
            else:
                iss["backlog_bucket"] = "claimable"

    open_issues = [i for i in all_issues if i["state"] == "OPEN"]

    # Tracking Epics (both OPEN and CLOSED so completed epics remain visible)
    epics: list[dict[str, Any]] = []
    for iss in all_issues:
        if not iss["is_tracking_epic"]:
            continue
        num = iss["number"]
        items = parse_epic_items(num, bodies_by_num.get(num, ""), issues_by_num, me, repo_slug)
        total = len(items)
        done = sum(1 for it in items if it["status"] == "done")
        in_me = sum(1 for it in items if it["status"] == "in_progress_me")
        in_other = sum(1 for it in items if it["status"] == "in_progress_other")
        blocked = sum(1 for it in items if it["status"] in ("blocked", "waiting_dep"))
        pct = round((done / total) * 100) if total else (100 if iss["state"] == "CLOSED" else 0)
        epics.append(
            {
                "number": num,
                "state": iss["state"],
                "title": iss["title"],
                "url": iss["url"],
                "updated_at": iss["updated_at"],
                "closed_at": iss["closed_at"],
                "labels": iss["labels"],
                "areas": iss["areas"],
                "total": total,
                "done": done,
                "in_progress_me": in_me,
                "in_progress_other": in_other,
                "blocked": blocked,
                "percent": pct,
                "items": items,
            }
        )
    epics.sort(
        key=lambda e: (
            e["state"] == "CLOSED",
            e["total"] == 0,
            -_parse_iso(e["closed_at"] or e["updated_at"]),
        )
    )

    # Milestones & Module Matrix
    milestones, milestone_pct = build_milestones(raw_milestones, roadmap_sections, all_issues)
    modules = build_module_matrix(all_issues, open_prs)

    # Mine
    my_issues = [i for i in open_issues if i["claimed_by_me"] and not i["is_tracking_epic"]]
    my_issues.sort(key=lambda x: _parse_iso(x["updated_at"]), reverse=True)
    my_open_prs = [p for p in open_prs if p["is_mine"]]
    my_ci_fail = sum(1 for p in my_open_prs if p["ci"]["state"] == "failure")
    my_ci_pending = sum(1 for p in my_open_prs if p["ci"]["state"] == "pending")
    my_ci_ok = sum(1 for p in my_open_prs if p["ci"]["state"] == "success")
    my_auto_merge = sum(1 for p in my_open_prs if p["auto_merge_enabled"])

    # Remaining unclaimed backlog
    remaining_issues: list[dict[str, Any]] = []
    prio_counts: dict[str, int] = {}
    area_counts: dict[str, int] = {}
    type_counts: dict[str, int] = {}
    ms_counts: dict[str, int] = {}
    bucket_counts = {
        "claimable": 0,
        "waiting_dep": 0,
        "needs_spec": 0,
        "open_decision": 0,
        "blocked": 0,
    }

    for i in open_issues:
        if i["is_tracking_epic"]:
            continue
        if i["claimed_by_me"] or i["other_owners"] or i["linked_prs"]:
            continue
        remaining_issues.append(i)
        bk = i["backlog_bucket"] or "claimable"
        bucket_counts[bk] = bucket_counts.get(bk, 0) + 1
        pk = i["priority"] or "无优先级"
        prio_counts[pk] = prio_counts.get(pk, 0) + 1
        if i["areas"]:
            for a in i["areas"]:
                area_counts[a] = area_counts.get(a, 0) + 1
        else:
            area_counts["未标注模块"] = area_counts.get("未标注模块", 0) + 1
        for t in i["types"] or ["未标注类型"]:
            type_counts[t] = type_counts.get(t, 0) + 1
        mk = _milestone_key(i["milestone"]) if i["milestone"] else "未排里程碑"
        ms_counts[mk] = ms_counts.get(mk, 0) + 1

    bucket_rank = {
        "claimable": 0,
        "waiting_dep": 1,
        "open_decision": 2,
        "needs_spec": 3,
        "blocked": 4,
    }
    prio_rank = {"prio:p0": 0, "prio:p1": 1, "prio:p2": 2}
    remaining_issues.sort(
        key=lambda i: (
            bucket_rank.get(i["backlog_bucket"], 9),
            prio_rank.get(i["priority"], 3),
            -len(i["blocks"]),
            -_parse_iso(i["updated_at"]),
        )
    )

    # Others
    contrib_map: dict[str, dict[str, Any]] = {}

    def ensure_contrib(name: str) -> dict[str, Any]:
        if name not in contrib_map:
            contrib_map[name] = {
                "name": name,
                "issues": [],
                "open_prs": [],
                "merged_prs": [],
            }
        return contrib_map[name]

    for i in open_issues:
        for owner in i["other_owners"]:
            if owner.lower() == me_lower:
                continue
            ensure_contrib(owner)["issues"].append(i)
    for pr in open_prs:
        if pr["is_mine"]:
            continue
        ensure_contrib(pr["author"])["open_prs"].append(pr)
    for pr in merged_prs:
        if pr["is_mine"]:
            continue
        ensure_contrib(pr["author"])["merged_prs"].append(pr)

    contributors = list(contrib_map.values())
    for c in contributors:
        c["issues"].sort(key=lambda x: _parse_iso(x["updated_at"]), reverse=True)
    contributors.sort(
        key=lambda c: (-(len(c["open_prs"]) * 3 + len(c["issues"])), c["name"].lower())
    )

    others_issue_count = sum(
        1 for i in open_issues if i["other_owners"] and not i["is_tracking_epic"]
    )
    others_pr_count = sum(1 for p in open_prs if not p["is_mine"])

    conflicts = detect_conflicts(all_issues, open_prs, me, agents=[])

    epics_with_items = [e for e in epics if e["total"] > 0]
    epic_avg_pct = (
        round(sum(e["percent"] for e in epics_with_items) / len(epics_with_items))
        if epics_with_items
        else 0
    )
    closed_issues_count = len(all_issues) - len(open_issues)
    overall_issue_pct = (
        round((closed_issues_count / len(all_issues)) * 100) if all_issues else 0
    )
    velocity_24h = build_velocity_24h(merged_prs, now, hours=12)
    release_status = build_release_status(raw_releases, raw_preview, raw_gh_runs)

    return {
        "me": me,
        "repo": repo_slug,
        "collected_at": _iso_from_ts(now),
        "errors": list(errors or []),
        "all_issues_count": len(all_issues),
        "open_issues_count": len(open_issues),
        "closed_issues_count": closed_issues_count,
        "overall_issue_percent": overall_issue_pct,
        "issues_by_num": issues_by_num,
        "milestones": milestones,
        "milestone_avg_percent": milestone_pct,
        "modules": modules,
        "epics": epics,
        "epic_avg_percent": epic_avg_pct,
        "epics_open_count": sum(1 for e in epics if e["state"] == "OPEN"),
        "epics_closed_count": sum(1 for e in epics if e["state"] == "CLOSED"),
        "mine": {
            "issues": my_issues,
            "open_prs": my_open_prs,
            "ci_summary": {
                "success": my_ci_ok,
                "failure": my_ci_fail,
                "pending": my_ci_pending,
                "auto_merge": my_auto_merge,
            },
        },
        "remaining": {
            "total": len(remaining_issues),
            "claimable": bucket_counts["claimable"],
            "waiting_dep": bucket_counts["waiting_dep"],
            "needs_spec": bucket_counts["needs_spec"],
            "open_decision": bucket_counts["open_decision"],
            "blocked": bucket_counts["blocked"],
            "by_priority": dict(sorted(prio_counts.items(), key=lambda kv: prio_rank.get(kv[0], 9))),
            "by_area": dict(sorted(area_counts.items(), key=lambda kv: -kv[1])),
            "by_type": dict(sorted(type_counts.items(), key=lambda kv: -kv[1])),
            "by_milestone": dict(sorted(ms_counts.items())),
            "issues": remaining_issues,
        },
        "others": {
            "issue_count": others_issue_count,
            "pr_count": others_pr_count,
            "contributors": contributors,
        },
        "merged_prs": merged_prs,
        "gh_runs": raw_gh_runs,
        "velocity_24h": velocity_24h,
        "release_status": release_status,
        "merged_1h": {
            "mine": sum(1 for p in merged_prs if p["is_mine"] and p["merged_1h"]),
            "others": sum(1 for p in merged_prs if not p["is_mine"] and p["merged_1h"]),
        },
        "merged_24h": {
            "mine": sum(1 for p in merged_prs if p["is_mine"] and p["merged_24h"]),
            "others": sum(1 for p in merged_prs if not p["is_mine"] and p["merged_24h"]),
        },
        "conflicts": conflicts,
    }


def collect_github(repo_dir: str) -> dict[str, Any]:
    me = get_me(repo_dir)
    repo_slug = get_repo_slug(repo_dir)

    errors: list[str] = []
    non_fatal = {"gh_runs", "milestones", "releases", "preview_release"}
    tasks = {
        "issues": [
            "issue",
            "list",
            "--state",
            "all",
            "--limit",
            "500",
            "--json",
            "number,title,state,body,labels,assignees,milestone,updatedAt,createdAt,closedAt,url",
        ],
        "open_prs": [
            "pr",
            "list",
            "--state",
            "open",
            "--limit",
            "100",
            "--json",
            "number,title,author,headRefName,labels,isDraft,updatedAt,url,statusCheckRollup,autoMergeRequest,mergeStateStatus",
        ],
        "merged_prs": [
            "pr",
            "list",
            "--state",
            "merged",
            "--limit",
            "250",
            "--json",
            "number,title,author,headRefName,mergedAt,url",
        ],
        "milestones": [
            "api",
            f"repos/{repo_slug}/milestones?state=all&per_page=50",
        ],
        "gh_runs": [
            "run",
            "list",
            "--limit",
            "30",
            "--json",
            "databaseId,workflowName,status,conclusion,headBranch,event,createdAt,updatedAt,url",
        ],
        "releases": [
            "release",
            "list",
            "--limit",
            "5",
            "--json",
            "tagName,name,isPrerelease,publishedAt,url",
        ],
        "preview_release": [
            "release",
            "view",
            "preview",
            "--json",
            "tagName,name,publishedAt,url,assets",
        ],
    }

    raw: dict[str, Any] = {}
    with ThreadPoolExecutor(max_workers=7) as ex:
        futs = {ex.submit(_run_gh, cmd, repo_dir): k for k, cmd in tasks.items()}
        for fut, k in futs.items():
            ok, data = fut.result()
            if k == "preview_release":
                raw[k] = data if ok and isinstance(data, dict) else None
            elif ok and isinstance(data, list):
                raw[k] = data
            else:
                raw[k] = []
                if k not in non_fatal:
                    errors.append(f"{k}: {data}")

    roadmap_sections = parse_roadmap(repo_dir)
    return assemble_github_snapshot(
        raw_issues=raw["issues"],
        raw_open_prs=raw["open_prs"],
        raw_merged_prs=raw["merged_prs"],
        raw_milestones=raw["milestones"],
        raw_gh_runs=raw["gh_runs"],
        roadmap_sections=roadmap_sections,
        me=me,
        repo_slug=repo_slug,
        repo_dir=repo_dir,
        errors=errors,
        raw_releases=raw["releases"],
        raw_preview=raw["preview_release"],
    )
