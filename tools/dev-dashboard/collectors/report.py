"""Generate Markdown progress brief from Mumbo dashboard snapshot."""

from __future__ import annotations

from datetime import datetime
from typing import Any


def _fmt_dur(sec: int | float | None) -> str:
    s = max(0, int(sec or 0))
    if s < 60:
        return f"{s}秒"
    m, r = divmod(s, 60)
    if m < 60:
        return f"{m}分{r}秒" if r else f"{m}分"
    h, m2 = divmod(m, 60)
    return f"{h}小时{m2}分"


STAGE_LABEL = {
    "ai_thinking": "AI 思考/输出",
    "compile": "编译/检查",
    "test": "测试/校验",
    "pr_ci_merge": "PR 合并/CI",
    "waiting": "等待交接",
}


def build_markdown_report(snapshot: dict[str, Any]) -> str:
    kpis = snapshot.get("kpis") or {}
    meta = snapshot.get("meta") or {}
    me = meta.get("me", "HOTXIANG")
    repo = meta.get("repo", "HOTXIANG/mumbo")
    scope = "仅本仓库" if meta.get("scope_mode") == "repo_only" else "全部工作区"
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

    lines: list[str] = [
        f"# {repo} · 开发进度与 Agent 简报",
        "",
        f"> 生成时间：{now_str} · 视角用户：`{me}` · 会话范围：{scope} · LS API：{'在线' if meta.get('ls_api_online') else '离线回退'}",
        "",
        "## 核心指标",
        "",
        "| 指标 | 当前数值 | 说明 |",
        "| --- | --- | --- |",
        f"| 运行中 / 活跃 Agent | {kpis.get('running_agents', 0)} 运行 / {kpis.get('active_agents', 0)} 活跃 | Swarm {kpis.get('active_swarms', 0)} · Worker {kpis.get('running_workers', 0)}运行/{kpis.get('bg_running_workers', 0)}后台 · 子Agent {kpis.get('subagents_alive', 0)} |",
        f"| 我方进行中 | {kpis.get('my_issues', 0)} 单 / {kpis.get('my_prs', 0)} PR | CI：✅ {kpis.get('my_ci_ok', 0)} / ❌ {kpis.get('my_ci_fail', 0)} / ⏳ {kpis.get('my_ci_pending', 0)} · Auto-Merge {kpis.get('my_auto_merge', 0)} |",
        f"| 里程碑总进度 | {kpis.get('milestone_avg_percent', 0)}% | 共 {kpis.get('epics_count', 0)} 个 Tracking Epic（均进度 {kpis.get('epic_avg_percent', 0)}%） |",
        f"| 未认领任务池 | {kpis.get('remaining_total', 0)} 单 | 可认领 {kpis.get('remaining_claimable', 0)} / 等依赖 {kpis.get('remaining_waiting_dep', 0)} / 待补规范 {kpis.get('remaining_needs_spec', 0)} / 阻塞 {kpis.get('remaining_blocked', 0)} |",
        f"| 他人进行中 | {kpis.get('others_issues', 0)} 单 / {kpis.get('others_prs', 0)} PR | 严格避开他人 ID 标签 |",
        f"| 24h 内合入 PR | {kpis.get('merged_24h_total', 0)} 个 | 我方 {kpis.get('merged_24h_mine', 0)} / 他人 {kpis.get('merged_24h_others', 0)} |",
        "",
    ]

    conflicts = snapshot.get("conflicts") or []
    if conflicts:
        lines.extend(["## 冲突与重叠提醒", ""])
        for c in conflicts:
            lines.append(f"- **#{c['issue']}** {c.get('title', '')} — {c['detail']}")
        lines.append("")

    # Milestones
    milestones = snapshot.get("milestones") or []
    if milestones:
        lines.extend(
            [
                "## 里程碑进度（M0–M5）",
                "",
                "| 里程碑 | 状态 | 完成度 | 已关/总单 | 验收目标 |",
                "| --- | --- | :---: | :---: | --- |",
            ]
        )
        for m in milestones:
            acc = (m.get("acceptance") or "-")[:80]
            lines.append(
                f"| {m.get('title', m.get('key', ''))} | {m.get('state', '')} | {m.get('percent', 0)}% | {m.get('closed_issues', 0)}/{m.get('total_issues', 0)} | {acc} |"
            )
        lines.append("")

    # 9-Module matrix
    modules = snapshot.get("modules") or []
    if modules:
        lines.extend(
            [
                "## 9 大模块矩阵（`area:*`）",
                "",
                "| 模块 | 技术栈 | 完成度 | 已关/总单 | 进行中 | 可认领 | 等依赖 | Open PR |",
                "| --- | --- | :---: | :---: | :---: | :---: | :---: | :---: |",
            ]
        )
        for mod in modules:
            lines.append(
                f"| `{mod['label']}` ({mod['name']}) | {mod['stack']} | {mod['percent']}% | {mod['closed']}/{mod['total']} | {mod['in_progress']} | {mod['claimable']} | {mod['waiting_dep']} | {mod['open_prs']} |"
            )
        lines.append("")

    # Tracking Epics
    epics = [e for e in (snapshot.get("epics") or []) if e.get("total", 0) > 0]
    if epics:
        lines.extend(
            [
                "## Tracking Epics 进度",
                "",
                "| 总览单 | 标题 | 进度 | 已完成 | 我方 | 他人 | 依赖/阻塞 |",
                "| --- | --- | :---: | :---: | :---: | :---: | :---: |",
            ]
        )
        for e in epics:
            lines.append(
                f"| #{e['number']} | {e['title'][:48]} | {e['percent']}% | {e['done']}/{e['total']} | {e['in_progress_me']} | {e['in_progress_other']} | {e['blocked']} |"
            )
        lines.append("")

    # Local dev stack & LiveKit fork
    ls = snapshot.get("local_stack") or {}
    if ls:
        svcs = ls.get("services") or []
        fk = ls.get("livekit_fork") or {}
        svc_line = " · ".join(
            f"{'🟢' if s['up'] else '⚪'} {s['name']}:{s['port']}" for s in svcs
        )
        dirty_n = fk.get("dirty_count", 0)
        fk_state = "干净上游" if fk.get("clean") else f"有 {dirty_n} 处改动"
        fk_line = (
            f"`{fk.get('path', 'livekit')}` @ `{fk.get('ref', '?')}`（{fk_state}）"
            if fk.get("exists")
            else "未检测到相邻 `../livekit` 仓库"
        )
        lines.extend(
            [
                "## 本地开发栈与 LiveKit Fork 边界",
                "",
                f"- 服务探测（{ls.get('up_count', 0)}/{ls.get('total_count', 0)} 在线）：{svc_line}",
                f"- LiveKit Fork：{fk_line}",
                "",
            ]
        )

    # Root Cause Analysis
    rca = snapshot.get("root_causes") or {}
    rca_items = rca.get("items") or []
    sq = rca.get("system_queue") or {}
    if sq or rca_items:
        tc_str = " ".join(f"{k}={v}" for k, v in sorted((sq.get("by_toolchain") or {}).items())) or "无"
        lines.extend(
            [
                "## 根因分析与主机健康",
                "",
                f"> CPU 负载 `{sq.get('load_1m', 0)} / {sq.get('cpu_cores', 0)} 核`（`{sq.get('load_ratio', 0)}x`） · 构建进程：{tc_str} · 磁盘可用 `{sq.get('disk_free_gb', 0)} GB`",
                "",
            ]
        )
        if not rca_items:
            lines.append("- 当前无显著阻塞根因。")
        else:
            sev_icon = {"critical": "🔴", "high": "🟠", "medium": "🟡"}
            for it in rca_items[:12]:
                chain_s = " → ".join(it.get("chain") or [])
                lines.append(
                    f"- {sev_icon.get(it.get('severity', ''), '•')} **{it.get('title', '')}**（{_fmt_dur(it.get('elapsed_sec'))}）"
                )
                if chain_s:
                    lines.append(f"  - 因果链：{chain_s}")
        lines.append("")

    # Active Agents
    active_agents = [a for a in (snapshot.get("agents") or []) if a.get("is_active")]
    lines.extend(["## 进行中 Agent / Swarm（Mumbo 作用域）", ""])
    if not active_agents:
        lines.append("- 当前无活跃 Mumbo Agent。")
    else:
        for a in active_agents:
            tag = "（当前看板）" if a.get("is_self") else ""
            st_lbl = "运行中" if a.get("is_running") else "Swarm 待命"
            bn = a.get("bottleneck") or {}
            bn_lbl = STAGE_LABEL.get(bn.get("stage", "waiting"), "等待交接")
            iss_str = " ".join(f"#{n}" for n in (a.get("issues") or [])[:6])
            lines.append(
                f"- **[{st_lbl}] {a['title']}** {tag} · `{a['short_id']}` · 卡点:{bn_lbl}({_fmt_dur(bn.get('elapsed_sec'))}) {iss_str}"
            )
    lines.append("")

    # My Open PRs
    my_prs = (snapshot.get("mine") or {}).get("open_prs") or []
    lines.extend([f"## 我方 Open PR（{len(my_prs)}）", ""])
    if not my_prs:
        lines.append("- 暂无。")
    else:
        for pr in my_prs:
            ci = pr.get("ci") or {}
            icon = {"success": "✅", "failure": "❌", "pending": "⏳"}.get(ci.get("state"), "⚪")
            am = "Auto-Merge ON" if pr.get("auto_merge_enabled") else ("do-not-merge" if pr.get("do_not_merge") else "Auto-Merge OFF")
            ms = pr.get("merge_state") or "-"
            lines.append(f"- {icon} **#{pr['number']}** `{pr['head_branch']}` [{am} · {ms}] — {pr['title']}")
    lines.append("")

    # Orphan worktrees
    orphans = snapshot.get("orphan_worktrees") or []
    if orphans:
        lines.extend([f"## 待清理 Worktree（{len(orphans)}）", ""])
        for o in orphans[:12]:
            lines.append(f"- `{o['name']}`（{o['reason']}）→ `{o['cleanup_cmd']}`")
        lines.append("")

    # Top claimable issues
    rem_issues = (snapshot.get("remaining") or {}).get("issues") or []
    claimable = [i for i in rem_issues if i.get("backlog_bucket") == "claimable"][:15]
    lines.extend(["## 可直接认领任务（Claimable Top 15）", ""])
    if not claimable:
        lines.append("- 暂无。")
    else:
        for i in claimable:
            p = i.get("priority") or "-"
            areas = ", ".join(i.get("areas") or []) or "-"
            lines.append(f"- **#{i['number']}** `[{p}]` `[{areas}]` {i['title']}")
    lines.append("")

    # Others
    contribs = (snapshot.get("others") or {}).get("contributors") or []
    lines.extend(["## 他人正在进行", ""])
    if not contribs:
        lines.append("- 暂无他人活跃认领或 PR。")
    else:
        for c in contribs:
            lines.append(
                f"### {c['name']}（Issue {len(c['issues'])} / Open PR {len(c['open_prs'])} / 近期合入 {len(c['merged_prs'])}）"
            )
            for pr in c["open_prs"][:8]:
                ci_icon = {"success": "✅", "failure": "❌", "pending": "⏳"}.get(
                    pr["ci"]["state"], "⚪"
                )
                lines.append(f"- PR {ci_icon} **#{pr['number']}** {pr['title']}")
            for i in c["issues"][:10]:
                lines.append(f"- Issue **#{i['number']}** {i['title']}")
            lines.append("")

    return "\n".join(lines).rstrip() + "\n"
