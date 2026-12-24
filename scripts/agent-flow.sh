#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
VALIDATOR="${SCRIPT_DIR}/validate_governance.py"

usage() {
  cat <<'EOF'
Mumbo Unified Agent Development Workflow CLI

Usage:
  scripts/agent-flow.sh help
  scripts/agent-flow.sh issue-check <issue-number|file>
  scripts/agent-flow.sh issue-create --title <title> --area <area> --body-file <path> [--type <enhancement|bug|documentation|migration>] [--prio <p0|p1|p2>]
  scripts/agent-flow.sh ready
  scripts/agent-flow.sh claim <issue-number> [--agent <name>] [--type <feat|fix|docs|chore|refactor>] [--slug <slug>] [--worktree-root <dir>]
  scripts/agent-flow.sh unclaim <issue-number> --reason <msg> [--blocked]
  scripts/agent-flow.sh pr-check --title <title> --body-file <path>
  scripts/agent-flow.sh pr-submit --issue <id> --title <title> --body-file <path> [--no-automerge]
  scripts/agent-flow.sh cleanup <pr-number> <worktree-path>

Areas: server, apple, android, windows, linux, web, livekit, protocol, ci

Quick Workflow:
  1. scripts/agent-flow.sh issue-create --title "..." --area server --body-file issue.md
  2. scripts/agent-flow.sh ready
  3. scripts/agent-flow.sh claim <id> --agent <name>
  4. (Implement & verify inside the printed worktree path)
  5. scripts/agent-flow.sh pr-submit --issue <id> --title "feat(server): ..." --body-file pr.md
  6. scripts/agent-flow.sh cleanup <pr> <worktree-path>
EOF
}

die() {
  echo "error: $*" >&2
  exit 1
}

slugify() {
  python3 - "$1" <<'PY'
import re, sys
s = sys.argv[1].lower()
s = re.sub(r"^(?:feat|fix|docs|chore|refactor|test|ci|perf|build)(?:\([^)]*\))?:\s*", "", s)
s = re.sub(r"[^a-z0-9]+", "-", s).strip("-")
print((s[:40].rstrip("-")) or "task")
PY
}

cmd_issue_check() {
  [[ $# -eq 1 ]] || die "Usage: issue-check <issue-number|file>"
  local target="$1"
  if [[ "$target" =~ ^[0-9]+$ ]]; then
    gh issue view "$target" --json body --jq '.body' | python3 "$VALIDATOR" check-issue --stdin
  else
    [[ -f "$target" ]] || die "File not found: $target"
    python3 "$VALIDATOR" check-issue --file "$target"
  fi
}

cmd_issue_create() {
  local title="" area="" body_file="" issue_type="" prio=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --title) title="${2:-}"; shift 2 ;;
      --area) area="${2:-}"; shift 2 ;;
      --body-file) body_file="${2:-}"; shift 2 ;;
      --type) issue_type="${2:-}"; shift 2 ;;
      --prio) prio="${2:-}"; shift 2 ;;
      *) die "Unknown option for issue-create: $1" ;;
    esac
  done
  [[ -n "$title" ]] || die "--title is required"
  [[ -n "$area" ]] || die "--area is required"
  [[ -n "$body_file" && -f "$body_file" ]] || die "--body-file must point to an existing file"

  case "$area" in
    server|apple|android|windows|linux|web|livekit|protocol|ci) ;;
    *) die "Invalid --area: $area (expected server|apple|android|windows|linux|web|livekit|protocol|ci)" ;;
  esac

  echo "Validating Issue spec for zero-context executability..."
  python3 "$VALIDATOR" check-issue --file "$body_file"

  local labels=("area:${area}" "status:ready")
  if [[ -n "$issue_type" ]]; then
    case "$issue_type" in
      enhancement|bug|documentation) labels+=("$issue_type") ;;
      migration) labels+=("type:migration") ;;
      *) die "Invalid --type: $issue_type (expected enhancement|bug|documentation|migration)" ;;
    esac
  fi
  if [[ -n "$prio" ]]; then
    case "$prio" in
      p0|p1|p2) labels+=("prio:${prio}") ;;
      *) die "Invalid --prio: $prio (expected p0|p1|p2)" ;;
    esac
  fi

  local args=(--title "$title" --body-file "$body_file")
  local lbl
  for lbl in "${labels[@]}"; do
    args+=(--label "$lbl")
  done

  gh issue create "${args[@]}"
}

cmd_ready() {
  local issues_json prs_json
  issues_json="$(gh issue list --state open --limit 100 --json number,title,labels,url)"
  prs_json="$(gh pr list --state open --limit 100 --json number,title,body,headRefName)"

  python3 - "$issues_json" "$prs_json" <<'PY'
import json, re, sys

issues = json.loads(sys.argv[1])
prs = json.loads(sys.argv[2])

linked_issues = set()
for pr in prs:
    text = f"{pr.get('title', '')}\n{pr.get('body', '')}\n{pr.get('headRefName', '')}"
    for m in re.findall(r"#(\d+)", text):
        linked_issues.add(int(m))
    for m in re.findall(r"issue-(\d+)", text, flags=re.IGNORECASE):
        linked_issues.add(int(m))

blocked_labels = {"status:in-progress", "status:blocked", "status:needs-spec"}
ready = []
unverified = []

for issue in issues:
    num = issue["number"]
    names = {l["name"] for l in issue.get("labels", [])}
    if names & blocked_labels:
        continue
    if num in linked_issues:
        continue
    entry = (num, issue["title"], sorted(names), issue["url"])
    if "status:ready" in names:
        ready.append(entry)
    else:
        unverified.append(entry)

if ready:
    print("Ready Issues (status:ready, unclaimed, no open PR):")
    for num, title, names, url in sorted(ready):
        print(f"  #{num}  {title}  [{', '.join(names)}]")
else:
    print("Ready Issues (status:ready): none")

if unverified:
    print("\nOther open unclaimed Issues (run `issue-check <id>` before claiming):")
    for num, title, names, url in sorted(unverified):
        print(f"  #{num}  {title}  [{', '.join(names)}]")
PY
}

cmd_claim() {
  [[ $# -ge 1 ]] || die "Usage: claim <issue-number> [--agent <name>] [--type <feat|fix|docs|chore|refactor>] [--slug <slug>] [--worktree-root <dir>]"
  local issue_num="$1"
  shift
  [[ "$issue_num" =~ ^[0-9]+$ ]] || die "Issue number must be numeric: $issue_num"

  local agent="${AGENT_NAME:-${USER:-agent}}"
  local branch_type="feat"
  local slug=""
  local wt_root="$(cd "${REPO_ROOT}/.." && pwd)/mumbo-wt"

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --agent) agent="${2:-}"; shift 2 ;;
      --type) branch_type="${2:-}"; shift 2 ;;
      --slug) slug="${2:-}"; shift 2 ;;
      --worktree-root) wt_root="${2:-}"; shift 2 ;;
      *) die "Unknown option for claim: $1" ;;
    esac
  done

  case "$branch_type" in
    feat|fix|docs|chore|refactor|test|ci) ;;
    *) die "Invalid --type: $branch_type" ;;
  esac

  local issue_json
  issue_json="$(gh issue view "$issue_num" --json state,title,body,labels)"
  local state title body
  state="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["state"])' "$issue_json")"
  [[ "$state" == "OPEN" ]] || die "Issue #$issue_num is not OPEN (state: $state)"

  # Check conflicting labels
  python3 - "$issue_json" "$issue_num" <<'PY'
import json, sys
data = json.loads(sys.argv[1])
num = sys.argv[2]
names = {l["name"] for l in data.get("labels", [])}
for bad in ("status:in-progress", "status:blocked"):
    if bad in names:
        sys.exit(f"error: Issue #{num} already has label {bad}")
PY

  # Check if any open PR already references this issue
  local open_prs
  open_prs="$(gh pr list --state open --limit 100 --json number,title,body,headRefName)"
  python3 - "$open_prs" "$issue_num" <<'PY'
import json, re, sys
prs = json.loads(sys.argv[1])
num = sys.argv[2]
pat_hash = re.compile(rf"(?<!\d)#{re.escape(num)}(?!\d)")
pat_branch = re.compile(rf"issue-{re.escape(num)}(?!\d)", re.IGNORECASE)
for pr in prs:
    hay = f"{pr.get('title','')}\n{pr.get('body','')}"
    if pat_hash.search(hay) or pat_branch.search(pr.get("headRefName", "")):
        sys.exit(f"error: Open PR #{pr['number']} ({pr['headRefName']}) already references Issue #{num}")
PY

  # Check `Depends on #<dep>` references
  body="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("body",""))' "$issue_json")"
  local deps
  deps="$(python3 - "$body" <<'PY'
import re, sys
text = sys.argv[1]
deps = sorted({int(m) for m in re.findall(r"(?i)depends\s+on\s+#(\d+)", text)})
print(" ".join(str(d) for d in deps))
PY
)"
  if [[ -n "$deps" ]]; then
    local dep dep_state
    for dep in $deps; do
      dep_state="$(gh issue view "$dep" --json state --jq '.state')"
      if [[ "$dep_state" == "OPEN" ]]; then
        die "Issue #$issue_num depends on #$dep, which is still OPEN"
      fi
    done
  fi

  title="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["title"])' "$issue_json")"
  if [[ -z "$slug" ]]; then
    slug="$(slugify "$title")"
  fi

  local branch="${branch_type}/issue-${issue_num}-${slug}"
  local wt_path="${wt_root}/${branch_type}-issue-${issue_num}-${slug}"

  echo "Claiming Issue #${issue_num} as ${agent} on branch ${branch}..."
  gh issue edit "$issue_num" --add-label "status:in-progress" --remove-label "status:ready" >/dev/null
  gh issue comment "$issue_num" --body "Claimed by \`${agent}\` on branch \`${branch}\` (isolated worktree from \`origin/main\`)." >/dev/null

  git -C "$REPO_ROOT" fetch origin main
  mkdir -p "$wt_root"
  if [[ -d "$wt_path" ]]; then
    die "Worktree path already exists: $wt_path"
  fi
  git -C "$REPO_ROOT" worktree add -b "$branch" "$wt_path" origin/main

  echo "OK: Issue #${issue_num} claimed."
  echo "BRANCH=${branch}"
  echo "WORKTREE=${wt_path}"
}

cmd_unclaim() {
  [[ $# -ge 1 ]] || die "Usage: unclaim <issue-number> --reason <msg> [--blocked]"
  local issue_num="$1"
  shift
  [[ "$issue_num" =~ ^[0-9]+$ ]] || die "Issue number must be numeric: $issue_num"

  local reason="" blocked="false"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --reason) reason="${2:-}"; shift 2 ;;
      --blocked) blocked="true"; shift ;;
      *) die "Unknown option for unclaim: $1" ;;
    esac
  done
  [[ -n "$reason" ]] || die "--reason is required"

  if [[ "$blocked" == "true" ]]; then
    gh issue edit "$issue_num" --remove-label "status:in-progress" --remove-label "status:ready" --add-label "status:blocked" >/dev/null
    gh issue comment "$issue_num" --body "Unclaimed and marked \`status:blocked\`. Reason: ${reason}" >/dev/null
  else
    gh issue edit "$issue_num" --remove-label "status:in-progress" --remove-label "status:blocked" --add-label "status:ready" >/dev/null
    gh issue comment "$issue_num" --body "Unclaimed and returned to \`status:ready\`. Reason: ${reason}" >/dev/null
  fi
  echo "OK: Issue #${issue_num} unclaimed."
}

cmd_pr_check() {
  local title="" body_file=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --title) title="${2:-}"; shift 2 ;;
      --body-file) body_file="${2:-}"; shift 2 ;;
      *) die "Unknown option for pr-check: $1" ;;
    esac
  done
  [[ -n "$title" ]] || die "--title is required"
  [[ -n "$body_file" && -f "$body_file" ]] || die "--body-file must point to an existing file"

  local changed_tmp
  changed_tmp="$(mktemp)"
  git fetch origin main --quiet || true
  git diff --name-only origin/main...HEAD > "$changed_tmp"

  local rc=0
  python3 "$VALIDATOR" check-pr --title "$title" --body-file "$body_file" --changed-files-file "$changed_tmp" || rc=$?
  rm -f "$changed_tmp"
  return "$rc"
}

cmd_pr_submit() {
  local issue_num="" title="" body_file="" no_automerge="false"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --issue) issue_num="${2:-}"; shift 2 ;;
      --title) title="${2:-}"; shift 2 ;;
      --body-file) body_file="${2:-}"; shift 2 ;;
      --no-automerge) no_automerge="true"; shift ;;
      *) die "Unknown option for pr-submit: $1" ;;
    esac
  done
  [[ "$issue_num" =~ ^[0-9]+$ ]] || die "--issue <id> must be numeric"
  [[ -n "$title" ]] || die "--title is required"
  [[ -n "$body_file" && -f "$body_file" ]] || die "--body-file must point to an existing file"

  local branch
  branch="$(git branch --show-current)"
  [[ -n "$branch" && "$branch" != "main" ]] || die "Refusing to submit PR from branch '${branch:-detached}'"

  if [[ -n "$(git status --porcelain)" ]]; then
    die "Working tree has uncommitted changes; commit or clean before running pr-submit"
  fi

  local changed_tmp json_tmp
  changed_tmp="$(mktemp)"
  json_tmp="$(mktemp)"

  git fetch origin main --quiet || true
  git diff --name-only origin/main...HEAD > "$changed_tmp"

  if ! python3 "$VALIDATOR" check-pr \
    --title "$title" \
    --body-file "$body_file" \
    --changed-files-file "$changed_tmp" \
    --json > "$json_tmp"; then
    cat "$json_tmp" >&2
    rm -f "$changed_tmp" "$json_tmp"
    die "PR governance validation failed"
  fi

  if ! python3 - "$json_tmp" "$issue_num" <<'PY'
import json, sys
data = json.loads(open(sys.argv[1], encoding="utf-8").read())
target = int(sys.argv[2])
if target not in data.get("issue_numbers", []):
    sys.exit(f"error: PR body must link target Issue #{target} (found: {data.get('issue_numbers', [])})")
PY
  then
    rm -f "$changed_tmp" "$json_tmp"
    exit 1
  fi
  rm -f "$changed_tmp" "$json_tmp"

  git push -u origin "$branch"

  local pr_num
  pr_num="$(gh pr list --head "$branch" --state open --json number --jq '.[0].number // empty')"
  if [[ -n "$pr_num" ]]; then
    echo "Updating existing PR #${pr_num}..."
    gh pr edit "$pr_num" --title "$title" --body-file "$body_file" >/dev/null
  else
    local pr_url
    pr_url="$(gh pr create --base main --head "$branch" --title "$title" --body-file "$body_file")"
    echo "Created PR: $pr_url"
    pr_num="${pr_url##*/}"
  fi

  if [[ "$no_automerge" == "false" ]]; then
    echo "Enabling squash auto-merge for PR #${pr_num}..."
    local merge_err
    if ! merge_err="$(gh pr merge "$pr_num" --auto --squash --delete-branch 2>&1)"; then
      if grep -qiE "clean status|already enabled" <<<"$merge_err"; then
        local merge_state
        merge_state="$(gh pr view "$pr_num" --json mergeStateStatus --jq '.mergeStateStatus')"
        if [[ "$merge_state" == "CLEAN" ]]; then
          echo "PR #${pr_num} is already CLEAN; merging with squash..."
          gh pr merge "$pr_num" --squash --delete-branch
        else
          echo "$merge_err"
        fi
      else
        die "Failed to enable auto-merge on PR #${pr_num}: $merge_err"
      fi
    fi
  else
    echo "Auto-merge skipped (--no-automerge)."
  fi

  echo "OK: PR #${pr_num} submitted."
}

cmd_cleanup() {
  [[ $# -eq 2 ]] || die "Usage: cleanup <pr-number> <worktree-path>"
  local pr_num="$1"
  local wt_path="$2"
  [[ "$pr_num" =~ ^[0-9]+$ ]] || die "PR number must be numeric: $pr_num"

  local state head_ref
  state="$(gh pr view "$pr_num" --json state --jq '.state')"
  head_ref="$(gh pr view "$pr_num" --json headRefName --jq '.headRefName')"
  [[ "$state" == "MERGED" ]] || die "Refusing to clean up: PR #${pr_num} is ${state}, not MERGED"

  if [[ -d "$wt_path" ]]; then
    git -C "$REPO_ROOT" worktree remove "$wt_path"
  fi
  if git -C "$REPO_ROOT" show-ref --verify --quiet "refs/heads/${head_ref}"; then
    git -C "$REPO_ROOT" branch -d "$head_ref" || true
  fi
  echo "OK: Cleaned up worktree ${wt_path} and branch ${head_ref} for merged PR #${pr_num}."
}

main() {
  local sub="${1:-help}"
  shift || true
  case "$sub" in
    help|-h|--help) usage ;;
    issue-check) cmd_issue_check "$@" ;;
    issue-create) cmd_issue_create "$@" ;;
    ready) cmd_ready "$@" ;;
    claim) cmd_claim "$@" ;;
    unclaim) cmd_unclaim "$@" ;;
    pr-check) cmd_pr_check "$@" ;;
    pr-submit) cmd_pr_submit "$@" ;;
    cleanup) cmd_cleanup "$@" ;;
    *) die "Unknown subcommand: $sub (run 'scripts/agent-flow.sh help')" ;;
  esac
}

main "$@"
