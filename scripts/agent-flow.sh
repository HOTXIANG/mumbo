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
  scripts/agent-flow.sh ready [--owner <ID>]
  scripts/agent-flow.sh inspect <issue-number> [--owner <ID>] [--stale-minutes <N>] [--json]
  scripts/agent-flow.sh claim <issue-number> [--owner <ID>] [--agent <name>] [--type <feat|fix|docs|chore|refactor>] [--slug <slug>] [--worktree-root <dir>] [--takeover --reason <msg> [--stale-minutes <N>] [--force-takeover]]
  scripts/agent-flow.sh unclaim <issue-number> --reason <msg> [--owner <ID>] [--blocked] [--keep-owner]
  scripts/agent-flow.sh pr-check --title <title> --body-file <path>
  scripts/agent-flow.sh pr-submit --issue <id> --title <title> --body-file <path> [--no-automerge]
  scripts/agent-flow.sh cleanup <pr-number> <worktree-path>

Areas: server, apple, android, windows, linux, web, livekit, protocol, ci
Owner ID defaults to $MUMBO_OWNER_ID, then `gh api user --jq '.login'` (e.g. HOTXIANG).

Quick Workflow:
  1. scripts/agent-flow.sh issue-create --title "..." --area server --body-file issue.md
  2. scripts/agent-flow.sh ready
  3. scripts/agent-flow.sh claim <id> --owner <ID> --agent <name>
     (If self-owned & appears stuck: scripts/agent-flow.sh inspect <id> first,
      then claim <id> --takeover --reason "..." only when STALLED.)
  4. (Implement & verify inside the printed worktree path)
  5. scripts/agent-flow.sh pr-submit --issue <id> --title "feat(server): ..." --body-file pr.md
  6. scripts/agent-flow.sh cleanup <pr> <worktree-path>
EOF
}

die() {
  echo "error: $*" >&2
  exit 1
}

resolve_default_wt_root() {
  local common_dir
  common_dir="$(git -C "$REPO_ROOT" rev-parse --git-common-dir)"
  python3 - "$REPO_ROOT" "$common_dir" <<'PY'
import os, sys
repo_root, common_dir = sys.argv[1], sys.argv[2]
abs_common = common_dir if os.path.isabs(common_dir) else os.path.join(repo_root, common_dir)
abs_common = os.path.realpath(abs_common)
main_repo = os.path.dirname(abs_common) if os.path.basename(abs_common) == ".git" else abs_common
print(os.path.join(os.path.dirname(main_repo), "mumbo-wt"))
PY
}

resolve_owner_id() {
  local explicit="${1:-}"
  local owner=""
  if [[ -n "$explicit" ]]; then
    owner="$explicit"
  elif [[ -n "${MUMBO_OWNER_ID:-}" ]]; then
    owner="$MUMBO_OWNER_ID"
  else
    owner="$(gh api user --jq '.login' 2>/dev/null || true)"
  fi
  [[ -n "$owner" ]] || die "Unable to resolve owner ID; pass --owner <ID> or set MUMBO_OWNER_ID"

  python3 - "$VALIDATOR" "$owner" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("vg", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
owner = sys.argv[2]
if not mod.is_owner_label(owner):
    sys.exit(f"error: '{owner}' is a reserved system label, not a valid personal owner ID")
PY
  echo "$owner"
}

ensure_owner_label() {
  local owner="$1"
  local existing
  existing="$(gh label list --search "$owner" --limit 100 --json name --jq '.[]?.name' || true)"
  if ! python3 - "$owner" "$existing" <<'PY'
import sys
target = sys.argv[1].strip().lower()
names = [line.strip().lower() for line in sys.argv[2].splitlines() if line.strip()]
sys.exit(0 if target in names else 1)
PY
  then
    echo "Creating owner label '${owner}'..."
    gh label create "$owner" --color "5319E7" --description "Claimed by ${owner}; avoid duplicate work" >/dev/null
  fi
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
  local explicit_owner=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --owner) explicit_owner="${2:-}"; shift 2 ;;
      *) die "Unknown option for ready: $1" ;;
    esac
  done

  local owner=""
  if [[ -n "$explicit_owner" ]]; then
    owner="$(resolve_owner_id "$explicit_owner")"
  else
    owner="$(resolve_owner_id "" 2>/dev/null || true)"
  fi

  local issues_json prs_json
  issues_json="$(gh issue list --state open --limit 100 --json number,title,labels,url)"
  prs_json="$(gh pr list --state open --limit 100 --json number,title,body,headRefName)"

  python3 - "$VALIDATOR" "$owner" "$issues_json" "$prs_json" <<'PY'
import importlib.util, json, re, sys

spec = importlib.util.spec_from_file_location("vg", sys.argv[1])
vg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vg)

owner = sys.argv[2]
issues = json.loads(sys.argv[3])
prs = json.loads(sys.argv[4])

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
self_owned = []
skipped_other = 0

for issue in issues:
    num = issue["number"]
    names = [l["name"] for l in issue.get("labels", [])]
    name_set = set(names)
    own = vg.classify_issue_ownership(names, owner)
    ownership = own["ownership"]

    if ownership == "other":
        skipped_other += 1
        continue
    if ownership == "self":
        self_owned.append((num, issue["title"], sorted(name_set)))
        continue

    if name_set & blocked_labels:
        continue
    if num in linked_issues:
        continue
    entry = (num, issue["title"], sorted(name_set))
    if "status:ready" in name_set:
        ready.append(entry)
    else:
        unverified.append(entry)

if ready:
    print("Ready Unclaimed Issues (status:ready, no owner ID, no open PR):")
    for num, title, names in sorted(ready):
        print(f"  #{num}  {title}  [{', '.join(names)}]")
else:
    print("Ready Unclaimed Issues (status:ready): none")

if unverified:
    print("\nOther Open Unclaimed Issues (run `issue-check <id>` before claiming):")
    for num, title, names in sorted(unverified):
        print(f"  #{num}  {title}  [{', '.join(names)}]")

if self_owned:
    label_desc = owner or "self"
    print(f"\nYour Own Open Claimed Issues ({label_desc}) — run `scripts/agent-flow.sh inspect <id>` before taking over if stalled:")
    for num, title, names in sorted(self_owned):
        print(f"  #{num}  {title}  [{', '.join(names)}]")

if skipped_other:
    print(f"\nSkipped {skipped_other} open issue(s) owned by other contributor IDs.")
PY
}

cmd_inspect() {
  [[ $# -ge 1 ]] || die "Usage: inspect <issue-number> [--owner <ID>] [--stale-minutes <N>] [--json]"
  local issue_num="$1"
  shift
  [[ "$issue_num" =~ ^[0-9]+$ ]] || die "Issue number must be numeric: $issue_num"

  local explicit_owner="" stale_minutes="30" as_json="false"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --owner) explicit_owner="${2:-}"; shift 2 ;;
      --stale-minutes) stale_minutes="${2:-}"; shift 2 ;;
      --json) as_json="true"; shift ;;
      *) die "Unknown option for inspect: $1" ;;
    esac
  done
  [[ "$stale_minutes" =~ ^[0-9]+$ ]] || die "--stale-minutes must be a non-negative integer"

  local owner
  owner="$(resolve_owner_id "$explicit_owner")"

  git -C "$REPO_ROOT" fetch origin --prune --quiet || true

  local issue_json prs_json wt_list remote_branches ps_out
  issue_json="$(gh issue view "$issue_num" --json number,state,title,labels,updatedAt,comments)"
  prs_json="$(gh pr list --state open --limit 100 --json number,title,body,headRefName,updatedAt,mergeStateStatus,statusCheckRollup,isDraft)"
  wt_list="$(git -C "$REPO_ROOT" worktree list --porcelain)"
  remote_branches="$(git -C "$REPO_ROOT" for-each-ref --format='%(refname:short) %(committerdate:unix)' refs/remotes/origin)"
  ps_out="$(ps -eo pid,command 2>/dev/null || true)"

  local rc=0
  python3 - "$VALIDATOR" "$issue_num" "$owner" "$stale_minutes" "$as_json" "$$" "$issue_json" "$prs_json" "$wt_list" "$remote_branches" "$ps_out" <<'PY' || rc=$?
import datetime, importlib.util, json, os, re, subprocess, sys, time

(
    validator_path,
    issue_num,
    owner,
    stale_minutes_str,
    as_json_str,
    self_pid,
    issue_json_str,
    prs_json_str,
    wt_list,
    remote_branches_str,
    ps_out,
) = sys.argv[1:12]

stale_minutes = float(stale_minutes_str)
as_json = as_json_str == "true"
now_ts = time.time()

spec = importlib.util.spec_from_file_location("vg", validator_path)
vg = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vg)

def parse_iso_age_min(ts_str: str | None) -> float | None:
    if not ts_str:
        return None
    try:
        dt = datetime.datetime.fromisoformat(ts_str.replace("Z", "+00:00"))
        return max(0.0, (now_ts - dt.timestamp()) / 60.0)
    except ValueError:
        return None

issue = json.loads(issue_json_str)
labels = [l["name"] for l in issue.get("labels", [])]
own = vg.classify_issue_ownership(labels, owner)

# Latest Issue activity (max timestamp of updatedAt / comments)
activity_ages = []
upd_age = parse_iso_age_min(issue.get("updatedAt"))
if upd_age is not None:
    activity_ages.append(upd_age)
for c in issue.get("comments", []) or []:
    cage = parse_iso_age_min(c.get("createdAt"))
    if cage is not None:
        activity_ages.append(cage)
latest_issue_activity_age = min(activity_ages) if activity_ages else None

# Open PRs matching issue number
pat_hash = re.compile(rf"(?<!\d)#{re.escape(issue_num)}(?!\d)")
pat_branch = re.compile(rf"(?:^|[^0-9a-zA-Z])issue-{re.escape(issue_num)}(?!\d)", re.IGNORECASE)
matching_prs = []
for pr in json.loads(prs_json_str):
    hay = f"{pr.get('title', '')}\n{pr.get('body', '')}"
    if pat_hash.search(hay) or pat_branch.search(pr.get("headRefName", "")):
        pending = 0
        for chk in pr.get("statusCheckRollup") or []:
            status = str(chk.get("status") or chk.get("state") or "").upper()
            if status in ("QUEUED", "IN_PROGRESS", "PENDING", "WAITING", "REQUESTED"):
                pending += 1
        matching_prs.append(
            {
                "number": pr["number"],
                "headRefName": pr.get("headRefName", ""),
                "updated_age_minutes": parse_iso_age_min(pr.get("updatedAt")),
                "merge_state": str(pr.get("mergeStateStatus") or ""),
                "is_draft": bool(pr.get("isDraft")),
                "pending_checks": pending,
            }
        )

# Remote branches matching issue-<id>
matching_remote_branches = []
commit_ages = []
for line in remote_branches_str.splitlines():
    parts = line.strip().split()
    if len(parts) != 2:
        continue
    ref, unix_str = parts
    if ref == "origin/HEAD":
        continue
    if pat_branch.search(ref):
        try:
            age = max(0.0, (now_ts - float(unix_str)) / 60.0)
        except ValueError:
            age = None
        if age is not None:
            commit_ages.append(age)
        matching_remote_branches.append({"ref": ref, "commit_age_minutes": age})

# Local worktrees matching issue-<id>
worktrees = []
cur: dict[str, str] = {}
for line in wt_list.splitlines() + [""]:
    if not line.strip():
        if cur.get("worktree"):
            worktrees.append(cur)
        cur = {}
    elif line.startswith("worktree "):
        cur["worktree"] = line[len("worktree "):].strip()
    elif line.startswith("branch "):
        cur["branch"] = line[len("branch "):].strip().replace("refs/heads/", "")

matching_worktrees = []
dirty_ages = []
for wt in worktrees:
    wt_path = wt.get("worktree", "")
    wt_branch = wt.get("branch", "")
    if not (pat_branch.search(wt_path) or pat_branch.search(wt_branch)):
        continue
    wt_commit_age = None
    c_proc = subprocess.run(
        ["git", "-C", wt_path, "log", "-1", "--format=%ct"],
        capture_output=True,
        text=True,
        check=False,
    )
    if c_proc.returncode == 0 and c_proc.stdout.strip():
        try:
            wt_commit_age = max(0.0, (now_ts - float(c_proc.stdout.strip())) / 60.0)
            commit_ages.append(wt_commit_age)
        except ValueError:
            pass

    dirty_files = []
    wt_dirty_age = None
    s_proc = subprocess.run(
        ["git", "-C", wt_path, "status", "--porcelain"],
        capture_output=True,
        text=True,
        check=False,
    )
    if s_proc.returncode == 0:
        for sline in s_proc.stdout.splitlines():
            if len(sline) >= 4:
                rel = sline[3:].strip()
                if " -> " in rel:
                    rel = rel.split(" -> ", 1)[1].strip()
                dirty_files.append(rel)
                full = os.path.join(wt_path, rel)
                if os.path.exists(full):
                    try:
                        age = max(0.0, (now_ts - os.stat(full).st_mtime) / 60.0)
                        if wt_dirty_age is None or age < wt_dirty_age:
                            wt_dirty_age = age
                    except OSError:
                        pass
    if wt_dirty_age is not None:
        dirty_ages.append(wt_dirty_age)

    matching_worktrees.append(
        {
            "path": wt_path,
            "branch": wt_branch,
            "commit_age_minutes": wt_commit_age,
            "dirty_count": len(dirty_files),
            "dirty_age_minutes": wt_dirty_age,
        }
    )

# Active local processes referencing any matching worktree path
active_processes = []
wt_paths = [w["path"] for w in matching_worktrees if w.get("path")]
if wt_paths:
    for pline in ps_out.splitlines():
        pline_s = pline.strip()
        if not pline_s:
            continue
        parts = pline_s.split(None, 1)
        if len(parts) != 2:
            continue
        pid, cmd = parts
        if pid == self_pid or pid == str(os.getpid()):
            continue
        if "agent-flow.sh inspect" in cmd or "validate_governance.py" in cmd or "ps -eo pid,command" in cmd:
            continue
        if any(p in cmd for p in wt_paths):
            active_processes.append(f"{pid} {cmd[:140]}")

payload = {
    "issue": int(issue_num),
    "state": issue.get("state"),
    "labels": labels,
    "ownership": own["ownership"],
    "self_owners": own["self_owners"],
    "other_owners": own["other_owners"],
    "current_owner": owner,
    "stale_minutes": stale_minutes,
    "latest_issue_activity_age_minutes": latest_issue_activity_age,
    "open_prs": matching_prs,
    "remote_branches": matching_remote_branches,
    "worktrees": matching_worktrees,
    "worktree_dirty_age_minutes": min(dirty_ages) if dirty_ages else None,
    "latest_commit_age_minutes": min(commit_ages) if commit_ages else None,
    "active_processes": active_processes,
}
evaluation = vg.evaluate_stall_status(payload)
result = {**payload, **evaluation}

if as_json:
    print(json.dumps(result, ensure_ascii=False, indent=2))
else:
    print(f"Issue #{issue_num} ({result['state']}) — ownership: {result['ownership']} (me: {owner})")
    print(f"  Labels:          {', '.join(labels) or '(none)'}")
    if latest_issue_activity_age is not None:
        print(f"  Issue activity:  {latest_issue_activity_age:.1f}m ago")
    print(f"  Open PRs:        {len(matching_prs)}")
    for pr in matching_prs:
        age_s = f"{pr['updated_age_minutes']:.1f}m ago" if pr["updated_age_minutes"] is not None else "unknown"
        draft_tag = " [draft]" if pr.get("is_draft") else ""
        print(f"    - PR #{pr['number']}{draft_tag} ({pr['headRefName']}) updated {age_s}, merge={pr['merge_state']}, pending_checks={pr['pending_checks']}")
    print(f"  Remote branches: {len(matching_remote_branches)}")
    for rb in matching_remote_branches:
        age_s = f"{rb['commit_age_minutes']:.1f}m ago" if rb["commit_age_minutes"] is not None else "unknown"
        print(f"    - {rb['ref']} (commit {age_s})")
    print(f"  Local worktrees: {len(matching_worktrees)}")
    for wt in matching_worktrees:
        c_s = f"{wt['commit_age_minutes']:.1f}m ago" if wt["commit_age_minutes"] is not None else "unknown"
        d_s = f"{wt['dirty_count']} dirty (newest {wt['dirty_age_minutes']:.1f}m ago)" if wt["dirty_age_minutes"] is not None else f"{wt['dirty_count']} dirty"
        print(f"    - {wt['path']} [{wt['branch']}] commit {c_s}, {d_s}")
    print(f"  Active procs:    {len(active_processes)}")
    for proc in active_processes:
        print(f"    - {proc}")
    print(f"Verdict: {result['verdict']} (can_takeover={result['can_takeover']})")
    for reason in result["reasons"]:
        print(f"  - {reason}")
    if result["verdict"] == "STALLED":
        print(f'Next step: scripts/agent-flow.sh claim {issue_num} --owner {owner} --takeover --reason "<findings>"')
    elif result["verdict"] == "ACTIVE":
        print("Next step: Do NOT interrupt this active task.")
    else:
        print("Next step: Skip this Issue; it belongs to another contributor.")

sys.exit(0 if result["can_takeover"] else 2)
PY
  if [[ "$as_json" == "true" ]]; then
    return 0
  fi
  return "$rc"
}

cmd_claim() {
  [[ $# -ge 1 ]] || die "Usage: claim <issue-number> [--owner <ID>] [--agent <name>] [--type <feat|fix|docs|chore|refactor>] [--slug <slug>] [--worktree-root <dir>] [--takeover --reason <msg> [--stale-minutes <N>] [--force-takeover]]"
  local issue_num="$1"
  shift
  [[ "$issue_num" =~ ^[0-9]+$ ]] || die "Issue number must be numeric: $issue_num"

  local explicit_owner=""
  local agent="${AGENT_NAME:-${USER:-agent}}"
  local branch_type="feat"
  local slug=""
  local wt_root
  wt_root="$(resolve_default_wt_root)"
  local takeover="false"
  local force_takeover="false"
  local stale_minutes="30"
  local reason=""

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --owner) explicit_owner="${2:-}"; shift 2 ;;
      --agent) agent="${2:-}"; shift 2 ;;
      --type) branch_type="${2:-}"; shift 2 ;;
      --slug) slug="${2:-}"; shift 2 ;;
      --worktree-root) wt_root="${2:-}"; shift 2 ;;
      --takeover) takeover="true"; shift ;;
      --force-takeover) force_takeover="true"; shift ;;
      --stale-minutes) stale_minutes="${2:-}"; shift 2 ;;
      --reason) reason="${2:-}"; shift 2 ;;
      *) die "Unknown option for claim: $1" ;;
    esac
  done

  case "$branch_type" in
    feat|fix|docs|chore|refactor|test|ci) ;;
    *) die "Invalid --type: $branch_type" ;;
  esac
  [[ "$stale_minutes" =~ ^[0-9]+$ ]] || die "--stale-minutes must be a non-negative integer"

  local owner
  owner="$(resolve_owner_id "$explicit_owner")"

  local issue_json
  issue_json="$(gh issue view "$issue_num" --json state,title,body,labels)"
  local state title body
  state="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["state"])' "$issue_json")"
  [[ "$state" == "OPEN" ]] || die "Issue #$issue_num is not OPEN (state: $state)"

  # Always block claiming or taking over another contributor's Issue
  local ownership_json ownership
  ownership_json="$(python3 -c 'import json,sys; print(json.dumps([l["name"] for l in json.loads(sys.argv[1]).get("labels", [])]))' "$issue_json" | python3 "$VALIDATOR" check-owner --owner "$owner" --stdin --json)"
  ownership="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["ownership"])' "$ownership_json")"
  if [[ "$ownership" == "other" ]]; then
    local other_str
    other_str="$(python3 -c 'import json,sys; print(", ".join(json.loads(sys.argv[1])["other_owners"]))' "$ownership_json")"
    die "Issue #$issue_num carries another contributor's ID label (${other_str}). Do NOT claim or take over."
  fi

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

  local has_in_progress has_blocked
  has_in_progress="$(python3 -c 'import json,sys; print("yes" if any(l["name"]=="status:in-progress" for l in json.loads(sys.argv[1]).get("labels",[])) else "no")' "$issue_json")"
  has_blocked="$(python3 -c 'import json,sys; print("yes" if any(l["name"]=="status:blocked" for l in json.loads(sys.argv[1]).get("labels",[])) else "no")' "$issue_json")"

  if [[ "$takeover" == "false" ]]; then
    if [[ "$ownership" == "self" || "$has_in_progress" == "yes" ]]; then
      die "Issue #$issue_num is already claimed (owner: ${owner}). Run 'scripts/agent-flow.sh inspect ${issue_num} --owner ${owner}' first; only if confirmed completely stalled, take over with 'scripts/agent-flow.sh claim ${issue_num} --owner ${owner} --takeover --reason \"<findings>\"'."
    fi
    if [[ "$has_blocked" == "yes" ]]; then
      die "Issue #$issue_num has label status:blocked. Resolve blocker or run inspect + --takeover."
    fi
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

    local branch="${branch_type}/issue-${issue_num}-${slug}"
    local wt_path="${wt_root}/${branch_type}-issue-${issue_num}-${slug}"

    ensure_owner_label "$owner"
    echo "Claiming Issue #${issue_num} for ${owner} (agent: ${agent}) on branch ${branch}..."
    gh issue edit "$issue_num" --add-label "status:in-progress" --add-label "$owner" --remove-label "status:ready" >/dev/null
    gh issue comment "$issue_num" --body "Claimed by \`${owner}\` (agent: \`${agent}\`) on branch \`${branch}\` (isolated worktree from \`origin/main\`)." >/dev/null

    git -C "$REPO_ROOT" fetch origin main
    mkdir -p "$wt_root"
    if [[ -d "$wt_path" ]]; then
      die "Worktree path already exists: $wt_path"
    fi
    git -C "$REPO_ROOT" worktree add -b "$branch" "$wt_path" origin/main

    echo "OK: Issue #${issue_num} claimed (owner: ${owner})."
    echo "BRANCH=${branch}"
    echo "WORKTREE=${wt_path}"
    return 0
  fi

  # Takeover path
  [[ -n "$reason" ]] || die "--reason \"<findings>\" is required with --takeover"

  local inspect_json verdict
  inspect_json="$(cmd_inspect "$issue_num" --owner "$owner" --stale-minutes "$stale_minutes" --json)"
  verdict="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["verdict"])' "$inspect_json")"

  if [[ "$verdict" == "OWNED_BY_OTHER" ]]; then
    die "Issue #$issue_num is owned by another contributor; takeover refused."
  fi
  if [[ "$verdict" == "ACTIVE" && "$force_takeover" == "false" ]]; then
    echo "Refusing takeover: Issue #${issue_num} appears ACTIVE:" >&2
    python3 -c 'import json,sys; [print("  -", r) for r in json.loads(sys.argv[1])["reasons"]]' "$inspect_json" >&2
    die "Do not interrupt an active task. Re-run inspect later or pass --force-takeover only after manual confirmation."
  fi

  ensure_owner_label "$owner"
  gh issue edit "$issue_num" --add-label "status:in-progress" --add-label "$owner" --remove-label "status:ready" --remove-label "status:blocked" >/dev/null
  gh issue comment "$issue_num" --body "Taken over by \`${owner}\` (agent: \`${agent}\`) after stall inspection (verdict: \`${verdict}\`, threshold: ${stale_minutes}m). Reason: ${reason}" >/dev/null

  # Reuse existing worktree, else existing remote branch, else fresh branch from origin/main
  local existing_wt existing_branch remote_ref
  existing_wt="$(python3 -c 'import json,sys; w=json.loads(sys.argv[1]).get("worktrees",[]); print(w[0]["path"] if w else "")' "$inspect_json")"
  existing_branch="$(python3 -c 'import json,sys; w=json.loads(sys.argv[1]).get("worktrees",[]); print(w[0]["branch"] if w else "")' "$inspect_json")"
  remote_ref="$(python3 -c 'import json,sys; r=json.loads(sys.argv[1]).get("remote_branches",[]); print(r[0]["ref"] if r else "")' "$inspect_json")"

  if [[ -n "$existing_wt" ]]; then
    echo "OK: Issue #${issue_num} taken over (reusing existing worktree)."
    echo "BRANCH=${existing_branch}"
    echo "WORKTREE=${existing_wt}"
  elif [[ -n "$remote_ref" ]]; then
    local local_branch="${remote_ref#origin/}"
    local wt_path="${wt_root}/${local_branch//\//-}"
    mkdir -p "$wt_root"
    git -C "$REPO_ROOT" fetch origin --quiet || true
    git -C "$REPO_ROOT" worktree add -B "$local_branch" "$wt_path" "$remote_ref"
    echo "OK: Issue #${issue_num} taken over (resuming remote branch ${remote_ref})."
    echo "BRANCH=${local_branch}"
    echo "WORKTREE=${wt_path}"
  else
    local branch="${branch_type}/issue-${issue_num}-${slug}"
    local wt_path="${wt_root}/${branch_type}-issue-${issue_num}-${slug}"
    git -C "$REPO_ROOT" fetch origin main
    mkdir -p "$wt_root"
    [[ ! -d "$wt_path" ]] || die "Worktree path already exists: $wt_path"
    git -C "$REPO_ROOT" worktree add -b "$branch" "$wt_path" origin/main
    echo "OK: Issue #${issue_num} taken over (fresh branch from origin/main)."
    echo "BRANCH=${branch}"
    echo "WORKTREE=${wt_path}"
  fi
}

cmd_unclaim() {
  [[ $# -ge 1 ]] || die "Usage: unclaim <issue-number> --reason <msg> [--owner <ID>] [--blocked] [--keep-owner]"
  local issue_num="$1"
  shift
  [[ "$issue_num" =~ ^[0-9]+$ ]] || die "Issue number must be numeric: $issue_num"

  local reason="" blocked="false" explicit_owner="" keep_owner="false"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --reason) reason="${2:-}"; shift 2 ;;
      --owner) explicit_owner="${2:-}"; shift 2 ;;
      --blocked) blocked="true"; shift ;;
      --keep-owner) keep_owner="true"; shift ;;
      *) die "Unknown option for unclaim: $1" ;;
    esac
  done
  [[ -n "$reason" ]] || die "--reason is required"

  local owner=""
  if [[ -n "$explicit_owner" ]]; then
    owner="$(resolve_owner_id "$explicit_owner")"
  else
    owner="$(resolve_owner_id "" 2>/dev/null || true)"
  fi

  if [[ "$blocked" == "true" ]]; then
    gh issue edit "$issue_num" --remove-label "status:in-progress" --remove-label "status:ready" --add-label "status:blocked" >/dev/null
    gh issue comment "$issue_num" --body "Unclaimed and marked \`status:blocked\`. Reason: ${reason}" >/dev/null
  else
    local edit_args=(--remove-label "status:in-progress" --remove-label "status:blocked" --add-label "status:ready")
    if [[ "$keep_owner" == "false" && -n "$owner" ]]; then
      edit_args+=(--remove-label "$owner")
    fi
    gh issue edit "$issue_num" "${edit_args[@]}" >/dev/null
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
    inspect) cmd_inspect "$@" ;;
    claim) cmd_claim "$@" ;;
    unclaim) cmd_unclaim "$@" ;;
    pr-check) cmd_pr_check "$@" ;;
    pr-submit) cmd_pr_submit "$@" ;;
    cleanup) cmd_cleanup "$@" ;;
    *) die "Unknown subcommand: $sub (run 'scripts/agent-flow.sh help')" ;;
  esac
}

main "$@"
