#!/usr/bin/env python3
"""Zero-dependency validator for Mumbo Issue executability and PR governance."""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Dict, List, Optional, Tuple

HEADING_RE = re.compile(r"^\s{0,3}(#{2,3})\s+(.+?)\s*#*\s*$")
COMMENT_RE = re.compile(r"<!--.*?-->", re.DOTALL)
FENCE_RE = re.compile(r"```.*?```", re.DOTALL)
CHECKBOX_RE = re.compile(r"^\s*[-*]\s+\[[ xX]\]\s+\S+", re.MULTILINE)
CONVENTIONAL_PR_RE = re.compile(
    r"^(feat|fix|docs|refactor|test|ci|chore|perf|build|style|revert)"
    r"(\([a-z0-9._/-]+\))?!?: .{3,}$"
)
ISSUE_LINK_RE = re.compile(
    r"(?i)\b(?:closes?|closed|fix(?:es|ed)?|resolves?|resolved|part\s+of)\s+#(\d+)\b"
)

# Concrete repo path/file/module reference patterns
PATH_REF_RE = re.compile(
    r"(?:"
    r"`[^`]*(?:/|\.(?:go|rs|swift|kt|kts|cs|ts|tsx|js|mjs|cjs|py|sh|ya?ml|json|md|toml|csproj|gradle))[^`]*`"
    r"|(?:^|[\s(`\[])(?:server|core|protocol|clients|deploy|scripts|docs|\.github)/[A-Za-z0-9._/*-]+"
    r"|(?:^|[\s(`\[])(?:AGENTS\.md|CLAUDE\.md|CONTRIBUTING\.md|README\.md|Makefile|\.gitignore|\.mcp\.json)"
    r")",
    re.MULTILINE,
)

# Opaque chat-only references that break cold-start agent executability
OPAQUE_REF_PATTERNS: List[Tuple[str, re.Pattern[str]]] = [
    ("as discussed earlier", re.compile(r"(?i)\bas\s+discussed\s+earlier\b")),
    ("as we discussed", re.compile(r"(?i)\bas\s+we\s+discussed\b")),
    ("see chat", re.compile(r"(?i)\bsee\s+(?:the\s+)?chat\b")),
    ("per our chat", re.compile(r"(?i)\bper\s+(?:our|the)\s+chat\b")),
    ("如刚才所说", re.compile(r"如刚才所说")),
    ("上面聊的", re.compile(r"上面聊的")),
    ("如上讨论", re.compile(r"如上讨论")),
    ("见聊天记录", re.compile(r"见聊天记录")),
]

FORBIDDEN_FILE_PATTERNS: List[Tuple[str, re.Pattern[str]]] = [
    ("local-only AGENTS.local.md", re.compile(r"(^|/)AGENTS\.local\.md$")),
    ("local-only *.local.md", re.compile(r"(^|/)[^/]+\.local\.md$")),
    (".DS_Store metadata file", re.compile(r"(^|/)\.DS_Store$")),
    (
        "secret .env file",
        re.compile(r"(^|/)\.env(?:\.(?!example$|sample$).+)?$"),
    ),
]

NOISE_VALUES = {
    "",
    "n/a",
    "na",
    "tbd",
    "todo",
    "none",
    "_no response_",
    "no response",
}

GOAL_KEYS = (
    "background",
    "goal",
    "summary",
    "problem",
    "motivation",
    "describe the bug",
    "context",
    "背景",
    "目标",
    "概述",
    "问题描述",
    "动机",
)

SCOPE_KEYS = (
    "scope",
    "code entrypoints",
    "entrypoints",
    "entry points",
    "affected files",
    "suspected",
    "proposed solution",
    "范围",
    "入口",
    "代码入口",
    "涉及文件",
)

NON_GOAL_KEYS = (
    "non-goal",
    "non goal",
    "out of scope",
    "boundaries",
    "不做",
    "非目标",
    "边界",
)

ACCEPTANCE_KEYS = (
    "acceptance criteria",
    "acceptance",
    "definition of done",
    "验收标准",
    "完成标准",
    "完成定义",
)

VERIFICATION_KEYS = (
    "verification",
    "verification commands",
    "test evidence",
    "testing",
    "test plan",
    "验证命令",
    "验证",
    "测试",
)


def strip_comments(text: str) -> str:
    return COMMENT_RE.sub("", text)


def parse_sections(markdown: str) -> List[Tuple[str, str]]:
    """Parse ## and ### headings into ordered (normalized_heading, body) pairs."""
    cleaned = strip_comments(markdown).replace("\r\n", "\n")
    sections: List[Tuple[str, str]] = []
    current_heading = ""
    current_lines: List[str] = []

    for line in cleaned.split("\n"):
        m = HEADING_RE.match(line)
        if m:
            if current_heading:
                sections.append((current_heading, "\n".join(current_lines).strip()))
            current_heading = m.group(2).strip()
            current_lines = []
        else:
            current_lines.append(line)

    if current_heading:
        sections.append((current_heading, "\n".join(current_lines).strip()))
    return sections


def find_sections(
    sections: List[Tuple[str, str]], keywords: Tuple[str, ...]
) -> List[Tuple[str, str]]:
    matched: List[Tuple[str, str]] = []
    for heading, body in sections:
        lower = heading.lower()
        if any(k in lower for k in keywords):
            matched.append((heading, body))
    return matched


def is_meaningful(text: str) -> bool:
    stripped = strip_comments(text).strip()
    if not stripped:
        return False
    plain = re.sub(r"```[a-zA-Z0-9_-]*|```", "", stripped).strip()
    plain = re.sub(r"^[-*]\s*", "", plain, flags=re.MULTILINE).strip()
    return plain.lower() not in NOISE_VALUES and len(plain) >= 3


def has_command(text: str) -> bool:
    """Return True if text contains a fenced code block with a command or inline command."""
    for match in FENCE_RE.finditer(text):
        block = match.group(0)
        lines = block.split("\n")[1:-1]
        for line in lines:
            s = line.strip()
            if s and not s.startswith("#") and not s.startswith("//"):
                return True
    inline_matches = re.findall(r"`([^`\n]{3,})`", text)
    command_prefixes = (
        "go ",
        "cargo ",
        "swift ",
        "node ",
        "npm ",
        "pnpm ",
        "npx ",
        "python",
        "ruby ",
        "bash ",
        "sh ",
        "make ",
        "git ",
        "gh ",
        "curl ",
        "./",
        "cd ",
        "test ",
        "for ",
    )
    for item in inline_matches:
        s = item.strip()
        if s.startswith(command_prefixes):
            return True
    return False


def has_non_goal_statement(
    sections: List[Tuple[str, str]], raw_text: str
) -> bool:
    for _, body in find_sections(sections, NON_GOAL_KEYS):
        if is_meaningful(body):
            return True
    for line in strip_comments(raw_text).splitlines():
        lower = line.lower()
        if re.search(
            r"(?:non[- ]?goal|out of scope|explicitly not|do not touch|do not modify|不做|非目标|不修改|不涉及)",
            lower,
        ):
            if len(line.strip()) >= 8:
                return True
    return False


def check_issue(body: str) -> Dict[str, object]:
    errors: List[str] = []
    cleaned = strip_comments(body or "")
    sections = parse_sections(cleaned)

    # 1. Background / Goal / Summary / Problem (exclude Non-Goals headings)
    goal_sections = [
        (h, b)
        for h, b in find_sections(sections, GOAL_KEYS)
        if not any(nk in h.lower() for nk in NON_GOAL_KEYS)
    ]
    if not any(is_meaningful(b) for _, b in goal_sections):
        errors.append(
            "Missing meaningful Background & Goal / Summary / Problem section "
            "(e.g. `## Background & Goal` or `## 背景与目标`)."
        )

    # 2. Scope & Concrete Code Entrypoints
    scope_sections = find_sections(sections, SCOPE_KEYS)
    scope_text = "\n".join(b for _, b in scope_sections)
    if not scope_sections or not is_meaningful(scope_text):
        errors.append(
            "Missing Scope & Code Entrypoints section "
            "(e.g. `## Scope & Code Entrypoints` or `## 范围与代码入口`)."
        )
    elif not PATH_REF_RE.search(scope_text):
        errors.append(
            "Scope & Code Entrypoints must name at least one concrete repo path, "
            "file, or module (e.g. `server/internal/...`, `clients/apple/...`, `scripts/...`)."
        )

    # 3. Non-Goals / Scope Boundaries
    if not has_non_goal_statement(sections, cleaned):
        errors.append(
            "Missing explicit Non-Goals / scope boundaries "
            "(add `## Non-Goals` or state what must not be modified)."
        )

    # 4. Acceptance Criteria / Definition of Done with task checkbox
    acceptance_sections = find_sections(sections, ACCEPTANCE_KEYS)
    acceptance_text = "\n".join(b for _, b in acceptance_sections)
    if not acceptance_sections or not CHECKBOX_RE.search(acceptance_text):
        errors.append(
            "Missing Acceptance Criteria / Definition of Done checkbox item "
            "(add `## Acceptance Criteria` with at least one `- [ ] ...` item)."
        )

    # 5. Verification Commands
    verif_sections = find_sections(sections, VERIFICATION_KEYS)
    verif_text = "\n".join(b for _, b in verif_sections)
    if not verif_sections or not has_command(verif_text):
        errors.append(
            "Missing concrete Verification Commands "
            "(add `## Verification Commands` with a fenced code block or inline shell command)."
        )

    # 6. Opaque chat-only references
    for label, pattern in OPAQUE_REF_PATTERNS:
        if pattern.search(cleaned):
            errors.append(
                f"Found opaque chat-only reference ({label!r}); inline the required context "
                "directly in the Issue so a cold-start agent can execute it."
            )

    return {
        "ok": len(errors) == 0,
        "errors": errors,
    }


def is_substantive_verification(body: str) -> bool:
    """Return True if verification section has real evidence beyond comments/examples."""
    lines = strip_comments(body).replace("\r\n", "\n").split("\n")
    substantive: List[str] = []
    for line in lines:
        s = line.strip()
        if not s:
            continue
        if s.startswith("```"):
            continue
        if s.startswith("#"):
            # Treat comment / example lines like "# e.g." or "# make test-server -> PASS" as placeholders.
            continue
        if s.lower() in NOISE_VALUES:
            continue
        substantive.append(s)
    return len(substantive) > 0


def check_pr(
    title: str, body: str, changed_files: Optional[List[str]] = None
) -> Dict[str, object]:
    errors: List[str] = []
    title_clean = (title or "").strip()
    body_clean = strip_comments(body or "")

    # 1. Conventional Commit PR title
    if not CONVENTIONAL_PR_RE.match(title_clean):
        errors.append(
            "PR title must follow Conventional Commits: "
            "`<type>(<scope>): <summary>` (e.g. `feat(server): add webhook verifier`)."
        )

    # 2. Linked Issue reference
    issue_numbers = sorted({int(m) for m in ISSUE_LINK_RE.findall(body_clean)})
    if not issue_numbers:
        errors.append(
            "PR body must link an Issue using `Closes #<id>`, `Fixes #<id>`, "
            "`Resolves #<id>`, or `Part of #<id>`."
        )

    # 3. Verification section with substantive content
    sections = parse_sections(body_clean)
    verif_sections = find_sections(sections, VERIFICATION_KEYS)
    if not verif_sections or not any(
        is_substantive_verification(b) for _, b in verif_sections
    ):
        errors.append(
            "PR body must include a `## Verification` (or `## Verification & Test Evidence`) "
            "section with concrete commands and results (not just placeholder comments)."
        )

    # 4. Forbidden changed files
    if changed_files:
        for path in changed_files:
            p = path.strip()
            if not p:
                continue
            for label, pattern in FORBIDDEN_FILE_PATTERNS:
                if pattern.search(p):
                    errors.append(f"Forbidden file in PR diff ({label}): `{p}`")

    return {
        "ok": len(errors) == 0,
        "errors": errors,
        "issue_numbers": issue_numbers,
    }


SYSTEM_LABEL_PREFIXES = (
    "area:",
    "prio:",
    "type:",
    "status:",
    "cat:",
    "diff:",
    "phase:",
    "ci:",
)

SYSTEM_LABELS = {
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
}


def is_owner_label(label: str) -> bool:
    """Return True if label represents a personal contributor/owner ID."""
    name = (label or "").strip()
    if not name:
        return False
    lower = name.lower()
    if lower in SYSTEM_LABELS:
        return False
    if any(lower.startswith(prefix) for prefix in SYSTEM_LABEL_PREFIXES):
        return False
    return True


def classify_issue_ownership(labels: List[str], current_owner: str) -> Dict[str, object]:
    """Classify an Issue's owner labels relative to current_owner."""
    owner_labels = [l.strip() for l in labels if is_owner_label(l)]
    me = (current_owner or "").strip().lower()
    self_owners = [l for l in owner_labels if me and l.lower() == me]
    other_owners = [l for l in owner_labels if not me or l.lower() != me]

    if other_owners:
        ownership = "other"
    elif self_owners:
        ownership = "self"
    else:
        ownership = "unclaimed"

    return {
        "ownership": ownership,
        "owner_labels": owner_labels,
        "self_owners": self_owners,
        "other_owners": other_owners,
        "current_owner": current_owner,
    }


def evaluate_stall_status(payload: Dict[str, object]) -> Dict[str, object]:
    """Evaluate whether a claimed Issue is OWNED_BY_OTHER, ACTIVE, or STALLED."""
    ownership = str(payload.get("ownership", "unclaimed"))
    other_owners = list(payload.get("other_owners") or [])
    stale_minutes = float(payload.get("stale_minutes", 30))

    if ownership == "other":
        owners_str = ", ".join(str(x) for x in other_owners) or "another contributor"
        return {
            "verdict": "OWNED_BY_OTHER",
            "can_takeover": False,
            "reasons": [
                f"Issue carries another contributor's ID label ({owners_str}); do not claim or take over."
            ],
        }

    active_reasons: List[str] = []

    for proc in list(payload.get("active_processes") or []):
        active_reasons.append(f"Active local process: {proc}")

    for pr in list(payload.get("open_prs") or []):
        if not isinstance(pr, dict):
            continue
        pr_num = pr.get("number", "?")
        pending = int(pr.get("pending_checks") or 0)
        merge_state = str(pr.get("merge_state") or "")
        is_draft = bool(pr.get("is_draft"))
        age = pr.get("updated_age_minutes")
        if pending > 0:
            active_reasons.append(f"Open PR #{pr_num} has {pending} pending/running check(s).")
        if merge_state == "CLEAN" and not is_draft:
            active_reasons.append(f"Open PR #{pr_num} is CLEAN and ready to merge.")
        if age is not None and float(age) < stale_minutes:
            active_reasons.append(
                f"Open PR #{pr_num} was updated {float(age):.1f}m ago (< {stale_minutes:.0f}m threshold)."
            )

    dirty_age = payload.get("worktree_dirty_age_minutes")
    if dirty_age is not None and float(dirty_age) < stale_minutes:
        active_reasons.append(
            f"Local worktree has uncommitted edits modified {float(dirty_age):.1f}m ago (< {stale_minutes:.0f}m threshold)."
        )

    commit_age = payload.get("latest_commit_age_minutes")
    if commit_age is not None and float(commit_age) < stale_minutes:
        active_reasons.append(
            f"Latest branch/worktree commit is {float(commit_age):.1f}m old (< {stale_minutes:.0f}m threshold)."
        )

    issue_age = payload.get("latest_issue_activity_age_minutes")
    if issue_age is not None and float(issue_age) < stale_minutes:
        active_reasons.append(
            f"Latest Issue comment/update is {float(issue_age):.1f}m old (< {stale_minutes:.0f}m threshold)."
        )

    if active_reasons:
        return {
            "verdict": "ACTIVE",
            "can_takeover": False,
            "reasons": active_reasons,
        }

    return {
        "verdict": "STALLED",
        "can_takeover": True,
        "reasons": [
            f"No live processes, active PR checks, or recent commits/edits/comments within {stale_minutes:.0f}m."
        ],
    }


def _read_text(file_path: Optional[str], use_stdin: bool) -> str:
    if file_path and use_stdin:
        raise ValueError("Specify only one of --file / --body-file or stdin.")
    if file_path:
        return Path(file_path).read_text(encoding="utf-8")
    return sys.stdin.read()


def _print_result(result: Dict[str, object], as_json: bool) -> int:
    if as_json:
        print(json.dumps(result, ensure_ascii=False, indent=2))
    elif result["ok"]:
        extra = ""
        if "issue_numbers" in result:
            nums = ", ".join(f"#{n}" for n in result["issue_numbers"])  # type: ignore[union-attr]
            extra = f" (linked issues: {nums})"
        print(f"OK{extra}")
    else:
        print("Governance check FAILED:", file=sys.stderr)
        for err in result["errors"]:  # type: ignore[union-attr]
            print(f"  - {err}", file=sys.stderr)
    return 0 if result["ok"] else 1


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    p_issue = sub.add_parser(
        "check-issue", help="Validate that an Issue is zero-context executable."
    )
    p_issue.add_argument("--file", help="Path to Markdown file containing Issue body.")
    p_issue.add_argument("--stdin", action="store_true", help="Read Issue body from stdin.")
    p_issue.add_argument("--json", action="store_true", help="Emit JSON result.")

    p_pr = sub.add_parser(
        "check-pr", help="Validate PR title, Issue link, verification, and changed files."
    )
    p_pr.add_argument("--title", required=True, help="PR title.")
    p_pr.add_argument("--body-file", help="Path to Markdown file containing PR body.")
    p_pr.add_argument("--body-stdin", action="store_true", help="Read PR body from stdin.")
    p_pr.add_argument(
        "--changed-files-file",
        help="Optional newline-delimited list of changed file paths.",
    )
    p_pr.add_argument("--json", action="store_true", help="Emit JSON result.")

    p_owner = sub.add_parser(
        "check-owner", help="Classify Issue ownership labels relative to an owner ID."
    )
    p_owner.add_argument("--owner", required=True, help="Current contributor/owner ID (e.g. HOTXIANG).")
    p_owner.add_argument("--labels-json", help="JSON array of label name strings.")
    p_owner.add_argument("--stdin", action="store_true", help="Read JSON array of label names from stdin.")
    p_owner.add_argument("--json", action="store_true", help="Emit JSON result.")

    p_stall = sub.add_parser(
        "evaluate-stall", help="Evaluate whether a claimed Issue is ACTIVE, STALLED, or OWNED_BY_OTHER."
    )
    p_stall.add_argument("--file", help="Path to JSON payload file.")
    p_stall.add_argument("--stdin", action="store_true", help="Read JSON payload from stdin.")
    p_stall.add_argument("--json", action="store_true", help="Emit JSON result.")

    return parser


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.command == "check-issue":
        text = _read_text(args.file, args.stdin)
        return _print_result(check_issue(text), args.json)

    if args.command == "check-pr":
        body = _read_text(args.body_file, args.body_stdin)
        changed_files: Optional[List[str]] = None
        if args.changed_files_file:
            changed_files = Path(args.changed_files_file).read_text(
                encoding="utf-8"
            ).splitlines()
        return _print_result(check_pr(args.title, body, changed_files), args.json)

    if args.command == "check-owner":
        raw = args.labels_json if args.labels_json is not None else sys.stdin.read()
        labels = json.loads(raw) if raw.strip() else []
        res = classify_issue_ownership([str(x) for x in labels], args.owner)
        if args.json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            print(res["ownership"])
        return 0

    if args.command == "evaluate-stall":
        raw = _read_text(args.file, args.stdin)
        payload = json.loads(raw)
        res = evaluate_stall_status(payload)
        if args.json:
            print(json.dumps(res, ensure_ascii=False, indent=2))
        else:
            print(f"{res['verdict']} (can_takeover={res['can_takeover']})")
            for reason in res["reasons"]:  # type: ignore[union-attr]
                print(f"  - {reason}")
        return 0 if res["can_takeover"] else 1

    parser.error(f"Unknown command: {args.command}")
    return 2


if __name__ == "__main__":
    sys.exit(main())
