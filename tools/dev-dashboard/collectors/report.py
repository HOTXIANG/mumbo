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
    repo = meta.get("repo", "mumbo-org/mumbo")
    scope = "仅本仓库" if meta.get("scope_mode") == "repo_only" else "全部工作区"
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")

    closed_n = meta.get("closed_issues_count", 0)
    all_n = meta.get("all_issues_count", 0)
    overall_pct = kpis.get("overall_issue_percent", 0)

    lines: list[str] = [
        f"# {repo} · 开发进度与发版简报",
        "",
        f"> 生成时间：{now_str} · 视角用户：`{me}` · 会话范围：{scope} · LS API：{'在线' if meta.get('ls_api_online') else '离线回退'}",
        "",
        "## 核心指标",
        "",
        "| 指标 | 当前数值 | 说明 |",
        "| --- | --- | --- |",
        f"| 活跃 Agent / 众包站 | {kpis.get('running_agents', 0)} 运行 / {kpis.get('active_agents', 0)} 活跃 | Swarm {kpis.get('active_swarms', 0)} · 有效 Worker {kpis.get('active_workers', 0)}（运行 {kpis.get('running_workers', 0)}） |",
        f"| 总体 Issue 进度 | {closed_n}/{all_n} ({overall_pct}%) | 里程碑均进度 {kpis.get('milestone_avg_percent', 0)}% · Epics 进行 {kpis.get('epics_open_count', 0)} / 完成 {kpis.get('epics_closed_count', 0)} |",
        f"| 我方进行中 | {kpis.get('my_issues', 0)} 单 / {kpis.get('my_prs', 0)} PR | CI：✅ {kpis.get('my_ci_ok', 0)} / ❌ {kpis.get('my_ci_fail', 0)} / ⏳ {kpis.get('my_ci_pending', 0)} · Auto-Merge {kpis.get('my_auto_merge', 0)} |",
        f"| 24h 合入吞吐 | {kpis.get('merged_24h_total', 0)} PR | 我方 {kpis.get('merged_24h_mine', 0)} / 他人 {kpis.get('merged_24h_others', 0)} · 近 1h {kpis.get('merged_1h_total', 0)} |",
        f"| 未认领任务池 | {kpis.get('remaining_total', 0)} 单 | 可认领 {kpis.get('remaining_claimable', 0)} / 等依赖 {kpis.get('remaining_waiting_dep', 0)} / 待补规范 {kpis.get('remaining_needs_spec', 0)} / 阻塞 {kpis.get('remaining_blocked', 0)} |",
        f"| 发版与 UI 参考库 | Preview 资产 {kpis.get('preview_assets_count', 0)} 个 | UI 参考 {kpis.get('ui_ref_kits_count', 0)} 套（{kpis.get('ui_ref_screenshots_count', 0)} 张截图） · 孤儿 WT {kpis.get('orphan_worktrees', 0)} 个 |",
        "",
    ]

    # Rolling Preview & Release status
    rel = snapshot.get("release_status") or {}
    pv = rel.get("preview") or {}
    rq = snapshot.get("repo_quality") or {}
    git_info = rq.get("git") or {}
    lines.extend(["## Rolling Preview 发版态势", ""])
    if pv.get("exists"):
        behind = git_info.get("commits_since_preview")
        drift = f" · 落后 main `{behind}` 个提交" if behind is not None else ""
        plats = ", ".join(pv.get("platforms_present") or []) or "-"
        lines.append(
            f"- Tag `{pv.get('tag', 'preview')}` · 资产 {pv.get('asset_count', 0)} 个（{plats}）{drift}"
        )
        if git_info.get("head_sha"):
            lines.append(
                f"- 当前 `main`: `{git_info['head_sha']}` — {git_info.get('head_subject', '')}（24h 提交 {git_info.get('commits_24h', 0)} / 7d 提交 {git_info.get('commits_7d', 0)}）"
            )
        for a in (pv.get("assets") or [])[:8]:
            lines.append(f"  - `{a['name']}` ({a['platform']} · {a['size_mb']} MB)")
    else:
        lines.append("- 暂未检测到 `preview` Release。")
    rel_runs = rel.get("release_runs") or []
    if rel_runs:
        r0 = rel_runs[0]
        st_lbl = r0.get("conclusion") or r0.get("status")
        lines.append(f"- 最新发版工作流：{r0.get('workflow', '')} — `{st_lbl}`")
    lines.append("")

    # 24h velocity breakdown
    vel = snapshot.get("velocity_24h") or {}
    if vel.get("total"):
        authors = " · ".join(f"{k}: {v}" for k, v in list((vel.get("by_author") or {}).items())[:8])
        scopes = " · ".join(f"{k}: {v}" for k, v in list((vel.get("by_scope") or {}).items())[:10])
        lines.extend(
            [
                "## 24h 交付吞吐分析",
                "",
                f"- 贡献者：{authors or '-'}",
                f"- 热门模块 Scope：{scopes or '-'}",
                "",
            ]
        )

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

    # 10-Module matrix
    modules = snapshot.get("modules") or []
    if modules:
        lines.extend(
            [
                "## 10 大模块矩阵（含 `admin/`）",
                "",
                "| 模块 | 技术栈 | 完成度 | 已关/总单 | 进行中 | 可认领 | Open PR |",
                "| --- | --- | :---: | :---: | :---: | :---: | :---: |",
            ]
        )
        for mod in modules:
            lines.append(
                f"| `{mod['label']}` ({mod['name']}) | {mod['stack']} | {mod['percent']}% | {mod['closed']}/{mod['total']} | {mod['in_progress']} | {mod['claimable']} | {mod['open_prs']} |"
            )
        lines.append("")

    # Tracking Epics (open + closed)
    epics = snapshot.get("epics") or []
    if epics:
        lines.extend(
            [
                "## Tracking Epics 进度（进行中 + 已完成）",
                "",
                "| 总览单 | 状态 | 标题 | 进度 | 已完成 |",
                "| --- | :---: | --- | :---: | :---: |",
            ]
        )
        for e in epics[:12]:
            lines.append(
                f"| #{e['number']} | {e.get('state', 'OPEN')} | {e['title'][:48]} | {e['percent']}% | {e['done']}/{e['total']} |"
            )
        lines.append("")

    # UI Reference Kits & QA Suites
    ui_ref = rq.get("ui_reference") or {}
    kits = ui_ref.get("kits") or []
    if kits:
        lines.extend(
            [
                f"## Apple-First UI 参考库（{ui_ref.get('kit_count', 0)} 套 / {ui_ref.get('total_screenshots', 0)} 张截图）",
                "",
                "| Kit | 规范文档 | 截图 (Light/Dark) | README |",
                "| --- | :---: | :---: | :---: |",
            ]
        )
        for k in kits:
            lines.append(
                f"| `{k['slug']}` | {k['spec_docs']} | {k['screenshots_total']} ({k['screenshots_light']}/{k['screenshots_dark']}) | {'✅' if k['has_readme'] else '—'} |"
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
                lines.append(
                    f"- {sev_icon.get(it.get('severity', ''), '•')} **{it.get('title', '')}**（{_fmt_dur(it.get('elapsed_sec'))}）"
                )
        lines.append("")

    # Active Agents
    active_agents = [a for a in (snapshot.get("agents") or []) if a.get("is_active")]
    lines.extend(["## 活跃 Agent / 众包站（Mumbo 作用域）", ""])
    if not active_agents:
        lines.append("- 当前无活跃 Mumbo Agent。")
    else:
        for a in active_agents:
            tag = "（当前看板）" if a.get("is_self") else ""
            st_lbl = "运行中" if a.get("is_running") else "Swarm 活跃"
            bn = a.get("bottleneck") or {}
            bn_lbl = STAGE_LABEL.get(bn.get("stage", "waiting"), "等待交接")
            iss_str = " ".join(f"#{n}" for n in (a.get("issues") or [])[:6])
            lines.append(
                f"- **[{st_lbl}] {a['title']}** {tag} · `{a['short_id']}` · 卡点:{bn_lbl}({_fmt_dur(bn.get('elapsed_sec'))}) {iss_str}"
            )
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

    return "\n".join(lines).rstrip() + "\n"
