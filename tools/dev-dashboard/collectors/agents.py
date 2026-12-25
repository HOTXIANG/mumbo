"""Collect Mumbo-scoped Antigravity agent/swarm/subagent trees, multi-toolchain stages, and git worktrees."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import time
from typing import Any
import urllib.error
import urllib.request

from .github_data import extract_issue_refs, get_repo_slug

BRAIN_DIR = Path.home() / ".gemini" / "antigravity" / "brain"
WORKTREES_DIR = Path.home() / ".gemini" / "antigravity" / "worktrees"

HEX_ID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
META_LINE_RE = re.compile(
    r"^(?:Created At|Completed At|Last Modified|Command exited with code):\s*",
    re.IGNORECASE,
)
CREATED_AT_RE = re.compile(r"Created At:\s*([0-9T:+\-.Z]+)")
COMPLETED_AT_RE = re.compile(r"Completed At:\s*([0-9T:+\-.Z]+)")
TASK_ID_FULL_RE = re.compile(r"task id:\s*([0-9a-f-]{36})/(task-\d+)", re.IGNORECASE)
TASK_REF_RE = re.compile(r"([0-9a-f-]{36})/(task-\d+)")

# Multi-toolchain stage classification (precedence: pr_ci_merge > test > compile > waiting > ai_thinking)
PR_CI_RE = re.compile(
    r"(?:agent-flow\.sh\s+pr-submit|gh\s+pr\s+(?:create|checks|merge|ready|view)|"
    r"ci-gate|auto-merge|refreshing checks status|some checks are still pending|"
    r"pr\s+#\d+\s+ci|merge\s+pr)",
    re.IGNORECASE,
)
TEST_RE = re.compile(
    r"(?:go\s+test|swift\s+test|cargo\s+test|nextest|node\s+--test|\bunittest\b|"
    r"test_governance|test_dev_dashboard|test_qa_real_user_gate|"
    r"qa_real_user_gate\.py|qa_win_real_user\.py|mcp_agent_e2e\.py|"
    r"make\s+test-(?:mcp-agent|real-user-gate|admin|server|apple|core|governance|all)|"
    r"dotnet\s+test|xcodebuild\s+.*test|"
    r"gradle\w*\s+.*test|\bctest\b|\bpytest\b|test result:|running\s+\d+\s+test)",
    re.IGNORECASE,
)
COMPILE_RE = re.compile(
    r"(?:go\s+(?:build|vet)|golangci-lint|swift\s+build|\bswiftc\b|xcodebuild|"
    r"dotnet\s+(?:build|publish)|package-macos-dmg\.sh|make\s+build-admin-embedded|"
    r"cargo\s+(?:build|check|clippy|fmt)|\brustc\b|\btsc\b|vite\s+build|"
    r"gradle\w*\s+.*assemble|validate_governance|make\s+lint|py_compile|"
    r"node\s+--check|compiling\s+|checking\s+)",
    re.IGNORECASE,
)
WAITING_RE = re.compile(
    r"(?:waiting for a message|waiting for any message|swarm_wait)",
    re.IGNORECASE,
)

STAGE_KEYS = ("ai_thinking", "compile", "test", "pr_ci_merge", "waiting")
_ACTIVITY_RANK = {
    "running": 0,
    "swarm_active": 1,
    "recent": 2,
    "idle": 3,
}

_TRANSCRIPT_CACHE: dict[str, tuple[int, int, int, dict[str, Any]]] = {}
_STAGE_CACHE: dict[str, tuple[int, int, int, float, dict[str, Any]]] = {}
_SCOPE_CACHE: dict[str, tuple[float, set[str]]] = {}


def _parse_iso(ts: str | None) -> float:
    if not ts:
        return 0.0
    try:
        return datetime.fromisoformat(str(ts).replace("Z", "+00:00")).timestamp()
    except Exception:
        return 0.0


def _iso_from_ts(ts: float) -> str:
    if not ts:
        return ""
    return datetime.fromtimestamp(ts, tz=timezone.utc).isoformat()


def _parse_board_time(ts: str | None) -> float:
    if not ts:
        return 0.0
    try:
        dt = datetime.strptime(ts.strip(), "%Y-%m-%d %H:%M:%S")
        return dt.timestamp()
    except Exception:
        return _parse_iso(ts)


def _read_json(path: Path) -> Any:
    try:
        with path.open("r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return None


def _shorten_text(text: str, limit: int = 240) -> str:
    cleaned = re.sub(r"\s+", " ", text or "").strip()
    if len(cleaned) <= limit:
        return cleaned
    return cleaned[: limit - 1] + "…"


def _clean_step_content(content: str, limit: int = 120) -> str:
    if not content:
        return ""
    lines = []
    for raw_ln in content.splitlines():
        ln = raw_ln.strip()
        if not ln:
            continue
        if META_LINE_RE.match(ln):
            continue
        if ln.startswith("<SYSTEM_MESSAGE>") or ln.startswith(
            "The following is a <SYSTEM_MESSAGE>"
        ):
            continue
        lines.append(ln)
    if not lines:
        return ""
    return _shorten_text(" ".join(lines[:3]), limit)


def _short_model(model: str) -> str:
    m = (model or "").strip().lower()
    if not m:
        return ""
    return m.replace("gemini-", "").replace("-preview", "")


def classify_stage(text: str) -> str:
    if not text:
        return "ai_thinking"
    if PR_CI_RE.search(text):
        return "pr_ci_merge"
    if TEST_RE.search(text):
        return "test"
    if COMPILE_RE.search(text):
        return "compile"
    if WAITING_RE.search(text):
        return "waiting"
    return "ai_thinking"


def _read_tail_lines(
    path: Path, max_lines: int = 30, chunk_size: int = 65536, max_bytes: int = 512 * 1024
) -> list[str]:
    if not path.is_file():
        return []
    try:
        with path.open("rb") as f:
            f.seek(0, os.SEEK_END)
            file_size = f.tell()
            if file_size == 0:
                return []
            buf = b""
            pos = file_size
            while pos > 0 and buf.count(b"\n") <= max_lines + 2:
                read_len = min(chunk_size, pos)
                pos -= read_len
                f.seek(pos)
                buf = f.read(read_len) + buf
                if len(buf) >= max_bytes:
                    break
            text = buf.decode("utf-8", errors="replace")
            lines = [ln for ln in text.splitlines() if ln.strip()]
            return lines[-max_lines:]
    except Exception:
        return []


def _read_head_bytes(path: Path, max_bytes: int = 16384) -> str:
    if not path.is_file():
        return ""
    try:
        with path.open("rb") as f:
            return f.read(max_bytes).decode("utf-8", errors="replace")
    except Exception:
        return ""


def _read_task_log_snippet(conv_id: str, task_short_id: str) -> tuple[str, str, float]:
    log_path = BRAIN_DIR / conv_id / ".system_generated" / "tasks" / f"{task_short_id}.log"
    if not log_path.is_file():
        return "", "", 0.0
    try:
        st = log_path.stat()
        mtime = st.st_mtime
        size = st.st_size
        with log_path.open("rb") as f:
            head = f.read(1024)
            tail = b""
            if size > 1024:
                f.seek(max(1024, size - 2048))
                tail = f.read(2048)
        head_s = head.decode("utf-8", errors="replace")
        tail_s = tail.decode("utf-8", errors="replace")
        combined = head_s + "\n" + tail_s
        last_line = ""
        for raw in reversed((tail_s if tail_s.strip() else head_s).splitlines()):
            ln = raw.strip()
            if ln:
                last_line = _shorten_text(ln, 110)
                break
        return combined, last_line, mtime
    except Exception:
        return "", "", 0.0


def _empty_stage(last_iso: str = "") -> dict[str, Any]:
    return {
        "stage": "waiting",
        "substage": "",
        "detail": "",
        "started_at": last_iso,
        "elapsed_sec": 0,
        "stats": {k: 0 for k in STAGE_KEYS},
        "total_active_sec": 0,
        "task_id": "",
        "task_owner_id": "",
        "last_task_id": "",
        "last_task_owner_id": "",
        "log_has_lock": False,
        "log_has_error": False,
        "log_has_hung_test": False,
        "log_error_line": "",
    }


def _analyze_stage_and_timing(
    conv_id: str, run_state: str, max_lines: int = 70
) -> dict[str, Any]:
    if not conv_id:
        return _empty_stage()

    full_path = BRAIN_DIR / conv_id / ".system_generated" / "logs" / "transcript_full.jsonl"
    compact_path = BRAIN_DIR / conv_id / ".system_generated" / "logs" / "transcript.jsonl"
    path = full_path if full_path.is_file() else compact_path
    if not path.is_file():
        return _empty_stage()

    try:
        st = path.stat()
    except Exception:
        return _empty_stage()

    now = time.time()
    cached = _STAGE_CACHE.get(conv_id)
    if (
        cached
        and cached[0] == st.st_mtime_ns
        and cached[1] == st.st_size
        and cached[2] >= max_lines
        and (now - cached[3]) < 10.0
    ):
        base = cached[4]
    else:
        lines = _read_tail_lines(path, max_lines=max_lines, chunk_size=131072, max_bytes=768 * 1024)
        parsed: list[dict[str, Any]] = []
        for ln in lines:
            try:
                obj = json.loads(ln)
                if isinstance(obj, dict):
                    parsed.append(obj)
            except Exception:
                continue

        stats = {k: 0.0 for k in STAGE_KEYS}
        if not parsed:
            return _empty_stage()

        pending_cmds: list[str] = []
        step_cmd_hint: dict[int, str] = {}
        bg_tasks: dict[str, dict[str, Any]] = {}
        finished_tasks: dict[str, float] = {}

        for obj in parsed:
            typ = str(obj.get("type") or "")
            created_ts = _parse_iso(obj.get("created_at"))
            content = obj.get("content") if isinstance(obj.get("content"), str) else ""

            if typ == "PLANNER_RESPONSE" and isinstance(obj.get("tool_calls"), list):
                pending_cmds = []
                for tc in obj["tool_calls"]:
                    if not isinstance(tc, dict):
                        continue
                    tname = str(tc.get("name") or "")
                    args = tc.get("args") if isinstance(tc.get("args"), dict) else {}
                    cmd = str(args.get("CommandLine") or "")
                    summ = str(args.get("toolSummary") or "")
                    hint = " ".join(p for p in (tname, summ, cmd) if p)
                    if hint:
                        pending_cmds.append(hint)
            elif typ == "GENERIC":
                if pending_cmds:
                    idx = obj.get("step_index")
                    if isinstance(idx, int):
                        step_cmd_hint[idx] = pending_cmds.pop(0)
                m_tid = TASK_ID_FULL_RE.search(content)
                if m_tid and str(obj.get("status") or "") == "RUNNING":
                    t_owner = m_tid.group(1)
                    t_short = m_tid.group(2)
                    t_key = f"{t_owner}/{t_short}"
                    idx = obj.get("step_index")
                    cmd_hint = step_cmd_hint.get(idx, "") if isinstance(idx, int) else ""
                    if not cmd_hint:
                        md = re.search(r"Task Description:\s*(.+)", content)
                        if md:
                            cmd_hint = md.group(1).strip()
                    m_cr = CREATED_AT_RE.search(content)
                    start_ts = _parse_iso(m_cr.group(1)) if m_cr else created_ts
                    bg_tasks[t_key] = {
                        "owner": t_owner,
                        "short_id": t_short,
                        "start_ts": start_ts or created_ts,
                        "cmd_hint": cmd_hint,
                    }

            if content:
                low = content.lower()
                for m_ref in TASK_REF_RE.finditer(content):
                    t_key = f"{m_ref.group(1)}/{m_ref.group(2)}"
                    if (
                        typ == "SYSTEM_MESSAGE"
                        or "was canceled" in low
                        or "cancelled" in low
                        or "completed" in low
                        or "exited with code" in low
                    ) and "tool is running as a background task" not in low:
                        if t_key in bg_tasks and t_key not in finished_tasks:
                            finished_tasks[t_key] = created_ts or now

        last_step_ts = 0.0
        last_step_stage = "ai_thinking"
        last_step_detail = ""
        turn_start_ts = 0.0

        for i, obj in enumerate(parsed):
            typ = str(obj.get("type") or "")
            src = str(obj.get("source") or "")
            created_ts = _parse_iso(obj.get("created_at"))
            next_ts = _parse_iso(parsed[i + 1].get("created_at")) if i + 1 < len(parsed) else 0.0
            content = obj.get("content") if isinstance(obj.get("content"), str) else ""
            if created_ts > last_step_ts:
                last_step_ts = created_ts

            if typ in ("USER_INPUT", "SYSTEM_MESSAGE") and created_ts > 0:
                turn_start_ts = created_ts

            if typ == "PLANNER_RESPONSE":
                if turn_start_ts == 0.0 and created_ts > 0:
                    turn_start_ts = created_ts
                if created_ts > 0 and next_ts > created_ts:
                    stats["ai_thinking"] += min(600.0, next_ts - created_ts)
                last_step_stage = "ai_thinking"
                if isinstance(obj.get("tool_calls"), list) and obj["tool_calls"]:
                    tc0 = obj["tool_calls"][0]
                    if isinstance(tc0, dict):
                        args0 = tc0.get("args") if isinstance(tc0.get("args"), dict) else {}
                        last_step_detail = _shorten_text(
                            str(args0.get("toolSummary") or tc0.get("name") or ""), 90
                        )
                elif content:
                    last_step_detail = _shorten_text(_clean_step_content(content, 90), 90)
            elif typ == "GENERIC":
                idx = obj.get("step_index")
                cmd_hint = step_cmd_hint.get(idx, "") if isinstance(idx, int) else ""
                stage_g = classify_stage(cmd_hint + " " + content[:400])
                m_cr = CREATED_AT_RE.search(content)
                m_co = COMPLETED_AT_RE.search(content)
                t0 = _parse_iso(m_cr.group(1)) if m_cr else created_ts
                t1 = _parse_iso(m_co.group(1)) if m_co else next_ts
                if t0 > 0 and t1 > t0:
                    stats[stage_g] += min(600.0, t1 - t0)
                last_step_stage = stage_g
                last_step_detail = (
                    _shorten_text(cmd_hint, 90)
                    if cmd_hint
                    else _shorten_text(_clean_step_content(content, 90), 90)
                )
            elif src == "SYSTEM":
                continue

        active_task: dict[str, Any] | None = None
        last_task_info = {"task_id": "", "task_owner_id": ""}
        for t_key, info in bg_tasks.items():
            owner = info["owner"]
            t_short = info["short_id"]
            start_ts = info["start_ts"]
            cmd_hint = info["cmd_hint"]
            last_task_info = {"task_id": t_short, "task_owner_id": owner}
            log_text, log_last, log_mtime = _read_task_log_snippet(owner, t_short)
            t_stage = classify_stage(cmd_hint + "\n" + log_text)
            if t_stage == "waiting":
                t_stage = "ai_thinking"

            if t_key in finished_tasks:
                end_ts = finished_tasks[t_key]
                if start_ts > 0 and end_ts > start_ts:
                    stats[t_stage] += min(3600.0, end_ts - start_ts)
            else:
                fresh_start = start_ts > 0 and (now - start_ts) <= 1200.0
                fresh_log = log_mtime > 0 and (now - log_mtime) <= 180.0
                if fresh_start or fresh_log:
                    has_lock = "blocking waiting for file lock" in log_text.lower()
                    m_hung = re.search(
                        r"(?:test\s+\S+\s+)?has been running for over \d+ seconds",
                        log_text,
                        re.IGNORECASE,
                    )
                    m_err = re.search(
                        r"(?:error: could not compile[^\n]*|error: failed to build archive[^\n]*|"
                        r"No space left on device[^\n]*|test result:\s*FAILED[^\n]*|error\[E\d+\][^\n]*|"
                        r"--- FAIL:[^\n]*|^FAIL\t[^\n]*|fatal error:[^\n]*)",
                        log_text,
                        re.IGNORECASE | re.MULTILINE,
                    )
                    m_lock = re.search(
                        r"Blocking waiting for file lock[^\n]*", log_text, re.IGNORECASE
                    )
                    err_line = ""
                    if m_err:
                        err_line = _shorten_text(m_err.group(0), 140)
                    elif m_hung:
                        err_line = _shorten_text(m_hung.group(0), 140)
                    elif m_lock:
                        err_line = _shorten_text(m_lock.group(0), 140)
                    cand = {
                        "stage": t_stage,
                        "substage": "bg_task",
                        "detail": log_last or _shorten_text(cmd_hint, 100) or f"后台任务 {t_short}",
                        "start_ts": start_ts or log_mtime or now,
                        "task_id": t_short,
                        "task_owner_id": owner,
                        "log_has_lock": has_lock,
                        "log_has_error": bool(m_err),
                        "log_has_hung_test": bool(m_hung),
                        "log_error_line": err_line,
                    }
                    if active_task is None or cand["start_ts"] >= active_task["start_ts"]:
                        active_task = cand

        base = {
            "stats": stats,
            "active_task": active_task,
            "last_task_info": last_task_info,
            "last_step_ts": last_step_ts,
            "last_step_stage": last_step_stage,
            "last_step_detail": last_step_detail,
            "turn_start_ts": turn_start_ts,
        }
        if len(_STAGE_CACHE) > 600:
            _STAGE_CACHE.clear()
        _STAGE_CACHE[conv_id] = (st.st_mtime_ns, st.st_size, max_lines, now, base)

    stats = {k: int(round(v)) for k, v in base["stats"].items()}
    active_task = base["active_task"]
    last_task_info = base.get("last_task_info") or {"task_id": "", "task_owner_id": ""}
    last_step_ts = base["last_step_ts"]
    last_step_stage = base["last_step_stage"]
    last_step_detail = base["last_step_detail"]
    turn_start_ts = base["turn_start_ts"]

    if active_task is not None:
        cur_stage = active_task["stage"]
        substage = "bg_task"
        detail = active_task["detail"]
        started_ts = active_task["start_ts"]
    elif run_state == "RUN_STATE_RUNNING":
        cur_stage = last_step_stage if last_step_stage != "waiting" else "ai_thinking"
        substage = "live"
        detail = last_step_detail or ("思考与规划输出中…" if cur_stage == "ai_thinking" else "")
        if cur_stage == "ai_thinking" and turn_start_ts > 0 and (now - turn_start_ts) <= 600:
            started_ts = turn_start_ts
        else:
            started_ts = last_step_ts or now
    else:
        cur_stage = "waiting"
        substage = "idle"
        detail = last_step_detail if WAITING_RE.search(last_step_detail) else ""
        started_ts = last_step_ts

    elapsed_sec = max(0, int(now - started_ts)) if started_ts > 0 else 0
    total_active_sec = sum(stats[k] for k in ("ai_thinking", "compile", "test", "pr_ci_merge"))

    return {
        "stage": cur_stage,
        "substage": substage,
        "detail": detail,
        "started_at": _iso_from_ts(started_ts) if started_ts > 0 else "",
        "elapsed_sec": elapsed_sec,
        "stats": stats,
        "total_active_sec": total_active_sec,
        "task_id": active_task["task_id"] if active_task else "",
        "task_owner_id": active_task["task_owner_id"] if active_task else "",
        "last_task_id": last_task_info.get("task_id", ""),
        "last_task_owner_id": last_task_info.get("task_owner_id", ""),
        "log_has_lock": bool(active_task["log_has_lock"]) if active_task else False,
        "log_has_error": bool(active_task["log_has_error"]) if active_task else False,
        "log_has_hung_test": bool(active_task["log_has_hung_test"]) if active_task else False,
        "log_error_line": str(active_task["log_error_line"]) if active_task else "",
    }


def _ls_call(method: str, body: dict[str, Any], timeout: float = 3.0) -> tuple[bool, Any]:
    addr = os.environ.get("ANTIGRAVITY_LS_ADDRESS", "").strip()
    csrf = os.environ.get("ANTIGRAVITY_CSRF_TOKEN", "").strip()
    if not addr or not csrf:
        return False, "missing_env"
    url = f"http://{addr}/product.v1.ConversationService/{method}"
    req = urllib.request.Request(
        url,
        data=json.dumps(body).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "Connect-Protocol-Version": "1",
            "x-antigravity-csrf-token": csrf,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return True, json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, ValueError, OSError) as exc:
        return False, type(exc).__name__


def _list_worktrees(repo_dir: str) -> list[dict[str, Any]]:
    try:
        out = subprocess.check_output(
            ["git", "-C", repo_dir, "worktree", "list", "--porcelain"],
            stderr=subprocess.DEVNULL,
            timeout=4,
            text=True,
        )
    except Exception:
        return []

    worktrees: list[dict[str, Any]] = []
    cur: dict[str, Any] = {}
    for line in out.splitlines() + [""]:
        if not line.strip():
            if cur.get("path"):
                worktrees.append(cur)
            cur = {}
            continue
        if line.startswith("worktree "):
            cur["path"] = line[len("worktree ") :].strip()
        elif line.startswith("HEAD "):
            cur["head"] = line[len("HEAD ") :].strip()
        elif line.startswith("branch "):
            ref = line[len("branch ") :].strip()
            if ref.startswith("refs/heads/"):
                ref = ref[len("refs/heads/") :]
            cur["branch"] = ref
        elif line.strip() == "detached":
            cur["detached"] = True
        elif line.strip() == "prunable":
            cur["prunable"] = True
    return worktrees


def _enrich_worktree(wt: dict[str, Any], mumbo_wt_root: str) -> dict[str, Any]:
    path = wt["path"]
    norm = os.path.normpath(path)
    now = time.time()
    enriched: dict[str, Any] = {
        "path": path,
        "name": os.path.basename(path),
        "branch": wt.get("branch") or ("(detached)" if wt.get("detached") else ""),
        "head": (wt.get("head") or "")[:9],
        "detached": bool(wt.get("detached")),
        "prunable": bool(wt.get("prunable")),
        "is_mumbo_wt": bool(mumbo_wt_root and norm.startswith(mumbo_wt_root + os.sep)),
        "dirty_count": 0,
        "dirty_age_minutes": None,
        "last_commit_sha": "",
        "last_commit_ts": 0.0,
        "commit_age_minutes": None,
        "last_commit_subject": "",
        "issues": extract_issue_refs(wt.get("branch")),
    }
    if enriched["prunable"] or not os.path.isdir(path):
        return enriched
    try:
        st = subprocess.check_output(
            ["git", "-C", path, "status", "--porcelain"],
            stderr=subprocess.DEVNULL,
            timeout=2,
            text=True,
        )
        dirty_lines = [ln for ln in st.splitlines() if ln.strip()]
        enriched["dirty_count"] = len(dirty_lines)
        newest_age: float | None = None
        for ln in dirty_lines[:40]:
            rel = ln[3:].strip()
            if " -> " in rel:
                rel = rel.split(" -> ", 1)[1].strip()
            full = os.path.join(path, rel)
            if os.path.exists(full):
                try:
                    age = max(0.0, (now - os.stat(full).st_mtime) / 60.0)
                    if newest_age is None or age < newest_age:
                        newest_age = age
                except OSError:
                    pass
        enriched["dirty_age_minutes"] = round(newest_age, 1) if newest_age is not None else None
    except Exception:
        pass
    try:
        log = subprocess.check_output(
            ["git", "-C", path, "log", "-1", "--format=%h|%ct|%s"],
            stderr=subprocess.DEVNULL,
            timeout=2,
            text=True,
        ).strip()
        parts = log.split("|", 2)
        if len(parts) == 3:
            cts = float(parts[1] or 0)
            enriched["last_commit_sha"] = parts[0]
            enriched["last_commit_ts"] = cts
            enriched["commit_age_minutes"] = round(max(0.0, (now - cts) / 60.0), 1) if cts else None
            enriched["last_commit_subject"] = parts[2]
            enriched["issues"] = sorted(
                set(enriched["issues"]) | set(extract_issue_refs(parts[2]))
            )
    except Exception:
        pass
    return enriched


def _map_worktrees(
    repo_dir: str,
    active_conv_ids: set[str] | None = None,
) -> tuple[dict[str, list[dict[str, Any]]], list[dict[str, Any]], dict[str, dict[str, Any]], list[dict[str, Any]]]:
    raw_wts = _list_worktrees(repo_dir)
    wt_root = str(WORKTREES_DIR) + os.sep
    repo_norm = os.path.normpath(repo_dir)
    mumbo_wt_root = os.path.normpath(os.path.join(os.path.dirname(repo_norm), "mumbo-wt"))

    by_conv: dict[str, list[dict[str, Any]]] = {}
    by_path: dict[str, dict[str, Any]] = {}
    standalone: list[dict[str, Any]] = []
    all_mumbo_wts: list[dict[str, Any]] = []
    to_enrich: list[tuple[str | None, dict[str, Any]]] = []

    for wt in raw_wts:
        p = os.path.normpath(wt.get("path", ""))
        if not p or p == repo_norm:
            continue
        if p.startswith(wt_root):
            rel = p[len(wt_root) :]
            conv_id = rel.split(os.sep, 1)[0]
            to_enrich.append((conv_id, wt))
        else:
            to_enrich.append((None, wt))

    def should_enrich(conv_id: str | None) -> bool:
        if active_conv_ids is None or conv_id is None:
            return True
        return conv_id in active_conv_ids

    enrich_targets = [(cid, wt) for cid, wt in to_enrich if should_enrich(cid)]
    skip_targets = [(cid, wt) for cid, wt in to_enrich if not should_enrich(cid)]

    with ThreadPoolExecutor(max_workers=8) as ex:
        fut_map = {ex.submit(_enrich_worktree, wt, mumbo_wt_root): cid for cid, wt in enrich_targets}
        for fut in as_completed(fut_map):
            cid = fut_map[fut]
            try:
                item = fut.result()
            except Exception:
                continue
            by_path[os.path.normpath(item["path"])] = item
            all_mumbo_wts.append(item)
            if cid:
                by_conv.setdefault(cid, []).append(item)
            else:
                standalone.append(item)

    for cid, wt in skip_targets:
        norm = os.path.normpath(wt["path"])
        item = {
            "path": wt["path"],
            "name": os.path.basename(wt["path"]),
            "branch": wt.get("branch") or ("(detached)" if wt.get("detached") else ""),
            "head": (wt.get("head") or "")[:9],
            "detached": bool(wt.get("detached")),
            "prunable": bool(wt.get("prunable")),
            "is_mumbo_wt": norm.startswith(mumbo_wt_root + os.sep),
            "dirty_count": 0,
            "dirty_age_minutes": None,
            "last_commit_sha": "",
            "last_commit_ts": 0.0,
            "commit_age_minutes": None,
            "last_commit_subject": "",
            "issues": extract_issue_refs(wt.get("branch")),
        }
        by_path[norm] = item
        all_mumbo_wts.append(item)
        if cid:
            by_conv.setdefault(cid, []).append(item)

    for cid in by_conv:
        by_conv[cid].sort(key=lambda x: x["name"])
    standalone.sort(key=lambda x: x["last_commit_ts"], reverse=True)
    all_mumbo_wts.sort(key=lambda x: (not x["is_mumbo_wt"], -x["last_commit_ts"]))
    return by_conv, standalone, by_path, all_mumbo_wts


def _conversation_mentions_repo(
    conv_id: str,
    conv_meta_text: str,
    repo_norm: str,
    repo_name: str,
    repo_slug: str,
    wt_by_conv: dict[str, list[dict[str, Any]]],
) -> bool:
    """Return True if a conversation clearly targets this repository."""
    needles = [n.lower() for n in (repo_norm, f"{repo_name}-wt", repo_slug) if n]
    meta_low = (conv_meta_text or "").lower()
    if any(n in meta_low for n in needles):
        return True
    if conv_id in wt_by_conv:
        return True

    # Check swarm members workspace paths & subagent workspaceUris
    swarm_dir = BRAIN_DIR / conv_id / ".system_generated" / "swarm"
    members = _read_json(swarm_dir / "members.json")
    if isinstance(members, dict):
        blob = json.dumps(members, ensure_ascii=False).lower()
        if any(n in blob for n in needles):
            return True

    sub_dir = BRAIN_DIR / conv_id / ".system_generated" / "subagents"
    if sub_dir.is_dir():
        for p in list(sub_dir.glob("*.json"))[:6]:
            data = _read_json(p)
            if isinstance(data, dict):
                blob = json.dumps(data.get("workspaceUris") or [], ensure_ascii=False).lower()
                if any(n in blob for n in needles):
                    return True

    # Check transcript head/tail snippet for repo path or slug
    tr_path = BRAIN_DIR / conv_id / ".system_generated" / "logs" / "transcript.jsonl"
    if tr_path.is_file():
        head = _read_head_bytes(tr_path, 16384).lower()
        if any(n in head for n in needles):
            return True
        tail = "\n".join(_read_tail_lines(tr_path, max_lines=8, chunk_size=16384, max_bytes=32768)).lower()
        if any(n in tail for n in needles):
            return True
    return False


def filter_conversations_for_repo(
    top_convs: list[dict[str, Any]],
    repo_dir: str,
    repo_slug: str,
    wt_by_conv: dict[str, list[dict[str, Any]]],
    self_conv_id: str = "",
    all_projects: bool = False,
) -> tuple[list[dict[str, Any]], str, int]:
    """Filter Antigravity conversations to this repo's projectId(s) or repo references."""
    if all_projects:
        return top_convs, "all_projects", 0

    repo_norm = os.path.normpath(repo_dir)
    repo_name = os.path.basename(repo_norm)
    slug_low = repo_slug.lower()
    repo_token = repo_name.lower()

    matched_project_ids: set[str] = set()
    matched_conv_ids: set[str] = set()

    # Fast cache for discovered projectIds (60s)
    cache_key = f"{repo_norm}|{slug_low}"
    now = time.time()
    cached_proj = _SCOPE_CACHE.get(cache_key)
    if cached_proj and (now - cached_proj[0]) < 60.0:
        matched_project_ids.update(cached_proj[1])

    # Count direct repo hits per projectId so a single cross-repo mention never pulls in
    # an entire unrelated workspace (e.g. mw-game).
    pid_total: dict[str, int] = {}
    pid_hits: dict[str, int] = {}
    self_pid = ""
    for c in top_convs:
        cid = str(c.get("id") or "")
        if not cid:
            continue
        md = c.get("metadata") or {}
        ann = c.get("annotations") or {}
        st = c.get("state") or {}
        pid = str(md.get("projectId") or "").strip()
        if pid:
            pid_total[pid] = pid_total.get(pid, 0) + 1
        title = str(ann.get("title") or "")
        summary = str(st.get("summary") or "")
        meta_text = f"{title} {summary}"

        is_hit = (
            (repo_token and re.search(rf"\b{re.escape(repo_token)}\b", title.lower()))
            or _conversation_mentions_repo(cid, meta_text, repo_norm, repo_name, slug_low, wt_by_conv)
        )
        if is_hit:
            matched_conv_ids.add(cid)
            if pid:
                pid_hits[pid] = pid_hits.get(pid, 0) + 1
            if self_conv_id and cid == self_conv_id and pid:
                self_pid = pid

    if self_pid:
        matched_project_ids.add(self_pid)
    for pid, hits in pid_hits.items():
        tot = pid_total.get(pid, hits)
        if hits >= 2 and (hits / max(tot, 1)) >= 0.4:
            matched_project_ids.add(pid)

    if matched_project_ids:
        _SCOPE_CACHE[cache_key] = (now, set(matched_project_ids))

    # Avoid polluting scope with unrelated projects: keep direct hits or verified projectIds
    filtered: list[dict[str, Any]] = []
    for c in top_convs:
        cid = str(c.get("id") or "")
        pid = str((c.get("metadata") or {}).get("projectId") or "").strip()
        if cid in matched_conv_ids or (pid and pid in matched_project_ids):
            filtered.append(c)

    filtered_out = max(0, len(top_convs) - len(filtered))
    return filtered, "repo_only", filtered_out


def _parse_transcript_tail(conv_id: str, max_lines: int = 20) -> dict[str, Any]:
    empty: dict[str, Any] = {
        "focus": "",
        "steps": [],
        "steps_done": 0,
        "steps_total": 0,
        "step_count": 0,
        "has_running_tool": False,
        "last_step_at": "",
        "last_action": "",
        "recent_steps": [],
        "mtime": 0.0,
    }
    if not conv_id:
        return empty
    path = BRAIN_DIR / conv_id / ".system_generated" / "logs" / "transcript.jsonl"
    if not path.is_file():
        return empty
    try:
        st = path.stat()
    except Exception:
        return empty

    cached = _TRANSCRIPT_CACHE.get(conv_id)
    if (
        cached
        and cached[0] == st.st_mtime_ns
        and cached[1] == st.st_size
        and cached[2] >= max_lines
    ):
        return cached[3]

    lines = _read_tail_lines(path, max_lines=max_lines)
    parsed: list[dict[str, Any]] = []
    for ln in lines:
        try:
            obj = json.loads(ln)
            if isinstance(obj, dict):
                parsed.append(obj)
        except Exception:
            continue

    result = dict(empty)
    result["mtime"] = st.st_mtime
    if not parsed:
        return result

    step_count = 0
    recent_steps: list[dict[str, Any]] = []
    running_action = ""
    latest_sub_action = ""
    has_running_tool = False
    now = time.time()

    finished_task_ids: set[str] = set()
    for obj in parsed:
        content = obj.get("content") if isinstance(obj.get("content"), str) else ""
        if not content:
            continue
        for m in TASK_REF_RE.finditer(content):
            tid = f"{m.group(1)}/{m.group(2)}"
            low = content.lower()
            if (
                obj.get("type") == "SYSTEM_MESSAGE"
                or "was canceled" in low
                or "cancelled" in low
                or "completed" in low
                or "exited with code" in low
            ) and "tool is running as a background task" not in low:
                finished_task_ids.add(tid)

    for idx, obj in enumerate(parsed):
        s_idx = obj.get("step_index")
        if isinstance(s_idx, int) and s_idx > step_count:
            step_count = s_idx
        src = str(obj.get("source") or "")
        typ = str(obj.get("type") or "")
        status = str(obj.get("status") or "")
        created_at = str(obj.get("created_at") or "")
        content = obj.get("content") if isinstance(obj.get("content"), str) else ""
        summary = _clean_step_content(content, limit=160)

        if idx >= max(0, len(parsed) - 10) and status == "RUNNING":
            created_ts = _parse_iso(created_at)
            m_tid = TASK_ID_FULL_RE.search(content)
            tid = f"{m_tid.group(1)}/{m_tid.group(2)}" if m_tid else ""
            is_fresh = (now - created_ts) <= 900 if created_ts else False
            is_done = bool(tid and tid in finished_task_ids)
            if is_fresh and not is_done:
                has_running_tool = True
                if summary:
                    running_action = _shorten_text(summary, 120)

        if src == "MODEL" and typ in ("GENERIC", "PLANNER_RESPONSE", "TOOL_CALL") and summary:
            latest_sub_action = _shorten_text(summary, 120)

        recent_steps.append(
            {
                "step_index": s_idx if isinstance(s_idx, int) else 0,
                "source": src,
                "type": typ,
                "status": status,
                "created_at": created_at,
                "summary": summary or (f"[{typ}]" if typ else ""),
            }
        )

    for ln in reversed(lines):
        if not result["focus"] and "update_focus" in ln:
            m = re.search(r'"focus"\s*:\s*"([^"]{2,120})"', ln)
            if m:
                result["focus"] = m.group(1)
        if not result["steps"] and '"steps"' in ln and '"title"' in ln:
            m = re.search(r'(\[\{"title":.*?\}\])', ln)
            if m:
                try:
                    steps = json.loads(m.group(1))
                    if isinstance(steps, list):
                        result["steps"] = steps
                        result["steps_total"] = len(steps)
                        result["steps_done"] = sum(
                            1 for s in steps if s.get("status") == "done"
                        )
                except Exception:
                    pass
        if result["focus"] and result["steps"]:
            break

    result["step_count"] = step_count
    result["has_running_tool"] = has_running_tool
    result["last_step_at"] = str(parsed[-1].get("created_at") or "")
    result["last_action"] = running_action or latest_sub_action or result["focus"]
    result["recent_steps"] = list(reversed(recent_steps[-20:]))

    if len(_TRANSCRIPT_CACHE) > 600:
        _TRANSCRIPT_CACHE.clear()
    _TRANSCRIPT_CACHE[conv_id] = (st.st_mtime_ns, st.st_size, max_lines, result)
    return result


def _parse_board_tail(conv_id: str, max_lines: int = 40) -> dict[str, Any]:
    path = BRAIN_DIR / conv_id / ".system_generated" / "swarm" / "board.jsonl"
    if not path.is_file():
        return {
            "exists": False,
            "messages": [],
            "last_seq": 0,
            "last_time": "",
            "last_ts": 0.0,
            "latest_post": None,
            "latest_substantive": None,
            "last_post_by_agent": {},
        }
    lines = _read_tail_lines(path, max_lines=max_lines)
    messages: list[dict[str, Any]] = []
    last_post_by_agent: dict[str, dict[str, Any]] = {}
    for ln in lines:
        try:
            obj = json.loads(ln)
            msg = {
                "seq": int(obj.get("seq", 0) or 0),
                "agent": str(obj.get("agent", "")),
                "text": str(obj.get("text", "")),
                "time": str(obj.get("time", "")),
            }
            messages.append(msg)
            if msg["agent"]:
                last_post_by_agent[msg["agent"]] = {
                    "seq": msg["seq"],
                    "time": msg["time"],
                    "text": _shorten_text(msg["text"], 140),
                }
        except Exception:
            continue
    last_seq = messages[-1]["seq"] if messages else 0
    last_time = messages[-1]["time"] if messages else ""
    last_ts = _parse_board_time(last_time)
    if not last_ts:
        try:
            last_ts = path.stat().st_mtime
        except Exception:
            last_ts = 0.0
    latest_post = messages[-1] if messages else None
    latest_sub = None
    for m in reversed(messages):
        if m["agent"] != "monitor":
            latest_sub = m
            break
    if latest_sub is None:
        latest_sub = latest_post
    return {
        "exists": True,
        "messages": messages,
        "last_seq": last_seq,
        "last_time": last_time,
        "last_ts": last_ts,
        "latest_post": latest_post,
        "latest_substantive": latest_sub,
        "last_post_by_agent": last_post_by_agent,
    }


def _load_subagent_files(conv_id: str) -> list[dict[str, Any]]:
    sub_dir = BRAIN_DIR / conv_id / ".system_generated" / "subagents"
    if not sub_dir.is_dir():
        return []
    out: list[dict[str, Any]] = []
    for p in sorted(sub_dir.glob("*.json")):
        data = _read_json(p)
        if not isinstance(data, dict):
            continue
        desc = data.get("subagentDescriptor") or {}
        ws_uris = data.get("workspaceUris") or []
        ws_path = ""
        if ws_uris and isinstance(ws_uris[0], str):
            ws_path = ws_uris[0].replace("file://", "")
        out.append(
            {
                "conversation_id": str(data.get("conversationId") or ""),
                "name": str(desc.get("role") or desc.get("typeName") or p.stem[:8]),
                "type_name": str(desc.get("typeName") or "subagent"),
                "state": str(data.get("state") or ""),
                "killed": data.get("state") == "SUBAGENT_STATE_KILLED",
                "workspace": ws_path,
                "workspaces": ws_uris,
                "spawn_step_index": data.get("spawnStepIndex"),
            }
        )
    return out


def _count_grandchildren(conv_id: str) -> tuple[int, list[dict[str, Any]]]:
    if not conv_id:
        return 0, []
    sub_dir = BRAIN_DIR / conv_id / ".system_generated" / "subagents"
    if not sub_dir.is_dir():
        return 0, []
    items = _load_subagent_files(conv_id)
    alive = [
        {
            "conversation_id": it["conversation_id"],
            "short_id": it["conversation_id"][:8],
            "name": it["name"],
            "type_name": it["type_name"],
            "killed": it["killed"],
        }
        for it in items
    ]
    return len(alive), alive[:10]


def _normalize_ws_path(ws_raw: str) -> str:
    if not ws_raw:
        return ""
    if ws_raw.startswith("file://"):
        ws_raw = ws_raw[len("file://") :]
    return os.path.normpath(ws_raw)


def _read_swarm_and_subagents(
    conv_id: str,
    self_run_state: str,
    parent_transcript: dict[str, Any],
    child_state_map: dict[str, dict[str, Any]],
    wt_by_conv: dict[str, list[dict[str, Any]]],
    wt_by_path: dict[str, dict[str, Any]],
    repo_norm: str,
    board_tail_lines: int = 40,
    transcript_pool: ThreadPoolExecutor | None = None,
    analyze_stages: bool = True,
) -> dict[str, Any]:
    swarm_dir = BRAIN_DIR / conv_id / ".system_generated" / "swarm"
    swarm_json = _read_json(swarm_dir / "swarm.json")
    is_swarm = isinstance(swarm_json, dict)
    members_json = _read_json(swarm_dir / "members.json") if is_swarm else None
    plan_json = _read_json(swarm_dir / "plan.json") if is_swarm else None
    board = (
        _parse_board_tail(conv_id, max_lines=board_tail_lines)
        if is_swarm
        else {
            "exists": False,
            "messages": [],
            "last_seq": 0,
            "last_time": "",
            "last_ts": 0.0,
            "latest_post": None,
            "latest_substantive": None,
            "last_post_by_agent": {},
        }
    )

    conv_wts = wt_by_conv.get(conv_id, [])
    local_wt_map = {os.path.normpath(w["path"]): w for w in conv_wts}

    goal = {"title": "", "line": ""}
    tasks: dict[str, str] = {}
    threads: list[dict[str, Any]] = []
    worker_thread_map: dict[str, str] = {}
    if isinstance(plan_json, dict):
        g = plan_json.get("goal") or {}
        if isinstance(g, dict):
            goal = {"title": str(g.get("title") or ""), "line": str(g.get("line") or "")}
        if isinstance(plan_json.get("tasks"), dict):
            tasks = {str(k): str(v) for k, v in plan_json["tasks"].items()}
        if isinstance(plan_json.get("threads"), list):
            for t in plan_json["threads"]:
                if isinstance(t, dict):
                    threads.append(t)
                    t_title = str(t.get("title") or t.get("id") or "")
                    for tname in t.get("tasks") or []:
                        worker_thread_map[str(tname)] = t_title

    swarm_title = ""
    coord_member: dict[str, Any] = {}
    raw_workers: list[tuple[str, dict[str, Any]]] = []
    worker_cids: set[str] = set()
    if isinstance(members_json, dict):
        swarm_title = str(members_json.get("title") or "")
        members = members_json.get("members") or {}
        if isinstance(members, dict):
            for name, m in members.items():
                if not isinstance(m, dict):
                    continue
                if name == "coordinator":
                    coord_member = m
                    continue
                mcid = str(m.get("conversation_id") or "")
                if mcid:
                    worker_cids.add(mcid)
                raw_workers.append((name, m))

    raw_subagents = _load_subagent_files(conv_id)
    seen_sub_cids: set[str] = set(worker_cids)
    non_swarm_subs: list[dict[str, Any]] = []
    for sa in raw_subagents:
        scid = sa["conversation_id"]
        if scid and scid in worker_cids:
            continue
        if scid:
            seen_sub_cids.add(scid)
        non_swarm_subs.append(sa)

    for kcid, ks in child_state_map.items():
        if kcid in seen_sub_cids:
            continue
        title_k = ks.get("title") or ks.get("summary") or kcid[:8]
        non_swarm_subs.append(
            {
                "conversation_id": kcid,
                "name": _shorten_text(title_k, 60),
                "type_name": "child",
                "state": ks.get("runState") or "",
                "killed": False,
                "workspace": "",
                "workspaces": [],
                "spawn_step_index": None,
            }
        )
        seen_sub_cids.add(kcid)

    tr_targets: dict[str, str] = {}
    for _name, m in raw_workers:
        killed = bool(m.get("killed")) or m.get("phase") == "KILLED"
        mcid = str(m.get("conversation_id") or "")
        if mcid and not killed:
            tr_targets[mcid] = child_state_map.get(mcid, {}).get("runState", "")
    for sa in non_swarm_subs:
        scid = sa["conversation_id"]
        if scid and not sa["killed"]:
            tr_targets[scid] = child_state_map.get(scid, {}).get("runState", "")

    tr_map: dict[str, dict[str, Any]] = {}
    stage_map: dict[str, dict[str, Any]] = {}
    if tr_targets:
        if transcript_pool is not None:
            futs_tr = {
                transcript_pool.submit(_parse_transcript_tail, tcid, 12): tcid
                for tcid in tr_targets
            }
            futs_st = (
                {
                    transcript_pool.submit(_analyze_stage_and_timing, tcid, rs, 70): tcid
                    for tcid, rs in tr_targets.items()
                }
                if analyze_stages
                else {}
            )
            for fut in as_completed(futs_tr):
                tcid = futs_tr[fut]
                try:
                    tr_map[tcid] = fut.result()
                except Exception:
                    pass
            for fut in as_completed(futs_st):
                tcid = futs_st[fut]
                try:
                    stage_map[tcid] = fut.result()
                except Exception:
                    pass
        else:
            for tcid, rs in tr_targets.items():
                tr_map[tcid] = _parse_transcript_tail(tcid, max_lines=12)
                if analyze_stages:
                    stage_map[tcid] = _analyze_stage_and_timing(tcid, rs, max_lines=70)

    def _find_wt(ws_raw: str) -> dict[str, Any] | None:
        norm = _normalize_ws_path(ws_raw)
        if not norm or norm == repo_norm:
            return None
        return local_wt_map.get(norm) or wt_by_path.get(norm)

    parent_stage = (
        _analyze_stage_and_timing(conv_id, self_run_state, max_lines=70)
        if analyze_stages
        else _empty_stage(parent_transcript.get("last_step_at", ""))
    )

    workers: list[dict[str, Any]] = []
    last_post_by_agent = board.get("last_post_by_agent") or {}
    for name, m in raw_workers:
        mcid = str(m.get("conversation_id") or "")
        child = child_state_map.get(mcid, {})
        run_state = child.get("runState", "")
        killed = bool(m.get("killed")) or m.get("phase") == "KILLED"
        tr = tr_map.get(mcid) or {}
        st_info = stage_map.get(mcid) or _empty_stage(child.get("updateTime", ""))
        has_bg = (not killed) and (
            bool(tr.get("has_running_tool")) or st_info.get("substage") == "bg_task"
        )
        is_run = (not killed) and run_state == "RUN_STATE_RUNNING"

        if killed:
            status = "killed"
        elif is_run:
            status = "running"
        elif has_bg:
            status = "bg_running"
        else:
            status = "waiting"

        ws_raw = str(m.get("workspace") or "")
        wt_info = _find_wt(ws_raw)
        gc_count, gc_list = _count_grandchildren(mcid) if not killed else (0, [])

        workers.append(
            {
                "name": name,
                "conversation_id": mcid,
                "short_id": mcid[:8] if mcid else "",
                "role": str(m.get("role") or "worker"),
                "phase": str(m.get("phase") or ""),
                "wake_mode": str(m.get("wake_mode") or ""),
                "model": str(m.get("model") or ""),
                "model_short": _short_model(str(m.get("model") or "")),
                "killed": killed,
                "run_state": run_state or ("KILLED" if killed else "UNKNOWN"),
                "is_running": is_run,
                "has_running_tool": has_bg,
                "status": status,
                "stage": st_info,
                "update_time": child.get("updateTime", "") or tr.get("last_step_at", ""),
                "last_read_seq": int(m.get("last_read_seq") or 0),
                "task": tasks.get(name, ""),
                "thread": worker_thread_map.get(name, ""),
                "last_board": last_post_by_agent.get(name),
                "step_count": int(tr.get("step_count") or 0),
                "last_action": str(tr.get("last_action") or ""),
                "focus": str(tr.get("focus") or ""),
                "workspace": ws_raw,
                "branch": wt_info["branch"] if wt_info else "",
                "dirty_count": wt_info["dirty_count"] if wt_info else 0,
                "worktree_name": wt_info["name"] if wt_info else "",
                "last_commit_sha": wt_info["last_commit_sha"] if wt_info else "",
                "last_commit_subject": _shorten_text(wt_info["last_commit_subject"], 80)
                if wt_info
                else "",
                "children_count": gc_count,
                "children": gc_list,
            }
        )

    w_rank = {"running": 0, "bg_running": 1, "waiting": 2, "killed": 3}
    workers.sort(
        key=lambda w: (w_rank.get(w["status"], 9), -_parse_iso(w["update_time"]), w["name"])
    )

    subagents: list[dict[str, Any]] = []
    for sa in non_swarm_subs:
        scid = sa["conversation_id"]
        child = child_state_map.get(scid, {})
        run_state = child.get("runState", "")
        killed = bool(sa["killed"])
        tr = tr_map.get(scid) or {}
        st_info = stage_map.get(scid) or _empty_stage(child.get("updateTime", ""))
        has_bg = (not killed) and (
            bool(tr.get("has_running_tool")) or st_info.get("substage") == "bg_task"
        )
        is_run = (not killed) and run_state == "RUN_STATE_RUNNING"

        if killed:
            status = "killed"
        elif is_run:
            status = "running"
        elif has_bg:
            status = "bg_running"
        else:
            status = "alive"

        wt_info = _find_wt(sa["workspace"])
        gc_count, gc_list = _count_grandchildren(scid) if not killed else (0, [])

        subagents.append(
            {
                "conversation_id": scid,
                "short_id": scid[:8] if scid else "",
                "name": sa["name"],
                "type_name": sa["type_name"],
                "killed": killed,
                "run_state": run_state or ("KILLED" if killed else "UNKNOWN"),
                "is_running": is_run,
                "has_running_tool": has_bg,
                "status": status,
                "stage": st_info,
                "update_time": child.get("updateTime", "") or tr.get("last_step_at", ""),
                "step_count": int(tr.get("step_count") or 0),
                "last_action": str(tr.get("last_action") or ""),
                "focus": str(tr.get("focus") or ""),
                "workspace": sa["workspace"],
                "branch": wt_info["branch"] if wt_info else "",
                "dirty_count": wt_info["dirty_count"] if wt_info else 0,
                "children_count": gc_count,
                "children": gc_list,
            }
        )

    s_rank = {"running": 0, "bg_running": 1, "alive": 2, "killed": 3}
    subagents.sort(
        key=lambda s: (s_rank.get(s["status"], 9), -_parse_iso(s["update_time"]), s["name"])
    )

    alive_workers = [w for w in workers if not w["killed"]]
    w_running = sum(1 for w in alive_workers if w["status"] == "running")
    w_bg = sum(1 for w in alive_workers if w["status"] == "bg_running")
    w_waiting = sum(1 for w in alive_workers if w["status"] == "waiting")
    w_killed = sum(1 for w in workers if w["killed"])

    swarm_obj: dict[str, Any] | None = None
    if is_swarm:
        now_s = time.time()
        alive_names = {w["name"] for w in alive_workers if w["name"] != "monitor"} | {"coordinator"}
        msgs = board.get("messages") or []
        last_seq_by_agent: dict[str, int] = {}
        for m in msgs:
            last_seq_by_agent[m["agent"]] = max(last_seq_by_agent.get(m["agent"], 0), m["seq"])
        latest_stall = None
        for m in reversed(msgs):
            if m["agent"] == "monitor" and "[stall]" in m["text"].lower():
                m_t = re.search(r"@([a-z0-9_-]+)", m["text"], re.IGNORECASE)
                target = m_t.group(1) if m_t else ""
                m_ts = _parse_board_time(m["time"])
                if m_ts and (now_s - m_ts) <= 3600 and last_seq_by_agent.get(target, 0) <= m["seq"]:
                    latest_stall = {
                        "seq": m["seq"],
                        "target": target,
                        "time": m["time"],
                        "elapsed_sec": max(0, int(now_s - m_ts)),
                        "text": _shorten_text(m["text"], 160),
                    }
                    break
        unanswered_mentions: list[dict[str, Any]] = []
        mention_re = re.compile(r"@([a-z0-9_-]+)", re.IGNORECASE)
        for m in reversed(msgs[-15:]):
            if m["agent"] == "monitor":
                continue
            m_ts = _parse_board_time(m["time"])
            if not m_ts or (now_s - m_ts) > 7200:
                continue
            for mm in mention_re.finditer(m["text"]):
                to_name = mm.group(1)
                if to_name in alive_names and to_name != m["agent"]:
                    if last_seq_by_agent.get(to_name, 0) <= m["seq"]:
                        unanswered_mentions.append(
                            {
                                "seq": m["seq"],
                                "from": m["agent"],
                                "to": to_name,
                                "time": m["time"],
                                "elapsed_sec": max(0, int(now_s - m_ts)),
                                "text": _shorten_text(m["text"], 140),
                            }
                        )
            if len(unanswered_mentions) >= 5:
                break
        unanswered_mentions.sort(key=lambda x: -x["elapsed_sec"])

        latest_post = board["latest_post"]
        latest_sub = board["latest_substantive"]
        swarm_obj = {
            "title": swarm_title,
            "created_at": str(swarm_json.get("created_at") or ""),
            "goal": goal,
            "tasks": tasks,
            "threads": threads,
            "board_seq": board["last_seq"],
            "board_time": board["last_time"],
            "stall_info": {
                "latest_stall": latest_stall,
                "unanswered_mentions": unanswered_mentions,
            },
            "latest_post": (
                {
                    "seq": latest_post["seq"],
                    "agent": latest_post["agent"],
                    "time": latest_post["time"],
                    "text": _shorten_text(latest_post["text"], 220),
                }
                if latest_post
                else None
            ),
            "latest_substantive": (
                {
                    "seq": latest_sub["seq"],
                    "agent": latest_sub["agent"],
                    "time": latest_sub["time"],
                    "text": _shorten_text(latest_sub["text"], 220),
                }
                if latest_sub
                else None
            ),
            "coordinator": {
                "conversation_id": conv_id,
                "run_state": self_run_state,
                "model": str(coord_member.get("model") or ""),
                "model_short": _short_model(str(coord_member.get("model") or "")),
                "wake_mode": str(coord_member.get("wake_mode") or ""),
                "phase": str(coord_member.get("phase") or ""),
                "has_running_tool": bool(parent_transcript.get("has_running_tool"))
                or parent_stage.get("substage") == "bg_task",
                "last_action": str(parent_transcript.get("last_action") or ""),
                "step_count": int(parent_transcript.get("step_count") or 0),
                "stage": parent_stage,
            },
            "workers": workers,
            "alive_count": len(alive_workers),
            "running_count": w_running,
            "bg_running_count": w_bg,
            "waiting_count": w_waiting,
            "killed_count": w_killed,
        }

    return {
        "is_swarm": is_swarm,
        "swarm_title": swarm_title,
        "swarm_created_at": str(swarm_json.get("created_at") or "") if is_swarm else "",
        "swarm": swarm_obj,
        "subagents": subagents,
        "parent_stage": parent_stage,
        "goal": goal,
        "tasks": tasks,
        "threads": threads,
        "workers": workers,
        "alive_workers": alive_workers,
        "board": board,
        "worktrees": conv_wts,
    }


def _fallback_top_convs() -> list[dict[str, Any]]:
    if not BRAIN_DIR.is_dir():
        return []
    entries: list[tuple[float, str]] = []
    for p in BRAIN_DIR.iterdir():
        if not p.is_dir() or not HEX_ID_RE.match(p.name):
            continue
        sys_dir = p / ".system_generated"
        if not sys_dir.is_dir():
            continue
        swarm_dir = sys_dir / "swarm"
        if (
            not (swarm_dir / "swarm.json").is_file()
            and not (sys_dir / "logs" / "transcript.jsonl").is_file()
        ):
            continue
        try:
            mtime = p.stat().st_mtime
            for cand in (
                swarm_dir / "board.jsonl",
                swarm_dir / "members.json",
                sys_dir / "logs" / "transcript.jsonl",
            ):
                if cand.is_file():
                    mtime = max(mtime, cand.stat().st_mtime)
        except Exception:
            continue
        entries.append((mtime, p.name))
    entries.sort(reverse=True)
    return [
        {
            "id": cid,
            "metadata": {"createTime": ""},
            "annotations": {"title": ""},
            "state": {
                "summary": "",
                "runState": "RUN_STATE_UNKNOWN",
                "updateTime": _iso_from_ts(mtime),
            },
        }
        for mtime, cid in entries[:60]
    ]


def _fetch_children_map(parent_ids: list[str]) -> dict[str, list[dict[str, Any]]]:
    result: dict[str, list[dict[str, Any]]] = {}
    if not parent_ids:
        return result

    def fetch_one(cid: str) -> tuple[str, list[dict[str, Any]]]:
        ok, data = _ls_call(
            "ListConversations",
            {"pageSize": 50, "parentConversationId": cid},
            timeout=2.5,
        )
        if ok and isinstance(data, dict):
            return cid, data.get("conversations") or []
        return cid, []

    with ThreadPoolExecutor(max_workers=8) as ex:
        for cid, ch in ex.map(fetch_one, parent_ids):
            result[cid] = ch
    return result


def read_station_ledger(conv_id: str) -> dict[str, Any] | None:
    """Optionally read a Zhongbao station ledger JSON in the conversation scratch dir."""
    scratch_dir = BRAIN_DIR / conv_id / "scratch"
    if not scratch_dir.is_dir():
        return None
    for p in sorted(scratch_dir.glob("*.json")):
        data = _read_json(p)
        if not isinstance(data, dict):
            continue
        orders = data.get("orders")
        if not isinstance(orders, dict) or not isinstance(data.get("max_riders"), int):
            continue
        active_statuses = {"ASSIGNED", "DEVELOPING", "REWORK", "REVIEWING", "WAITING_CI", "READY_MERGE"}
        vals = list(orders.values())
        return {
            "file": p.name,
            "max_riders": int(data.get("max_riders") or 0),
            "claim_label": str(data.get("claim_label") or ""),
            "paused": bool(data.get("paused")),
            "active_count": sum(1 for o in vals if isinstance(o, dict) and o.get("status") in active_statuses),
            "merged_count": sum(1 for o in vals if isinstance(o, dict) and o.get("status") == "MERGED"),
            "special_count": sum(1 for o in vals if isinstance(o, dict) and o.get("status") == "SPECIAL"),
            "updated_at": str(data.get("updated_at") or ""),
        }
    return None


def classify_activity_state(
    parent_running: bool,
    child_running: bool,
    is_swarm: bool,
    alive_workers: list[dict[str, Any]],
    alive_subs: list[dict[str, Any]],
    last_activity_ts: float,
    now_ts: float,
) -> str:
    """Classify top-level agent state, ignoring stale monitor-only swarms (>2h old)."""
    if parent_running or child_running:
        return "running"
    non_monitor_alive = [w for w in alive_workers if w.get("name") != "monitor"]
    recent_2h = (now_ts - last_activity_ts) <= 7200
    has_active_swarm_phase = (
        is_swarm
        and recent_2h
        and any(w.get("phase") == "RUNNING" for w in non_monitor_alive)
    )
    has_recent_alive_sub = any(
        (now_ts - _parse_iso(s.get("update_time"))) <= 7200 for s in alive_subs
    )
    if has_active_swarm_phase or has_recent_alive_sub:
        return "swarm_active"
    if (now_ts - last_activity_ts) <= 86400:
        return "recent"
    return "idle"


def collect_agents(repo_dir: str, all_projects: bool = False) -> dict[str, Any]:
    now = time.time()
    repo_norm = os.path.normpath(repo_dir)
    repo_slug = get_repo_slug(repo_dir)
    self_conv_id = os.environ.get("ANTIGRAVITY_CONVERSATION_ID", "").strip()

    ok, data = _ls_call(
        "ListConversations",
        {"pageSize": 100, "includeArchived": False},
        timeout=3.5,
    )
    ls_api_online = ok and isinstance(data, dict)
    ls_error = "" if ls_api_online else str(data)
    raw_top_convs = (data.get("conversations") or []) if ls_api_online else _fallback_top_convs()

    raw_conv_ids = {str(c.get("id") or "") for c in raw_top_convs if c.get("id")}
    wt_by_conv, standalone_wts, wt_by_path, all_mumbo_wts = _map_worktrees(
        repo_dir, active_conv_ids=raw_conv_ids
    )

    top_convs, scope_mode, filtered_out_count = filter_conversations_for_repo(
        raw_top_convs,
        repo_dir=repo_dir,
        repo_slug=repo_slug,
        wt_by_conv=wt_by_conv,
        self_conv_id=self_conv_id,
        all_projects=all_projects,
    )

    child_targets: list[str] = []
    if ls_api_online:
        for idx, c in enumerate(top_convs):
            cid = str(c.get("id") or "")
            if not cid:
                continue
            upd_ts = _parse_iso((c.get("state") or {}).get("updateTime"))
            is_swarm = (BRAIN_DIR / cid / ".system_generated" / "swarm" / "swarm.json").is_file()
            has_subs = (BRAIN_DIR / cid / ".system_generated" / "subagents").is_dir()
            if is_swarm or has_subs or (now - upd_ts <= 86400 and idx < 30):
                child_targets.append(cid)

    children_by_parent = _fetch_children_map(child_targets) if ls_api_online else {}

    # Build lookup of ../mumbo-wt/ worktrees by issue & branch for linking
    wt_by_issue: dict[int, list[dict[str, Any]]] = {}
    for w in all_mumbo_wts:
        if w.get("is_mumbo_wt"):
            for inum in w.get("issues") or []:
                wt_by_issue.setdefault(int(inum), []).append(w)

    agents: list[dict[str, Any]] = []
    with ThreadPoolExecutor(max_workers=8) as tr_pool:
        for c in top_convs:
            cid = str(c.get("id") or "")
            if not cid:
                continue
            st = c.get("state") or {}
            ann = c.get("annotations") or {}
            md = c.get("metadata") or {}
            self_run_state = str(st.get("runState") or "RUN_STATE_UNKNOWN")
            conv_upd_ts = _parse_iso(st.get("updateTime"))
            should_analyze = (
                self_run_state == "RUN_STATE_RUNNING"
                or (now - conv_upd_ts) <= 86400
                or (BRAIN_DIR / cid / ".system_generated" / "swarm" / "swarm.json").is_file()
            )

            ch_list = children_by_parent.get(cid, [])
            child_state_map = {
                str(k.get("id") or ""): {
                    "runState": str((k.get("state") or {}).get("runState") or ""),
                    "updateTime": str((k.get("state") or {}).get("updateTime") or ""),
                    "title": str((k.get("annotations") or {}).get("title") or ""),
                    "summary": str((k.get("state") or {}).get("summary") or ""),
                }
                for k in ch_list
                if k.get("id")
            }

            transcript = _parse_transcript_tail(cid, max_lines=20)
            info = _read_swarm_and_subagents(
                cid,
                self_run_state=self_run_state,
                parent_transcript=transcript,
                child_state_map=child_state_map,
                wt_by_conv=wt_by_conv,
                wt_by_path=wt_by_path,
                repo_norm=repo_norm,
                board_tail_lines=40,
                transcript_pool=tr_pool,
                analyze_stages=should_analyze,
            )

            swarm_obj = info["swarm"]
            alive_workers = info["alive_workers"]
            non_monitor_workers = [w for w in alive_workers if w.get("name") != "monitor"]
            monitor_alive = any(w.get("name") == "monitor" for w in alive_workers)
            subagents = info["subagents"]
            alive_subs = [s for s in subagents if not s["killed"]]
            parent_stage = info["parent_stage"]

            board_ts = info["board"]["last_ts"]
            last_activity_ts = max(conv_upd_ts, board_ts, transcript["mtime"])
            for ks in child_state_map.values():
                last_activity_ts = max(last_activity_ts, _parse_iso(ks.get("updateTime")))
            for w in alive_workers:
                last_activity_ts = max(last_activity_ts, _parse_iso(w.get("update_time")))
            for s in alive_subs:
                last_activity_ts = max(last_activity_ts, _parse_iso(s.get("update_time")))

            w_running = sum(1 for w in non_monitor_workers if w["status"] == "running")
            w_bg = sum(1 for w in non_monitor_workers if w["status"] == "bg_running")
            w_killed = sum(1 for w in info["workers"] if w["killed"])
            s_running = sum(1 for s in alive_subs if s["status"] == "running")
            s_bg = sum(1 for s in alive_subs if s["status"] == "bg_running")

            known_cids = {w["conversation_id"] for w in info["workers"] if w["conversation_id"]} | {
                s["conversation_id"] for s in subagents if s["conversation_id"]
            }
            extra_running = sum(
                1
                for kcid, ks in child_state_map.items()
                if kcid not in known_cids and ks.get("runState") == "RUN_STATE_RUNNING"
            )

            parent_running = (
                self_run_state == "RUN_STATE_RUNNING"
                or bool(transcript.get("has_running_tool"))
                or parent_stage.get("substage") == "bg_task"
            )
            child_running = (w_running + w_bg + s_running + s_bg + extra_running) > 0

            recent_24h = (now - last_activity_ts) <= 86400
            activity_state = classify_activity_state(
                parent_running=parent_running,
                child_running=child_running,
                is_swarm=info["is_swarm"],
                alive_workers=alive_workers,
                alive_subs=alive_subs,
                last_activity_ts=last_activity_ts,
                now_ts=now,
            )
            station_ledger = read_station_ledger(cid) if info["is_swarm"] else None

            title = (
                str(ann.get("title") or "").strip()
                or info["swarm_title"]
                or _shorten_text(str(st.get("summary") or ""), 80)
                or cid[:8]
            )
            summary = _shorten_text(str(st.get("summary") or ""), 180)
            latest_sub = info["board"]["latest_substantive"]
            latest_post = info["board"]["latest_post"]
            board_texts = [m["text"] for m in info["board"]["messages"][-6:]]
            wt_branches = [w["branch"] for w in info["worktrees"]]
            wt_subjects = [w["last_commit_subject"] for w in info["worktrees"]]
            sub_names = [s["name"] for s in subagents[:12]]
            sub_branches = [s["branch"] for s in subagents if s["branch"]]

            linked_issues = extract_issue_refs(
                title,
                info["swarm_title"],
                summary,
                info["goal"]["title"],
                info["goal"]["line"],
                *wt_branches,
                *wt_subjects,
                *sub_names,
                *sub_branches,
                *board_texts,
            )

            # Attach matching ../mumbo-wt/ worktrees by issue ref if not already attached
            attached_wts = list(info["worktrees"])
            attached_paths = {w["path"] for w in attached_wts}
            for inum in linked_issues:
                for mw in wt_by_issue.get(inum, []):
                    if mw["path"] not in attached_paths:
                        attached_wts.append(mw)
                        attached_paths.add(mw["path"])

            agents.append(
                {
                    "id": cid,
                    "short_id": cid[:8],
                    "title": title,
                    "swarm_title": info["swarm_title"],
                    "summary": summary,
                    "is_self": bool(self_conv_id and cid == self_conv_id),
                    "is_swarm": info["is_swarm"],
                    "run_state": self_run_state,
                    "activity_state": activity_state,
                    "is_running": activity_state == "running",
                    "is_active": activity_state in ("running", "swarm_active"),
                    "recent_24h": recent_24h,
                    "create_time": str(md.get("createTime") or ""),
                    "update_time": str(st.get("updateTime") or ""),
                    "last_activity_ts": last_activity_ts,
                    "last_activity_iso": _iso_from_ts(last_activity_ts),
                    "stage": parent_stage,
                    "goal": info["goal"],
                    "focus": transcript["focus"],
                    "last_action": transcript["last_action"],
                    "has_running_tool": bool(transcript.get("has_running_tool"))
                    or parent_stage.get("substage") == "bg_task",
                    "step_count": int(transcript.get("step_count") or 0),
                    "steps_done": transcript["steps_done"],
                    "steps_total": transcript["steps_total"],
                    "active_workers": len(non_monitor_workers),
                    "monitor_alive": monitor_alive,
                    "station_ledger": station_ledger,
                    "running_workers": w_running + s_running + extra_running,
                    "bg_running_workers": w_bg + s_bg,
                    "killed_workers": w_killed,
                    "subagents_alive": len(alive_subs),
                    "subagents_total": len(subagents),
                    "total_children": len(ch_list),
                    "swarm": swarm_obj,
                    "workers": alive_workers,
                    "subagents": subagents,
                    "board_seq": info["board"]["last_seq"],
                    "board_time": info["board"]["last_time"],
                    "latest_post": (
                        {
                            "seq": latest_post["seq"],
                            "agent": latest_post["agent"],
                            "time": latest_post["time"],
                            "text": _shorten_text(latest_post["text"], 220),
                        }
                        if latest_post
                        else None
                    ),
                    "latest_substantive": (
                        {
                            "seq": latest_sub["seq"],
                            "agent": latest_sub["agent"],
                            "time": latest_sub["time"],
                            "text": _shorten_text(latest_sub["text"], 220),
                        }
                        if latest_sub
                        else None
                    ),
                    "worktrees": [
                        {
                            "path": w["path"],
                            "name": w["name"],
                            "branch": w["branch"],
                            "is_mumbo_wt": bool(w.get("is_mumbo_wt")),
                            "dirty_count": w["dirty_count"],
                            "last_commit_sha": w["last_commit_sha"],
                            "last_commit_subject": _shorten_text(w["last_commit_subject"], 90),
                            "issues": w["issues"],
                        }
                        for w in attached_wts
                    ],
                    "issues": linked_issues,
                }
            )

    agents.sort(
        key=lambda a: (_ACTIVITY_RANK.get(a["activity_state"], 9), -a["last_activity_ts"])
    )

    return {
        "ls_api_online": ls_api_online,
        "ls_error": ls_error,
        "scope_mode": scope_mode,
        "filtered_out_count": filtered_out_count,
        "collected_at": _iso_from_ts(now),
        "summary": {
            "total": len(agents),
            "running_top": sum(1 for a in agents if a["is_running"]),
            "running_top_excl_self": sum(1 for a in agents if a["is_running"] and not a["is_self"]),
            "active_agents": sum(1 for a in agents if a["is_active"]),
            "active_swarms": sum(1 for a in agents if a["is_swarm"] and a["is_active"]),
            "recent_24h": sum(1 for a in agents if a["recent_24h"]),
            "swarms": sum(1 for a in agents if a["is_swarm"]),
            "active_workers": sum(
                a["active_workers"] for a in agents if a["is_active"]
            ),
            "running_workers": sum(
                a["running_workers"] for a in agents if a["is_active"]
            ),
            "bg_running_workers": sum(a["bg_running_workers"] for a in agents),
            "subagents_alive": sum(
                a["subagents_alive"] for a in agents if a["is_active"] or a["recent_24h"]
            ),
            "subagents_total": sum(
                a["subagents_total"] for a in agents if a["is_active"] or a["recent_24h"]
            ),
            "standalone_worktrees": len(standalone_wts),
            "mumbo_worktrees": len(all_mumbo_wts),
        },
        "agents": agents,
        "standalone_worktrees": standalone_wts,
        "mumbo_worktrees": all_mumbo_wts,
    }


def _find_parent_and_roster(conv_id: str) -> tuple[str, str, str]:
    if not BRAIN_DIR.is_dir():
        return "", "", ""
    for sw_members in BRAIN_DIR.glob("*/.system_generated/swarm/members.json"):
        data = _read_json(sw_members)
        if not isinstance(data, dict):
            continue
        members = data.get("members") or {}
        if isinstance(members, dict):
            for name, m in members.items():
                if (
                    isinstance(m, dict)
                    and m.get("conversation_id") == conv_id
                    and name != "coordinator"
                ):
                    return sw_members.parents[2].name, name, str(m.get("workspace") or "")
    for sub_file in BRAIN_DIR.glob("*/.system_generated/subagents/*.json"):
        data = _read_json(sub_file)
        if isinstance(data, dict) and data.get("conversationId") == conv_id:
            desc = data.get("subagentDescriptor") or {}
            ws_uris = data.get("workspaceUris") or []
            ws = ws_uris[0].replace("file://", "") if ws_uris and isinstance(ws_uris[0], str) else ""
            return (
                sub_file.parents[2].name,
                str(desc.get("role") or desc.get("typeName") or ""),
                ws,
            )
    return "", "", ""


def get_agent_detail(conv_id: str, repo_dir: str) -> dict[str, Any] | None:
    if not HEX_ID_RE.match(conv_id or ""):
        return None
    conv_dir = BRAIN_DIR / conv_id
    if not conv_dir.is_dir():
        return None

    repo_norm = os.path.normpath(repo_dir)
    ok_conv, conv_data = _ls_call("GetConversation", {"conversationId": conv_id}, timeout=2.5)
    conv_obj = conv_data if (ok_conv and isinstance(conv_data, dict)) else {}
    if "conversation" in conv_obj and isinstance(conv_obj["conversation"], dict):
        conv_obj = conv_obj["conversation"]

    md = conv_obj.get("metadata") or {}
    st = conv_obj.get("state") or {}
    ann = conv_obj.get("annotations") or {}
    self_run_state = str(st.get("runState") or "RUN_STATE_UNKNOWN")

    parent_id = str(md.get("parentConversationId") or "")
    worker_name = ""
    worker_ws = ""
    if not parent_id:
        parent_id, worker_name, worker_ws = _find_parent_and_roster(conv_id)
    else:
        p_members = _read_json(
            BRAIN_DIR / parent_id / ".system_generated" / "swarm" / "members.json"
        )
        if isinstance(p_members, dict):
            for name, m in (p_members.get("members") or {}).items():
                if isinstance(m, dict) and m.get("conversation_id") == conv_id:
                    worker_name = name
                    worker_ws = str(m.get("workspace") or "")
                    break
        if not worker_name:
            sub_dir = BRAIN_DIR / parent_id / ".system_generated" / "subagents"
            if sub_dir.is_dir():
                for sf in sub_dir.glob("*.json"):
                    sd = _read_json(sf)
                    if isinstance(sd, dict) and sd.get("conversationId") == conv_id:
                        desc = sd.get("subagentDescriptor") or {}
                        worker_name = str(desc.get("role") or desc.get("typeName") or "")
                        ws_uris = sd.get("workspaceUris") or []
                        if ws_uris and isinstance(ws_uris[0], str):
                            worker_ws = ws_uris[0].replace("file://", "")
                        break

    ok_ch, ch_data = _ls_call(
        "ListConversations",
        {"pageSize": 50, "parentConversationId": conv_id},
        timeout=2.5,
    )
    ch_list = (ch_data.get("conversations") or []) if (ok_ch and isinstance(ch_data, dict)) else []
    child_state_map = {
        str(k.get("id") or ""): {
            "runState": str((k.get("state") or {}).get("runState") or ""),
            "updateTime": str((k.get("state") or {}).get("updateTime") or ""),
            "title": str((k.get("annotations") or {}).get("title") or ""),
            "summary": str((k.get("state") or {}).get("summary") or ""),
        }
        for k in ch_list
        if k.get("id")
    }

    wt_targets = {conv_id}
    if parent_id:
        wt_targets.add(parent_id)
    wt_by_conv, _, wt_by_path, _ = _map_worktrees(repo_dir, active_conv_ids=wt_targets)

    transcript = _parse_transcript_tail(conv_id, max_lines=30)
    info = _read_swarm_and_subagents(
        conv_id,
        self_run_state=self_run_state,
        parent_transcript=transcript,
        child_state_map=child_state_map,
        wt_by_conv=wt_by_conv,
        wt_by_path=wt_by_path,
        repo_norm=repo_norm,
        board_tail_lines=40,
        analyze_stages=True,
    )

    worktrees = list(info["worktrees"])
    if not worktrees and worker_ws:
        norm_ws = _normalize_ws_path(worker_ws)
        if norm_ws in wt_by_path:
            worktrees = [wt_by_path[norm_ws]]
        elif parent_id and parent_id in wt_by_conv:
            worktrees = [
                w for w in wt_by_conv[parent_id] if _normalize_ws_path(w["path"]) == norm_ws
            ]

    parent_board_mentions: list[dict[str, Any]] = []
    if parent_id and not info["is_swarm"]:
        p_board = _parse_board_tail(parent_id, max_lines=60)
        if p_board["exists"]:
            needle = f"@{worker_name}" if worker_name else ""
            matched = []
            for m in reversed(p_board["messages"]):
                if worker_name and (m["agent"] == worker_name or (needle and needle in m["text"])):
                    matched.append(m)
                if len(matched) >= 15:
                    break
            parent_board_mentions = matched

    title = (
        str(ann.get("title") or "").strip()
        or (worker_name if parent_id else "")
        or info["swarm_title"]
        or _shorten_text(str(st.get("summary") or ""), 80)
        or conv_id[:8]
    )

    return {
        "id": conv_id,
        "short_id": conv_id[:8],
        "parent_id": parent_id,
        "parent_short_id": parent_id[:8] if parent_id else "",
        "worker_name": worker_name,
        "title": title,
        "swarm_title": info["swarm_title"],
        "summary": str(st.get("summary") or ""),
        "run_state": self_run_state,
        "has_running_tool": bool(transcript.get("has_running_tool"))
        or info["parent_stage"].get("substage") == "bg_task",
        "update_time": str(st.get("updateTime") or transcript.get("last_step_at") or ""),
        "is_swarm": info["is_swarm"],
        "swarm_created_at": info["swarm_created_at"],
        "swarm": info["swarm"],
        "subagents": info["subagents"],
        "stage": info["parent_stage"],
        "goal": info["goal"],
        "tasks": info["tasks"],
        "threads": info["threads"],
        "focus": transcript["focus"],
        "last_action": transcript["last_action"],
        "step_count": int(transcript.get("step_count") or 0),
        "steps": transcript["steps"],
        "recent_steps": transcript["recent_steps"],
        "workers": info["workers"],
        "worktrees": worktrees,
        "board": list(reversed(info["board"]["messages"])),
        "board_seq": info["board"]["last_seq"],
        "parent_board_mentions": parent_board_mentions,
    }
