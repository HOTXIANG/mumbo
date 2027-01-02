#!/usr/bin/env python3
"""Change-eligibility gate for scheduled Rolling Preview releases.

Zero-new-dependency Python 3 stdlib CLI invoked by
`.github/workflows/rolling-preview.yml` so scheduled runs only consume
Windows/macOS/Linux runners when packaged preview targets changed ahead of the
commit recorded in the live `preview` GitHub Release.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time
from typing import Callable, Iterable, List, Optional

COMMIT_SHA_RE = re.compile(r"from commit `([0-9a-fA-F]{40})`")
PUBLISHED_AT_RE = re.compile(
    r"Built automatically at `([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)`"
)
GATED_EVENTS = frozenset({"push", "schedule"})
ACTIVE_RUN_STATUSES = frozenset({"queued", "waiting", "pending", "in_progress", "requested"})

PACKAGED_EXACT_FILES = frozenset(
    {
        ".github/workflows/rolling-preview.yml",
        "scripts/rolling_preview_gate.py",
        "scripts/package-macos-dmg.sh",
        "scripts/generate_update_manifest.py",
        "scripts/perf_budget.py",
        "scripts/perf_budgets.json",
        "scripts/qa_real_user_gate.py",
    }
)


@dataclass(frozen=True)
class ReleaseLookupResult:
    status: str  # "ok" | "not_found" | "error"
    body: str = ""
    detail: str = ""


@dataclass(frozen=True)
class GateDecision:
    should_build: bool
    last_published_sha: str
    reason: str
    matched_files: tuple[str, ...] = ()


def parse_published_commit_sha(release_body: str) -> Optional[str]:
    """Extract the 40-char lowercase commit SHA recorded in the release body."""
    match = COMMIT_SHA_RE.search(release_body or "")
    if not match:
        return None
    return match.group(1).lower()


def parse_published_at(release_body: str) -> Optional[datetime]:
    """Extract the UTC publish timestamp recorded in the release body."""
    match = PUBLISHED_AT_RE.search(release_body or "")
    if not match:
        return None
    try:
        return datetime.fromisoformat(match.group(1).replace("Z", "+00:00")).astimezone(
            timezone.utc
        )
    except ValueError:
        return None


def _normalize_repo_path(path: str) -> str:
    norm = path.strip().replace("\\", "/")
    while norm.startswith("./"):
        norm = norm[2:]
    return norm


def is_packaged_preview_path(path: str) -> bool:
    """Return True if a repo-relative path affects Rolling Preview artifacts."""
    norm = _normalize_repo_path(path)
    if not norm:
        return False

    if norm in PACKAGED_EXACT_FILES:
        return True

    if norm.lower().endswith(".md"):
        return False

    if norm.startswith("server/"):
        return not norm.endswith("_test.go")

    if norm.startswith("core/"):
        return True

    if norm.startswith("clients/windows/"):
        return not norm.startswith("clients/windows/tests/")

    if norm.startswith("clients/linux/"):
        return True

    if norm.startswith("clients/apple/"):
        return not norm.startswith("clients/apple/Tests/") and not norm.startswith(
            "clients/apple/iOSApp/"
        )

    return False


def filter_packaged_preview_paths(paths: Iterable[str]) -> List[str]:
    """Return sorted unique paths matching packaged Rolling Preview targets."""
    normalized = (_normalize_repo_path(p) for p in paths)
    return sorted({p for p in normalized if is_packaged_preview_path(p)})


def fetch_release_body(repo: str, tag: str) -> ReleaseLookupResult:
    """Look up a GitHub Release body by tag via `gh api`."""
    try:
        proc = subprocess.run(
            ["gh", "api", f"repos/{repo}/releases/tags/{tag}"],
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError as exc:
        return ReleaseLookupResult(status="error", detail=f"gh invocation failed: {exc}")

    if proc.returncode != 0:
        err_text = f"{proc.stderr}\n{proc.stdout}".strip()
        if "404" in err_text or "Not Found" in err_text:
            return ReleaseLookupResult(status="not_found", detail=err_text or "release not found")
        return ReleaseLookupResult(status="error", detail=err_text or f"gh exited {proc.returncode}")

    try:
        payload = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        return ReleaseLookupResult(status="error", detail=f"invalid release JSON: {exc}")

    body = payload.get("body")
    return ReleaseLookupResult(status="ok", body=body if isinstance(body, str) else "")


def find_newer_active_run(repo: str, workflow_file: str, current_run_id: int) -> Optional[int]:
    """Return the highest active/queued run ID newer than current_run_id on main."""
    if current_run_id <= 0:
        return None
    try:
        proc = subprocess.run(
            [
                "gh",
                "api",
                f"repos/{repo}/actions/workflows/{workflow_file}/runs?branch=main&per_page=10",
            ],
            capture_output=True,
            text=True,
            check=False,
        )
    except OSError as exc:
        print(
            f"::warning::Failed to check newer workflow runs for {workflow_file}: {exc}",
            file=sys.stderr,
        )
        return None

    if proc.returncode != 0:
        detail = _sanitize_output_value(f"{proc.stderr} {proc.stdout}".strip())
        print(
            f"::warning::Failed to query newer workflow runs for {workflow_file}: {detail}",
            file=sys.stderr,
        )
        return None

    try:
        payload = json.loads(proc.stdout)
    except json.JSONDecodeError as exc:
        print(
            f"::warning::Invalid JSON querying newer workflow runs for {workflow_file}: {exc}",
            file=sys.stderr,
        )
        return None

    newer_ids: List[int] = []
    for run in payload.get("workflow_runs") or []:
        if not isinstance(run, dict):
            continue
        run_id = run.get("id")
        status = str(run.get("status") or "").lower()
        if isinstance(run_id, int) and run_id > current_run_id and status in ACTIVE_RUN_STATUSES:
            newer_ids.append(run_id)
    return max(newer_ids) if newer_ids else None


def git_commit_exists(sha: str) -> bool:
    proc = subprocess.run(
        ["git", "cat-file", "-e", f"{sha}^{{commit}}"],
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.returncode == 0


def git_is_ancestor(older_sha: str, newer_sha: str) -> bool:
    proc = subprocess.run(
        ["git", "merge-base", "--is-ancestor", older_sha, newer_sha],
        capture_output=True,
        text=True,
        check=False,
    )
    return proc.returncode == 0


def git_changed_files(base_sha: str, head_sha: str) -> List[str]:
    proc = subprocess.run(
        ["git", "diff", "--name-only", f"{base_sha}..{head_sha}"],
        capture_output=True,
        text=True,
        check=True,
    )
    return [line.strip() for line in proc.stdout.splitlines() if line.strip()]


def _sanitize_output_value(value: str) -> str:
    return value.replace("\r", " ").replace("\n", " ").strip()


def write_github_outputs(output_path: str, decision: GateDecision) -> None:
    """Append sanitized key=value outputs to a GitHub Actions output file."""
    entries = {
        "should_build": "true" if decision.should_build else "false",
        "last_published_sha": decision.last_published_sha,
        "reason": decision.reason,
    }
    with open(output_path, "a", encoding="utf-8") as fh:
        for key, value in entries.items():
            fh.write(f"{key}={_sanitize_output_value(value)}\n")


def write_step_summary(summary_path: str, decision: GateDecision, head_sha: str) -> None:
    """Append a concise Markdown summary to GITHUB_STEP_SUMMARY."""
    status_label = "BUILD" if decision.should_build else "SKIP"
    lines = [
        "### Rolling Preview Change Gate",
        "",
        f"- **Decision:** `{status_label}` (`should_build={str(decision.should_build).lower()}`)",
        f"- **Head SHA:** `{head_sha}`",
        f"- **Last Published SHA:** `{decision.last_published_sha or 'none'}`",
        f"- **Reason:** {decision.reason}",
    ]
    if decision.matched_files:
        preview_list = decision.matched_files[:20]
        lines.append(f"- **Matched packaged files ({len(decision.matched_files)}):**")
        for path in preview_list:
            lines.append(f"  - `{path}`")
        if len(decision.matched_files) > len(preview_list):
            lines.append(f"  - ... and {len(decision.matched_files) - len(preview_list)} more")
    lines.append("")
    with open(summary_path, "a", encoding="utf-8") as fh:
        fh.write("\n".join(lines))


def evaluate_gate(
    *,
    event_name: str,
    ref: str,
    head_sha: str,
    repo: str,
    release_tag: str = "preview",
    cooldown_seconds: int = 0,
    poll_interval_seconds: int = 30,
    current_run_id: int = 0,
    workflow_file: str = "rolling-preview.yml",
    lookup_release: Callable[[str, str], ReleaseLookupResult] = fetch_release_body,
    commit_exists: Callable[[str], bool] = git_commit_exists,
    is_ancestor: Callable[[str, str], bool] = git_is_ancestor,
    changed_files: Callable[[str, str], List[str]] = git_changed_files,
    newer_active_run: Callable[[str, str, int], Optional[int]] = find_newer_active_run,
    now_fn: Callable[[], datetime] = lambda: datetime.now(timezone.utc),
    sleep_fn: Callable[[float], None] = time.sleep,
) -> GateDecision:
    """Decide whether Rolling Preview build jobs should execute."""
    if event_name not in GATED_EVENTS:
        return GateDecision(
            should_build=True,
            last_published_sha="",
            reason=f"ungated event ({event_name})",
        )

    if ref and ref != "refs/heads/main":
        return GateDecision(
            should_build=False,
            last_published_sha="",
            reason=f"{event_name} event on non-main ref ({ref})",
        )

    head_norm = head_sha.strip().lower()
    lookup = lookup_release(repo, release_tag)
    last_sha: Optional[str] = None
    last_published_at: Optional[datetime] = None
    pending_reason = ""
    matched_files: tuple[str, ...] = ()

    if lookup.status == "not_found":
        pending_reason = f"release tag '{release_tag}' not found; initial build required"
    elif lookup.status == "error":
        detail = _sanitize_output_value(lookup.detail or "unknown error")
        print(
            f"::warning::Failed to query release '{release_tag}' in {repo}: {detail}. "
            "Skipping gated build until the next trigger.",
            file=sys.stderr,
        )
        return GateDecision(
            should_build=False,
            last_published_sha="",
            reason=f"transient error querying release '{release_tag}': {detail}",
        )
    else:
        last_sha = parse_published_commit_sha(lookup.body)
        last_published_at = parse_published_at(lookup.body)
        if not last_sha:
            pending_reason = f"release '{release_tag}' body has no 40-char commit SHA; rebuilding"
        elif last_sha == head_norm:
            return GateDecision(
                should_build=False,
                last_published_sha=last_sha,
                reason=f"HEAD {head_norm[:8]} is already published on '{release_tag}'",
            )
        elif not commit_exists(last_sha):
            pending_reason = (
                f"published commit {last_sha[:8]} not found in git history; rebuilding"
            )
        elif not is_ancestor(last_sha, head_norm):
            if is_ancestor(head_norm, last_sha):
                return GateDecision(
                    should_build=False,
                    last_published_sha=last_sha,
                    reason=(
                        f"refusing downgrade: HEAD {head_norm[:8]} is behind "
                        f"published {last_sha[:8]}"
                    ),
                )
            pending_reason = (
                f"history diverged between published {last_sha[:8]} and "
                f"HEAD {head_norm[:8]}; rebuilding"
            )
        else:
            try:
                changed = changed_files(last_sha, head_norm)
            except subprocess.CalledProcessError as exc:
                detail = _sanitize_output_value(str(exc))
                print(
                    f"::warning::Failed to diff {last_sha[:8]}..{head_norm[:8]}: {detail}. "
                    "Skipping gated build until the next trigger.",
                    file=sys.stderr,
                )
                return GateDecision(
                    should_build=False,
                    last_published_sha=last_sha,
                    reason=f"git diff failed for {last_sha[:8]}..{head_norm[:8]}: {detail}",
                )

            matched = filter_packaged_preview_paths(changed)
            if not matched:
                return GateDecision(
                    should_build=False,
                    last_published_sha=last_sha,
                    reason=(
                        f"no packaged preview targets changed in {last_sha[:8]}..{head_norm[:8]} "
                        f"({len(changed)} non-packaged file(s))"
                    ),
                )
            matched_files = tuple(matched)
            pending_reason = (
                f"{len(matched)} packaged preview file(s) changed in "
                f"{last_sha[:8]}..{head_norm[:8]}"
            )

    if current_run_id > 0:
        superseded = newer_active_run(repo, workflow_file, current_run_id)
        if superseded is not None:
            return GateDecision(
                should_build=False,
                last_published_sha=last_sha or "",
                reason=f"superseded by newer active/queued run {superseded} on main",
                matched_files=matched_files,
            )

    if cooldown_seconds > 0 and last_published_at is not None:
        deadline = last_published_at + timedelta(seconds=cooldown_seconds)
        logged_wait = False
        while True:
            remaining = (deadline - now_fn()).total_seconds()
            if remaining <= 0:
                break
            poll_step = max(float(poll_interval_seconds), 1.0)
            if not logged_wait:
                print(
                    f"cooldown active: waiting up to {int(remaining)}s until "
                    f"{deadline.strftime('%Y-%m-%dT%H:%M:%SZ')} "
                    f"(polling every {int(poll_step)}s)",
                    flush=True,
                )
                logged_wait = True
            sleep_fn(min(poll_step, remaining))
            if current_run_id > 0:
                superseded = newer_active_run(repo, workflow_file, current_run_id)
                if superseded is not None:
                    return GateDecision(
                        should_build=False,
                        last_published_sha=last_sha or "",
                        reason=(
                            f"superseded by newer active/queued run {superseded} "
                            "on main during cooldown"
                        ),
                        matched_files=matched_files,
                    )
        if logged_wait and current_run_id > 0:
            superseded = newer_active_run(repo, workflow_file, current_run_id)
            if superseded is not None:
                return GateDecision(
                    should_build=False,
                    last_published_sha=last_sha or "",
                    reason=f"superseded by newer active/queued run {superseded} on main",
                    matched_files=matched_files,
                )

    return GateDecision(
        should_build=True,
        last_published_sha=last_sha or "",
        reason=pending_reason,
        matched_files=matched_files,
    )


def _resolve_default_head_sha() -> str:
    proc = subprocess.run(
        ["git", "rev-parse", "HEAD"],
        capture_output=True,
        text=True,
        check=True,
    )
    return proc.stdout.strip()


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Check whether scheduled Rolling Preview builds should run."
    )
    parser.add_argument("--event-name", required=True)
    parser.add_argument("--ref", default="")
    parser.add_argument("--head-sha", default="")
    parser.add_argument("--repo", required=True)
    parser.add_argument("--release-tag", default="preview")
    parser.add_argument("--cooldown-seconds", type=int, default=0)
    parser.add_argument("--poll-interval-seconds", type=int, default=30)
    parser.add_argument("--current-run-id", type=int, default=0)
    parser.add_argument("--workflow-file", default="rolling-preview.yml")
    parser.add_argument("--github-output", default="")
    args = parser.parse_args(argv)

    head_sha = args.head_sha.strip() or _resolve_default_head_sha()
    decision = evaluate_gate(
        event_name=args.event_name.strip(),
        ref=args.ref.strip(),
        head_sha=head_sha,
        repo=args.repo.strip(),
        release_tag=args.release_tag.strip(),
        cooldown_seconds=max(0, args.cooldown_seconds),
        poll_interval_seconds=max(1, args.poll_interval_seconds),
        current_run_id=max(0, args.current_run_id),
        workflow_file=args.workflow_file.strip() or "rolling-preview.yml",
    )

    print(
        f"should_build={str(decision.should_build).lower()} "
        f"last_published_sha={decision.last_published_sha or 'none'} "
        f"reason={decision.reason}"
    )
    if decision.matched_files:
        for path in decision.matched_files[:20]:
            print(f"  matched: {path}")
        if len(decision.matched_files) > 20:
            print(f"  ... and {len(decision.matched_files) - 20} more")

    if args.github_output:
        write_github_outputs(args.github_output, decision)

    summary_path = os.environ.get("GITHUB_STEP_SUMMARY", "").strip()
    if summary_path and Path(summary_path).parent.exists():
        write_step_summary(summary_path, decision, head_sha)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
