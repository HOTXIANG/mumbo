(() => {
  const STAGE_META = {
    ai_thinking: { label: "AI 思考/输出", short: "AI", icon: "🤖" },
    compile: { label: "编译/检查", short: "编译", icon: "🔨" },
    test: { label: "测试/校验", short: "测试", icon: "🧪" },
    pr_ci_merge: { label: "PR 合并/CI", short: "PR/CI", icon: "🔀" },
    waiting: { label: "等待交接", short: "等待", icon: "⏸" },
  };
  const STAGE_KEYS = ["ai_thinking", "compile", "test", "pr_ci_merge", "waiting"];

  const RCA_CAT_LABEL = {
    cpu_build_storm: "多工具链并发过载",
    cargo_file_lock: "Cargo 文件锁",
    build_test_error: "编译/测试报错",
    hung_test: "单测疑似卡死",
    pr_governance_failed: "PR 治理失败",
    ci_failed: "CI 失败阻塞",
    pr_conflict_dirty: "PR 代码冲突",
    pr_ready_no_automerge: "全绿未自动合入",
    ci_queue: "CI 排队/长耗时",
    release_workflow_failed: "发版流水线失败",
    preview_release_stale: "Preview 产物落后",
    stalled_self_issue: "认领单疑似卡死",
    orphan_worktree: "待清理 Worktree",
    needs_spec_backlog: "待补规范积压",
    swarm_stall: "Swarm 交接停滞",
    ai_thinking_slow: "AI 思考长耗时",
    disk_low: "磁盘空间不足",
  };
  const SEV_LABEL = { critical: "严重", high: "高优", medium: "关注" };
  const SEV_CHIP = { critical: "chip-red", high: "chip-amber", medium: "chip-cyan" };

  const BUCKET_META = {
    claimable: ["chip-green", "可直接认领"],
    waiting_dep: ["chip-indigo", "等待依赖"],
    needs_spec: ["chip-amber", "待补规范"],
    open_decision: ["chip-purple", "待决策"],
    blocked: ["chip-red", "已阻塞"],
  };

  const state = {
    data: null,
    activeTab: "overview",
    rcaFilter: "all",
    agentFilter: "active",
    agentStageFilter: "",
    showKilledChildren: false,
    agentSearch: "",
    epicFilter: "all",
    mergedFilter: "all",
    remBucket: "all",
    remPrio: "",
    remArea: "",
    remType: "",
    remMs: "",
    remSearch: "",
    othersSearch: "",
    autoRefresh: true,
    countdown: 10,
    reportMd: "",
    logCtx: null,
  };

  const $ = (sel) => document.querySelector(sel);
  const $$ = (sel) => Array.from(document.querySelectorAll(sel));

  function esc(s) {
    return String(s ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;");
  }

  function showToast(msg) {
    const t = $("#toast");
    if (!t) return;
    t.textContent = msg;
    t.classList.remove("hidden");
    clearTimeout(showToast._timer);
    showToast._timer = setTimeout(() => t.classList.add("hidden"), 2200);
  }

  async function copyText(text, label = "已复制命令") {
    try {
      await navigator.clipboard.writeText(text);
      showToast(label);
    } catch {
      const ta = document.createElement("textarea");
      ta.value = text;
      document.body.appendChild(ta);
      ta.select();
      document.execCommand("copy");
      ta.remove();
      showToast(label);
    }
  }

  function fmtDuration(sec) {
    const s = Math.max(0, Math.floor(Number(sec) || 0));
    if (s < 60) return `${s}秒`;
    const m = Math.floor(s / 60);
    const r = s % 60;
    if (m < 60) return r > 0 ? `${m}分${r}秒` : `${m}分`;
    const h = Math.floor(m / 60);
    return `${h}小时${m % 60}分`;
  }

  function fmtShortDur(sec) {
    const s = Math.max(0, Math.floor(Number(sec) || 0));
    if (s < 60) return `${s}s`;
    const m = Math.floor(s / 60);
    if (m < 60) return `${m}m`;
    const h = Math.floor(m / 60);
    return m % 60 ? `${h}h${m % 60}m` : `${h}h`;
  }

  function relTime(iso) {
    if (!iso) return "—";
    const t = Date.parse(iso);
    if (!Number.isFinite(t)) return "—";
    const diff = Math.max(0, Math.floor((Date.now() - t) / 1000));
    if (diff < 10) return "刚刚";
    if (diff < 60) return `${diff}秒前`;
    if (diff < 3600) return `${Math.floor(diff / 60)}分钟前`;
    if (diff < 86400) return `${Math.floor(diff / 3600)}小时前`;
    return `${Math.floor(diff / 86400)}天前`;
  }

  function fmtClock(iso) {
    if (!iso) return "—";
    const d = new Date(iso);
    return Number.isNaN(d.getTime()) ? "—" : d.toLocaleTimeString("zh-CN", { hour12: false });
  }

  function localHourLabel(iso) {
    if (!iso) return "";
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return "";
    return `${String(d.getHours()).padStart(2, "0")}h`;
  }

  function stagePillHtml(stageObj, opts = {}) {
    if (!stageObj || !stageObj.stage) return "";
    const key = stageObj.stage;
    const meta = STAGE_META[key] || { label: key, short: key, icon: "•" };
    const elapsed = Number(stageObj.elapsed_sec || 0);
    const liveSince = key !== "waiting" && stageObj.substage !== "ci_failed" && stageObj.substage !== "ready_to_merge" && stageObj.started_at
      ? stageObj.started_at : "";
    const slow = key !== "waiting" && elapsed >= 300 && !opts.noSlow;
    const durText = elapsed > 0 || liveSince
      ? (liveSince
          ? `<span class="mono" data-live-since="${esc(liveSince)}">${esc(fmtDuration(elapsed))}</span>`
          : `<span class="mono">${esc(fmtDuration(elapsed))}</span>`)
      : "";
    let lbl = meta.label;
    if (stageObj.substage === "ci_pending") lbl = "CI 运行中";
    else if (stageObj.substage === "ci_failed") lbl = "CI 失败";
    else if (stageObj.substage === "ready_to_merge") lbl = "待合入";
    return `<span class="stage-pill stage-${esc(key)} ${slow ? "slow" : ""}" title="${esc(stageObj.detail || lbl)}">${meta.icon} ${esc(opts.compact ? meta.short : lbl)}${durText ? ` · ${durText}` : ""}</span>`;
  }

  function breakdownBarHtml(stats, totalActiveSec) {
    const activeKeys = ["ai_thinking", "compile", "test", "pr_ci_merge"];
    const total = Number(totalActiveSec || activeKeys.reduce((acc, k) => acc + Number((stats && stats[k]) || 0), 0));
    if (!total) return "";
    const segs = activeKeys.map((k) => {
      const v = Number((stats && stats[k]) || 0);
      if (v <= 0) return "";
      const pct = ((v / total) * 100).toFixed(1);
      return `<div class="bn-seg stage-${k}" style="width:${pct}%" title="${STAGE_META[k].label}: ${fmtDuration(v)} (${pct}%)"></div>`;
    }).join("");
    const legend = activeKeys.map((k) => {
      const v = Number((stats && stats[k]) || 0);
      if (v <= 0) return "";
      return `<span class="bn-legend-item"><span class="bn-swatch stage-${k}"></span>${STAGE_META[k].short} ${fmtShortDur(v)}</span>`;
    }).join("");
    return `<div class="mini-breakdown"><div class="mini-bar">${segs}</div><div class="row gap-sm wrap">${legend}</div></div>`;
  }

  function actionButtonsHtml(actions, small = false) {
    const cls = small ? " act-btn-xs" : "";
    return (actions || []).map((act) => {
      if (act.kind === "url" && act.url) {
        return `<a class="act-btn${cls} primary" href="${esc(act.url)}" target="_blank" rel="noreferrer">${esc(act.label)} ↗</a>`;
      }
      if (act.kind === "task_log") {
        return `<button type="button" class="act-btn${cls} danger" data-task-log-owner="${esc(act.conv_id)}" data-task-log-id="${esc(act.task_id)}" data-task-log-title="${esc(act.title || act.task_id)}">📜 ${esc(act.label)}</button>`;
      }
      if (act.kind === "drawer") {
        return `<button type="button" class="act-btn${cls}" data-drawer-id="${esc(act.conv_id)}" data-drawer-focus="${esc(act.focus_section || "")}">🔎 ${esc(act.label)}</button>`;
      }
      if (act.kind === "tab") {
        return `<button type="button" class="act-btn${cls}" data-jump-tab="${esc(act.tab)}" data-jump-anchor="${esc(act.anchor || "")}">↳ ${esc(act.label)}</button>`;
      }
      if (act.kind === "copy") {
        return `<button type="button" class="act-btn${cls}" data-copy-cmd="${esc(act.cmd)}">📋 ${esc(act.label)}</button>`;
      }
      return "";
    }).join("");
  }

  function ciBadge(ci) {
    if (!ci || ci.state === "none") return `<span class="chip chip-muted">CI 无</span>`;
    const liveAttr = ci.state === "pending" && ci.started_at ? ` data-live-since="${esc(ci.started_at)}"` : "";
    const durHtml = ci.elapsed_sec || liveAttr
      ? ` · <span class="mono"${liveAttr}>${esc(fmtDuration(ci.elapsed_sec || 0))}</span>` : "";
    if (ci.state === "success") return `<span class="chip chip-green">CI 通过 (${ci.success})${durHtml}</span>`;
    if (ci.state === "pending") return `<span class="chip chip-amber">CI 运行中 (${ci.pending})${durHtml}</span>`;
    const names = (ci.failed_checks || []).slice(0, 3).join(", ");
    return `<span class="chip chip-red" title="${esc(names)}">CI 失败 (${ci.failure})${durHtml}</span>`;
  }

  function autoMergeBadge(pr) {
    if (pr.is_draft) return `<span class="chip chip-muted">Draft</span>`;
    if (pr.do_not_merge) return `<span class="chip chip-amber">do-not-merge</span>`;
    if (pr.auto_merge_enabled) return `<span class="chip chip-green">Auto-Merge ON</span>`;
    return `<span class="chip chip-muted">Auto-Merge OFF</span>`;
  }

  function mergeStateBadge(ms) {
    if (!ms) return "";
    if (ms === "CLEAN") return `<span class="chip chip-green chip-mono">CLEAN</span>`;
    if (ms === "DIRTY") return `<span class="chip chip-red chip-mono">DIRTY</span>`;
    if (ms === "BLOCKED") return `<span class="chip chip-amber chip-mono">BLOCKED</span>`;
    return `<span class="chip chip-muted chip-mono">${esc(ms)}</span>`;
  }

  function statusBadge(st) {
    const map = {
      done: ["chip-green", "已完成"],
      in_progress_me: ["chip-amber", "我方进行"],
      in_progress_other: ["chip-indigo", "他人进行"],
      ready: ["chip-green", "可认领"],
      claimable: ["chip-green", "可认领"],
      waiting_dep: ["chip-indigo", "等依赖"],
      needs_spec: ["chip-amber", "待补规范"],
      open_decision: ["chip-purple", "待决策"],
      blocked: ["chip-red", "阻塞"],
      open: ["chip-muted", "待开启"],
      todo: ["chip-muted", "待办"],
    };
    const [cls, label] = map[st] || ["chip-muted", st];
    return `<span class="chip ${cls}">${esc(label)}</span>`;
  }

  function childStatusMeta(st) {
    const map = {
      running: ["dot-pulse", "chip-green", "运行中"],
      bg_running: ["dot-amber", "chip-amber", "后台任务"],
      waiting: ["dot-blue", "chip-cyan", "待命"],
      alive: ["dot-blue", "chip-cyan", "存活"],
      killed: ["dot-idle", "chip-muted", "已结束"],
    };
    return map[st] || ["dot-idle", "chip-muted", st || "未知"];
  }

  function parentStatusMeta(a) {
    const st = a.activity_state || (a.is_running ? "running" : a.recent_24h ? "recent" : "idle");
    if (st === "running") return ["dot-pulse", "chip-green", "运行中"];
    if (st === "swarm_active") return ["dot-amber", "chip-amber", a.is_swarm ? "Swarm 活跃" : "子Agent 活跃"];
    if (st === "recent") return ["dot-blue", "chip-muted", "近 24h"];
    return ["dot-idle", "chip-muted", "空闲"];
  }

  function switchTab(tabName, anchorId = "") {
    state.activeTab = tabName;
    $$(".tab").forEach((el) => el.classList.toggle("active", el.dataset.tab === tabName));
    $$(".tab-panel").forEach((el) => el.classList.toggle("active", el.id === `tab-${tabName}`));
    if (anchorId) {
      setTimeout(() => {
        const el = document.getElementById(anchorId);
        if (el) el.scrollIntoView({ behavior: "smooth", block: "start" });
      }, 40);
    }
  }

  async function fetchDashboard(forcePost = false) {
    const btn = $("#btnRefresh");
    if (forcePost) {
      btn.disabled = true;
      btn.textContent = "刷新中…";
    }
    try {
      const resp = await fetch(forcePost ? "/api/refresh" : "/api/dashboard", {
        method: forcePost ? "POST" : "GET",
      });
      if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
      state.data = await resp.json();
      state.countdown = 10;
      renderAll();
    } catch (err) {
      const eb = $("#errorBanner");
      eb.classList.remove("hidden");
      eb.textContent = `拉取状态失败：${err.message}`;
    } finally {
      if (forcePost) {
        btn.disabled = false;
        btn.textContent = "立即刷新";
      }
    }
  }

  function renderAll() {
    const d = state.data;
    if (!d) return;
    renderHeader(d);
    renderBanners(d);
    renderKpis(d);
    renderBottleneckRadar(d);
    renderDeliveryStrip(d);
    renderLocalStack(d);
    renderOverview(d);
    renderRcaTab(d);
    renderAgents(d);
    renderProjects(d);
    renderRemaining(d);
    renderOthers(d);
  }

  function renderHeader(d) {
    const m = d.meta || {};
    const git = ((d.repo_quality || {}).git) || {};
    $("#repoBadge").textContent = `${m.repo || "mumbo-org/mumbo"} · ${m.me || "HOTXIANG"}`;
    const scopeText = m.scope_mode === "all_projects"
      ? "全部工作区"
      : `仅 Mumbo${m.filtered_out_count ? ` (已滤 ${m.filtered_out_count})` : ""}`;
    $("#scopeBadge").textContent = scopeText;
    const hb = $("#headBadge");
    if (git.head_sha) {
      hb.classList.remove("hidden");
      hb.textContent = `main@${git.head_sha}`;
      hb.title = git.head_subject || "";
    } else {
      hb.classList.add("hidden");
    }
    $("#lsDot").className = `dot ${m.ls_api_online ? "dot-on" : "dot-off"}`;
    $("#lsText").textContent = m.ls_api_online ? "LS API 在线" : "LS API 离线（本地回退）";
    $("#ghUpdated").textContent = `GitHub: ${fmtClock(m.github_collected_at)} (${relTime(m.github_collected_at)})`;
    $("#agUpdated").textContent = `Agent: ${fmtClock(m.agents_collected_at)}`;
  }

  function renderBanners(d) {
    const ghErrs = (d.meta && d.meta.github_errors) || [];
    const eb = $("#errorBanner");
    if (ghErrs.length) {
      eb.classList.remove("hidden");
      eb.innerHTML = `<strong>GitHub 数据告警：</strong>${esc(ghErrs.join(" | "))}`;
    } else {
      eb.classList.add("hidden");
    }

    const conflicts = d.conflicts || [];
    const cb = $("#conflictBanner");
    if (conflicts.length) {
      cb.classList.remove("hidden");
      cb.innerHTML = `<strong>检测到 ${conflicts.length} 处认领 / PR 冲突：</strong><ul>` +
        conflicts.map((c) => `<li><a href="${esc(c.url)}" target="_blank" rel="noreferrer">#${c.issue}</a> ${esc(c.title)} — ${esc(c.detail)}</li>`).join("") +
        `</ul>`;
    } else {
      cb.classList.add("hidden");
    }
  }

  function renderKpis(d) {
    const k = d.kpis || {};
    const m = d.meta || {};
    const rel = d.release_status || {};
    const pv = rel.preview || {};
    const relRuns = rel.release_runs || [];
    const runInFlight = relRuns.some((r) => r.status === "in_progress" || r.status === "queued");

    const runN = k.running_agents ?? 0;
    const waitN = Math.max(0, (k.active_agents ?? 0) - runN);
    $("#kpiRunning").textContent = `${runN} / ${k.active_agents ?? runN}`;
    $("#kpiRunningSub").textContent = `Swarm ${k.active_swarms ?? 0} · 有效 Worker ${k.active_workers ?? 0} (运行 ${k.running_workers ?? 0}) · 待命 ${waitN}`;

    $("#kpiOverall").textContent = `${m.closed_issues_count ?? 0}/${m.all_issues_count ?? 0} (${k.overall_issue_percent ?? 0}%)`;
    $("#kpiOverallSub").textContent = `里程碑 ${k.milestone_avg_percent ?? 0}% · 可认领 ${k.remaining_claimable ?? 0} · 进行 ${m.open_issues_count ?? 0}`;

    if ((k.my_prs ?? 0) > 0) {
      $("#kpiMine").textContent = `${k.my_issues ?? 0} 单 / ${k.my_prs ?? 0} PR`;
      $("#kpiMineSub").textContent = `CI ✅${k.my_ci_ok ?? 0} ❌${k.my_ci_fail ?? 0} ⏳${k.my_ci_pending ?? 0} · AM ${k.my_auto_merge ?? 0}`;
    } else {
      $("#kpiMine").textContent = `0 Open · 畅通`;
      $("#kpiMineSub").textContent = `认领中 ${k.my_issues ?? 0} 单 · 24h 已合 ${k.merged_24h_mine ?? 0} PR`;
    }

    $("#kpiMerged").textContent = `${k.merged_24h_total ?? 0}`;
    $("#kpiMergedSub").textContent = `我方 ${k.merged_24h_mine ?? 0} / 他人 ${k.merged_24h_others ?? 0} · 近1h ${k.merged_1h_total ?? 0}`;

    if (pv.exists) {
      const behind = k.commits_since_preview;
      const stTxt = runInFlight ? "构建中" : (behind === 0 ? "同步" : (behind != null ? `差 ${behind} 提交` : "已发布"));
      $("#kpiPreview").textContent = `${pv.asset_count ?? 0} 产物`;
      $("#kpiPreviewSub").textContent = `${pv.tag || "preview"} · ${stTxt}`;
    } else {
      $("#kpiPreview").textContent = "未发布";
      $("#kpiPreviewSub").textContent = runInFlight ? "发版流水线运行中…" : "暂无 preview Release";
    }

    $("#kpiQuality").textContent = `UI ${k.ui_ref_kits_count ?? 0} 套`;
    $("#kpiQualitySub").textContent = `截图 ${k.ui_ref_screenshots_count ?? 0} · 孤儿WT ${k.orphan_worktrees ?? 0} · 告警 ${k.rca_critical_high ?? 0}`;

    const rcaN = k.rca_critical_high ?? 0;
    const rcaBadge = $("#tabCountRca");
    rcaBadge.textContent = rcaN;
    rcaBadge.classList.toggle("alert", rcaN > 0);
    $("#tabCountAgents").textContent = k.active_agents ?? runN;
    $("#tabCountProjects").textContent = (d.modules || []).length;
    $("#tabCountRemaining").textContent = k.remaining_total ?? 0;
    $("#tabCountOthers").textContent = (k.others_issues ?? 0) + (k.others_prs ?? 0);
  }

  function renderBottleneckRadar(d) {
    const rcaItems = ((d.root_causes || {}).items || []).filter((it) => it.severity === "critical" || it.severity === "high");
    const strip = $("#ovRcaStrip");
    if (rcaItems.length) {
      strip.classList.remove("hidden");
      strip.innerHTML = rcaItems.slice(0, 3).map((it) => `
        <div class="rca-mini-card ${esc(it.severity)}">
          <div class="row gap-sm" style="justify-content:space-between;align-items:flex-start">
            <span class="chip ${SEV_CHIP[it.severity] || "chip-muted"}">${esc(SEV_LABEL[it.severity] || it.severity)} · ${esc(RCA_CAT_LABEL[it.category] || it.category)}</span>
            ${it.elapsed_sec ? `<span class="muted mono">${esc(fmtDuration(it.elapsed_sec))}</span>` : ""}
          </div>
          <div style="font-size:12px;font-weight:600">${esc(it.title)}</div>
          <div class="row gap-sm wrap">${actionButtonsHtml((it.actions || []).slice(0, 2), true)}</div>
        </div>`).join("");
    } else {
      strip.classList.add("hidden");
    }

    const bns = d.bottlenecks || {};
    const counts = bns.counts || {};
    const totalTime = bns.total_time_sec || {};
    const totalActive = Number(bns.total_active_sec || 0);
    $("#bnTotalActive").textContent = totalActive > 0 ? `累计有效耗时 ${fmtDuration(totalActive)}` : "暂无有效耗时样本";

    $("#bnStagePills").innerHTML = STAGE_KEYS.map((k) => {
      const m = STAGE_META[k];
      return `<button type="button" class="bn-count-btn stage-${k}" data-bn-stage="${k}">
        <span>${m.icon} ${m.label}</span>
        <span class="bn-num">${counts[k] || 0}</span>
      </button>`;
    }).join("");

    const activeKeys = ["ai_thinking", "compile", "test", "pr_ci_merge"];
    if (totalActive > 0) {
      $("#bnTimeBar").innerHTML = activeKeys.map((k) => {
        const v = Number(totalTime[k] || 0);
        if (v <= 0) return "";
        const pct = ((v / totalActive) * 100).toFixed(1);
        return `<div class="bn-seg stage-${k}" style="width:${pct}%" title="${STAGE_META[k].label}: ${fmtDuration(v)} (${pct}%)"></div>`;
      }).join("");
      $("#bnTimeLegend").innerHTML = activeKeys.map((k) => {
        const v = Number(totalTime[k] || 0);
        const pct = Math.round((v / totalActive) * 100);
        return `<span class="bn-legend-item"><span class="bn-swatch stage-${k}"></span>${STAGE_META[k].short} ${fmtDuration(v)} (${pct}%)</span>`;
      }).join("");
    } else {
      $("#bnTimeBar").innerHTML = "";
      $("#bnTimeLegend").innerHTML = `<span class="muted">等待采集到步骤耗时…</span>`;
    }

    const top = (bns.top_stuck || []).slice(0, 6);
    $("#bnTopStuck").innerHTML = top.length
      ? top.map((t) => `
          <div class="bn-top-row" data-agent-id="${esc(t.id)}">
            ${stagePillHtml(t, { compact: true })}
            <span class="bn-top-title">${esc(t.title)}</span>
            ${t.actor ? `<span class="chip chip-muted chip-mono">${esc(t.actor)}</span>` : ""}
            <span class="bn-top-detail" title="${esc(t.detail)}">${esc(t.detail || "—")}</span>
          </div>`).join("")
      : `<div class="muted">当前无活跃 Mumbo 卡点。</div>`;
  }

  function renderDeliveryStrip(d) {
    const rel = d.release_status || {};
    const pv = rel.preview || {};
    const relRuns = rel.release_runs || [];
    const rq = d.repo_quality || {};
    const git = rq.git || {};
    const uiRef = rq.ui_reference || {};
    const pills = [];

    if (pv.exists) {
      const behind = git.commits_since_preview;
      const cls = behind != null && behind >= 10 ? "chip-amber" : "chip-green";
      pills.push(`<a class="svc-pill up" href="${esc(pv.url)}" target="_blank" rel="noreferrer"><span class="dot dot-on"></span><span><strong>${esc(pv.tag)}</strong></span><span class="port">${pv.asset_count} 资产 · ${esc(relTime(pv.latest_asset_at || pv.published_at))}</span></a>`);
      if (behind != null) {
        pills.push(`<span class="chip ${cls} chip-mono">${behind === 0 ? "与 main 同步" : `落后 main ${behind} 提交`}</span>`);
      }
      (pv.platforms_present || []).forEach((p) => pills.push(`<span class="chip chip-cyan">${esc(p)}</span>`));
    } else {
      pills.push(`<span class="svc-pill"><span class="dot dot-idle"></span><span>preview Release 暂无</span></span>`);
    }

    if (relRuns.length) {
      const r0 = relRuns[0];
      const isRun = r0.status === "in_progress" || r0.status === "queued";
      const cls = isRun ? "chip-amber" : (r0.conclusion === "failure" ? "chip-red" : "chip-green");
      const lbl = isRun ? `构建中 (${r0.status})` : (r0.conclusion || r0.status);
      pills.push(`<a class="chip ${cls}" href="${esc(r0.url)}" target="_blank" rel="noreferrer">${esc(r0.workflow)}: ${esc(lbl)}</a>`);
    }

    pills.push(`<span class="chip chip-indigo">UI 参考 ${uiRef.kit_count ?? 0} 套 / ${uiRef.total_screenshots ?? 0} 图</span>`);
    pills.push(`<span class="chip chip-muted chip-mono">24h ${git.commits_24h ?? 0} commit · 7d ${git.commits_7d ?? 0}</span>`);
    $("#ovReleaseStrip").innerHTML = pills.join("");
  }

  function renderLocalStack(d) {
    const ls = d.local_stack || {};
    const svcs = ls.services || [];
    const fk = ls.livekit_fork || {};
    const upN = ls.up_count ?? 0;
    $("#ovStackMeta").textContent = `${upN}/${ls.total_count ?? svcs.length} 服务在线 · 探测于 ${fmtClock(ls.collected_at)}`;

    const fkBadge = fk.exists
      ? `<span class="svc-pill ${fk.clean ? "up" : ""}" title="相邻 LiveKit Fork 仓库状态">
          <span class="dot ${fk.clean ? "dot-on" : "dot-amber"}"></span>
          <span><strong>${esc(fk.path || "livekit")}</strong></span>
          <span class="port">${esc(fk.ref || fk.branch)} · ${fk.clean ? "干净上游" : `${fk.dirty_count} 处改动`}</span>
        </span>`
      : `<span class="svc-pill"><span class="dot dot-idle"></span><span>livekit fork</span><span class="port">未检测到</span></span>`;

    // Compact summary when all loopback services are offline
    if (upN === 0) {
      $("#ovLocalStack").innerHTML = fkBadge +
        `<span class="chip chip-muted">本机 loopback 服务当前全部离线（:8080 / :7880 / :6379 / :8090 / MCP :8081–8083）</span>` +
        `<button type="button" class="link-btn" data-jump-tab="rca">查看明细 →</button>`;
    } else {
      $("#ovLocalStack").innerHTML = svcs.map((s) => `
        <span class="svc-pill ${s.up ? "up" : ""}" title="${esc(s.desc)} (${esc(s.detail)})">
          <span class="dot ${s.up ? "dot-on" : "dot-idle"}"></span>
          <span>${esc(s.name)}</span>
          <span class="port">:${s.port}</span>
        </span>`).join("") + fkBadge;
    }

    $("#stackDetailMeta").textContent = `${upN}/${ls.total_count ?? svcs.length} 在线`;
    $("#stackDetailTable").innerHTML = `<table><thead><tr><th>服务</th><th>端口</th><th>状态</th><th>用途</th><th>探测结果</th></tr></thead><tbody>` +
      svcs.map((s) => `<tr>
        <td><strong>${esc(s.name)}</strong></td>
        <td class="mono">127.0.0.1:${s.port}</td>
        <td><span class="chip ${s.up ? "chip-green" : "chip-muted"}">${s.up ? "在线" : "离线"}</span></td>
        <td class="muted">${esc(s.desc)}</td>
        <td class="mono muted">${esc(s.detail)}</td>
      </tr>`).join("") +
      `<tr>
        <td><strong>LiveKit Fork</strong></td>
        <td class="mono">${esc(fk.path || "../livekit")}</td>
        <td>${fk.exists ? `<span class="chip ${fk.clean ? "chip-green" : "chip-amber"}">${fk.clean ? "干净上游" : `脏 (${fk.dirty_count})`}</span>` : `<span class="chip chip-muted">未找到</span>`}</td>
        <td class="muted">mumbo-org/livekit 零补丁边界</td>
        <td class="mono muted">${fk.exists ? esc(`${fk.branch} @ ${fk.ref}`) : "—"}</td>
      </tr></tbody></table>`;
  }

  function compactAgentTreeCard(a) {
    const [dotCls, chipCls, label] = parentStatusMeta(a);
    const selfChip = a.is_self ? `<span class="chip chip-purple">当前看板</span>` : "";
    const led = a.station_ledger;
    const ledChip = led ? `<span class="chip chip-indigo chip-mono">在跑 ${led.active_count}/${led.max_riders} · 完单 ${led.merged_count}</span>` : "";
    const bn = a.bottleneck || {};
    const goalText = (a.goal && a.goal.title) || a.last_action || a.focus || a.summary || "";
    const aliveWorkers = (a.swarm ? a.swarm.workers : a.workers || []).filter((w) => !w.killed && w.name !== "monitor");
    const aliveSubs = (a.subagents || []).filter((s) => !s.killed);
    const children = [
      ...aliveWorkers.map((w) => ({ id: w.conversation_id, kind: "W", name: w.name, status: w.status, stage: w.stage, text: (w.stage && w.stage.detail) || w.last_action || w.task || "" })),
      ...aliveSubs.map((s) => ({ id: s.conversation_id, kind: "S", name: s.name, status: s.status, stage: s.stage, text: (s.stage && s.stage.detail) || s.last_action || s.focus || "" })),
    ];
    const shown = children.slice(0, 6);
    const extra = Math.max(0, children.length - shown.length);

    return `
      <div class="card card-compact ${a.is_running ? "card-running" : a.is_active ? "card-active" : ""} card-clickable" data-agent-id="${esc(a.id)}">
        <div class="card-title-row">
          <div class="card-title"><span class="dot ${dotCls}"></span><span>${esc(a.title)}</span></div>
          <div class="row gap-sm wrap">${selfChip}${ledChip}${bn.stage ? stagePillHtml(bn, { compact: true }) : `<span class="chip ${chipCls}">${esc(label)}</span>`}</div>
        </div>
        ${goalText ? `<div class="card-goal">${esc(goalText)}</div>` : ""}
        ${shown.length ? `<div class="compact-tree">
          ${shown.map((c) => {
            const [cDot] = childStatusMeta(c.status);
            return `<div class="compact-child-row" data-agent-id="${esc(c.id)}">
              <span class="dot ${cDot}"></span>
              <span class="chip chip-muted chip-mono">${c.kind}</span>
              <span class="compact-child-name">${esc(c.name)}</span>
              ${c.stage && c.stage.stage !== "waiting" ? stagePillHtml(c.stage, { compact: true }) : ""}
              <span class="compact-child-text" title="${esc(c.text)}">${esc(c.text || "—")}</span>
            </div>`;
          }).join("")}
          ${extra > 0 ? `<div class="muted">… 还有 ${extra} 个存活子实例</div>` : ""}
        </div>` : ""}
      </div>`;
  }

  function renderOverview(d) {
    const active = (d.agents || []).filter((a) => a.is_active && !a.is_self);
    const selfAg = (d.agents || []).filter((a) => a.is_self);
    const showAg = [...active, ...selfAg].slice(0, 8);
    $("#ovRunningAgents").innerHTML = showAg.length
      ? showAg.map((a) => compactAgentTreeCard(a)).join("")
      : `<div class="muted">当前无活跃 Mumbo Agent 或 Swarm。</div>`;

    const ms = (d.milestones || []).slice(0, 6);
    const eps = (d.epics || []).slice(0, 4);
    $("#ovMilestones").innerHTML = ms.map((m) => `
      <div class="card card-compact">
        <div class="card-title-row">
          <div style="font-weight:600">${esc(m.title)}</div>
          <span class="mod-pct">${m.total_issues ? `${m.closed_issues}/${m.total_issues} (${m.percent}%)` : `${m.percent}%`}</span>
        </div>
        <div class="progress-track"><div class="prog-done" style="width:${m.percent}%"></div></div>
      </div>`).join("") + eps.map((e) => epicCardHtml(e, false)).join("");

    const mods = d.modules || [];
    $("#ovModules").innerHTML = mods.map((m) => `
      <div class="mod-card" data-jump-area="${esc(m.label)}">
        <div class="mod-head">
          <span class="mod-name">${esc(m.key)}</span>
          <span class="mod-pct">${m.percent}%</span>
        </div>
        <div class="progress-track"><div class="prog-done" style="width:${m.percent}%"></div></div>
        <div class="mod-stats">
          <span>${m.closed}/${m.total}</span>
          ${m.in_progress ? `<span style="color:var(--amber)">跑 ${m.in_progress}</span>` : ""}
          ${m.open_prs ? `<span style="color:var(--cyan)">PR ${m.open_prs}</span>` : ""}
        </div>
      </div>`).join("");

    const myPrs = (d.mine && d.mine.open_prs) || [];
    if (myPrs.length > 0) {
      $("#ovPrTitle").textContent = `我方 Open PR 流水线（${myPrs.length}）`;
      $("#ovMyPrs").innerHTML = myPrs.slice(0, 8).map((pr) => `
        <div class="card card-compact">
          <div class="card-title-row">
            <div style="font-weight:550"><a href="${esc(pr.url)}" target="_blank" rel="noreferrer">#${pr.number}</a> ${esc(pr.title)}</div>
            ${ciBadge(pr.ci)}
          </div>
          <div class="chip-row">${autoMergeBadge(pr)}${mergeStateBadge(pr.merge_state)}<span class="chip chip-muted chip-mono">${esc(pr.head_branch)}</span></div>
        </div>`).join("");
    } else {
      const recentMerged = (d.merged_prs || []).slice(0, 8);
      $("#ovPrTitle").innerHTML = `交付动态 <span class="chip chip-green" style="margin-left:6px">无积压 Open PR · 最新合入</span>`;
      $("#ovMyPrs").innerHTML = recentMerged.length
        ? recentMerged.map((p) => `
            <div class="card card-compact">
              <div class="card-title-row">
                <div style="font-weight:550"><a href="${esc(p.url)}" target="_blank" rel="noreferrer">#${p.number}</a> ${esc(p.title)}</div>
                <span class="chip ${p.is_mine ? "chip-cyan" : "chip-indigo"}">${esc(p.author)}</span>
              </div>
              <div class="muted mono">${esc(relTime(p.merged_at))} · ${esc(p.head_branch)}</div>
            </div>`).join("")
        : `<div class="muted">暂无合入记录。</div>`;
    }
  }

  function renderRcaTab(d) {
    const rca = d.root_causes || {};
    const sq = rca.system_queue || {};
    const ghs = rca.gh_runs_summary || {};
    const bProcs = sq.build_procs || [];
    const byTc = sq.by_toolchain || {};

    const ratio = Number(sq.load_ratio || 0);
    $("#hcCpu").closest(".health-card").className = `health-card ${ratio >= 4 ? "crit" : ratio >= 2 ? "warn" : ""}`;
    $("#hcCpu").textContent = `${sq.load_1m ?? 0} / ${sq.cpu_cores ?? 0}`;
    $("#hcCpuSub").textContent = `负载比 ${ratio.toFixed(1)}x · 5m=${sq.load_5m ?? 0} · 15m=${sq.load_15m ?? 0}`;

    $("#hcQueue").closest(".health-card").className = `health-card ${bProcs.length >= 8 ? "crit" : bProcs.length >= 5 ? "warn" : ""}`;
    $("#hcQueue").textContent = `${bProcs.length} 进程`;
    $("#hcQueueSub").textContent = Object.keys(byTc).length
      ? Object.entries(byTc).map(([k, v]) => `${k}:${v}`).join(" · ") + (sq.rustc_count ? ` · rustc:${sq.rustc_count}` : "")
      : "当前无活跃多工具链构建";

    $("#hcGh").closest(".health-card").className = `health-card ${(ghs.queued || 0) >= 3 ? "crit" : (ghs.queued || 0) >= 1 ? "warn" : ""}`;
    $("#hcGh").textContent = `排队 ${ghs.queued ?? 0} · 运行 ${ghs.in_progress ?? 0}`;
    $("#hcGhSub").textContent = `近期采集 ${ghs.total ?? 0} 个 Workflow Run`;

    const freeGb = Number(sq.disk_free_gb || 0);
    $("#hcDisk").closest(".health-card").className = `health-card ${freeGb > 0 && freeGb < 15 ? "crit" : freeGb > 0 && freeGb < 30 ? "warn" : ""}`;
    $("#hcDisk").textContent = `${freeGb.toFixed(1)} GB`;
    $("#hcDiskSub").textContent = `已用 ${sq.disk_used_pct ?? 0}% / 总计 ${sq.disk_total_gb ?? 0} GB`;

    let list = rca.items || [];
    const sevC = rca.counts_by_severity || {};
    $("#rcaSummaryMeta").textContent = `共 ${list.length} 条（严重 ${sevC.critical || 0} / 高优 ${sevC.high || 0} / 关注 ${sevC.medium || 0}）`;

    if (state.rcaFilter === "crit_high") list = list.filter((it) => it.severity === "critical" || it.severity === "high");
    else if (state.rcaFilter === "ci_gov") list = list.filter((it) => ["pr_governance_failed", "ci_failed", "pr_conflict_dirty", "pr_ready_no_automerge", "ci_queue", "release_workflow_failed", "preview_release_stale"].includes(it.category));
    else if (state.rcaFilter === "stall_clean") list = list.filter((it) => ["stalled_self_issue", "orphan_worktree", "needs_spec_backlog"].includes(it.category));
    else if (state.rcaFilter === "build") list = list.filter((it) => ["cpu_build_storm", "cargo_file_lock", "build_test_error", "hung_test", "disk_low"].includes(it.category));
    else if (state.rcaFilter === "swarm_ai") list = list.filter((it) => ["swarm_stall", "ai_thinking_slow"].includes(it.category));

    $("#rcaList").innerHTML = list.length
      ? list.map((it) => {
          const chain = (it.chain || []).map((step, i, arr) =>
            `<span class="rca-chain-step ${i === arr.length - 1 ? "root" : ""}">${esc(step)}</span>` +
            (i < arr.length - 1 ? `<span class="rca-chain-arrow">→</span>` : "")
          ).join("");
          const aff = (it.affected_agents || []).map((ag) =>
            `<button type="button" class="chip chip-cyan chip-mono" style="cursor:pointer" data-drawer-id="${esc(ag.id)}">${esc(ag.short_id)} · ${esc(ag.title.slice(0, 18))}</button>`
          ).join("");
          return `
            <div class="rca-card ${esc(it.severity)}">
              <div class="rca-head">
                <div class="rca-title">
                  <span class="chip ${SEV_CHIP[it.severity] || "chip-muted"}">${esc(SEV_LABEL[it.severity] || it.severity)}</span>
                  <span class="chip chip-muted">${esc(RCA_CAT_LABEL[it.category] || it.category)}</span>
                  <span>${esc(it.title)}</span>
                </div>
                ${it.elapsed_sec ? `<span class="chip chip-muted mono">${esc(fmtDuration(it.elapsed_sec))}</span>` : ""}
              </div>
              <div class="card-goal">${esc(it.summary)}</div>
              ${chain ? `<div class="rca-chain">${chain}</div>` : ""}
              ${it.evidence ? `<div class="rca-evidence">${esc(it.evidence)}</div>` : ""}
              ${aff ? `<div class="chip-row">${aff}</div>` : ""}
              ${(it.actions || []).length ? `<div class="rca-actions">${actionButtonsHtml(it.actions)}</div>` : ""}
            </div>`;
        }).join("")
      : `<div class="panel muted">当前筛选条件下无阻塞根因。</div>`;

    $("#queuePanelMeta").textContent = `采集时间 ${fmtClock(sq.collected_at)}`;
    $("#queueBuildTable").innerHTML = bProcs.length
      ? `<table><thead><tr><th>工具链</th><th>子命令</th><th>耗时</th><th>CPU</th><th>Worktree</th><th>命令</th></tr></thead><tbody>` +
        bProcs.map((p) => `<tr>
          <td><span class="chip chip-indigo mono">${esc(p.toolchain)}</span></td>
          <td class="mono">${esc(p.subcmd)}</td>
          <td class="mono">${esc(fmtDuration(p.elapsed_sec))}</td>
          <td class="mono">${p.pcpu}%</td>
          <td class="mono">${esc(p.worktree_hint || "—")}</td>
          <td class="mono muted" style="word-break:break-all">${esc(p.cmd)}</td>
        </tr>`).join("") + `</tbody></table>`
      : `<div class="muted">当前无活跃构建 / 测试 / QA / 发版进程。</div>`;

    const runs = ghs.runs || [];
    $("#queueGhTable").innerHTML = runs.length
      ? `<table><thead><tr><th>状态</th><th>Workflow</th><th>分支</th><th>更新</th></tr></thead><tbody>` +
        runs.slice(0, 12).map((r) => {
          const cls = r.status === "queued" ? "chip-amber" : r.status === "in_progress" ? "chip-cyan" : (r.conclusion === "failure" ? "chip-red" : "chip-green");
          const lbl = r.status === "completed" ? (r.conclusion || "done") : r.status;
          return `<tr>
            <td><span class="chip ${cls}">${esc(lbl)}</span></td>
            <td><a href="${esc(r.url)}" target="_blank" rel="noreferrer">${esc(r.workflowName || "run")}</a></td>
            <td class="mono">${esc(r.headBranch || "")}</td>
            <td class="muted">${esc(relTime(r.updatedAt || r.createdAt))}</td>
          </tr>`;
        }).join("") + `</tbody></table>`
      : `<div class="muted">暂无 GitHub Actions Run 数据。</div>`;
  }

  function renderChildRows(children, isSub = false) {
    return children.map((c) => {
      const [dotCls, chipCls, lbl] = childStatusMeta(c.status);
      const st = c.stage || {};
      const primary = st.detail || c.last_action || c.focus || c.task || "—";
      const logBtn = (!c.killed && st.task_id && st.task_owner_id)
        ? ` <button type="button" class="act-btn act-btn-xs danger" data-task-log-owner="${esc(st.task_owner_id)}" data-task-log-id="${esc(st.task_id)}" data-task-log-title="${esc(c.name)}">日志</button>` : "";
      return `
        <tr class="child-row ${c.killed ? "killed" : ""}" data-agent-id="${esc(c.conversation_id)}">
          <td><span class="chip ${chipCls}"><span class="dot ${dotCls}" style="width:6px;height:6px"></span> ${esc(lbl)}</span></td>
          <td><div class="mono" style="font-weight:600">${esc(c.name)}</div><div class="muted mono">${esc(isSub ? (c.type_name || "") : (c.model_short || c.role || ""))}</div></td>
          <td>${c.killed ? `<span class="muted">—</span>` : `${stagePillHtml(st)}${logBtn}`}</td>
          <td><div class="child-action" title="${esc(primary)}">${esc(primary)}</div></td>
          <td class="mono">${c.branch ? `<span class="chip chip-cyan chip-mono">${esc(c.branch)}</span>` : `<span class="muted">—</span>`}${c.dirty_count ? ` <span class="chip chip-amber">+${c.dirty_count}</span>` : ""}</td>
          <td class="muted mono" style="text-align:right">${c.step_count ? `s${c.step_count}` : "—"} · ${esc(relTime(c.update_time))}</td>
        </tr>`;
    }).join("");
  }

  function renderAgents(d) {
    const q = state.agentSearch.trim().toLowerCase();
    let list = d.agents || [];
    if (state.agentFilter === "active") list = list.filter((a) => a.is_active);
    else if (state.agentFilter === "running") list = list.filter((a) => a.is_running);
    else if (state.agentFilter === "swarm") list = list.filter((a) => a.is_swarm);
    else if (state.agentFilter === "with_children") list = list.filter((a) => a.is_swarm || (a.subagents || []).length > 0);
    else if (state.agentFilter === "recent") list = list.filter((a) => a.recent_24h || a.is_active);
    if (state.agentStageFilter) list = list.filter((a) => (a.bottleneck && a.bottleneck.stage) === state.agentStageFilter);
    if (q) {
      list = list.filter((a) => {
        const ws = a.swarm ? a.swarm.workers : (a.workers || []);
        const hay = [a.title, a.swarm_title, a.summary, a.short_id, a.last_action, ...ws.map((w) => `${w.name} ${w.branch} ${w.task}`), ...(a.subagents || []).map((s) => `${s.name} ${s.branch}`), ...(a.worktrees || []).map((w) => w.branch), ...(a.issues || []).map((n) => `#${n}`)].join(" ").toLowerCase();
        return hay.includes(q);
      });
    }

    $("#agentsGrid").innerHTML = list.length
      ? list.map((a) => {
          const [dotCls, chipCls, label] = parentStatusMeta(a);
          const bn = a.bottleneck || {};
          const rc = a.root_cause;
          const sw = a.swarm;
          const led = a.station_ledger;
          const ledChip = led ? `<span class="chip chip-indigo chip-mono">众包台账: ${led.active_count}/${led.max_riders} · 已合 ${led.merged_count}${led.paused ? " (暂停)" : ""}</span>` : "";
          const subs = a.subagents || [];
          const aliveW = sw ? (sw.workers || []).filter((w) => !w.killed) : [];
          const killedW = sw ? (sw.workers || []).filter((w) => w.killed) : [];
          const aliveS = subs.filter((s) => !s.killed);
          const killedS = subs.filter((s) => s.killed);
          const rcaStrip = rc
            ? `<div class="tree-rca-strip ${esc(rc.severity)}"><div style="flex:1"><span class="chip ${SEV_CHIP[rc.severity] || "chip-muted"}">根因 · ${esc(RCA_CAT_LABEL[rc.category] || rc.category)}</span> ${esc((rc.chain || []).join(" → ") || rc.title)}</div><div class="row gap-sm wrap">${actionButtonsHtml(rc.actions, true)}</div></div>` : "";
          const swarmHtml = sw
            ? `<div class="tree-section"><div class="tree-section-head"><div class="tree-section-title"><span class="chip chip-amber">SWARM</span><span>${esc(sw.title || "协作蜂群")}</span>${sw.board_seq ? `<span class="chip chip-muted chip-mono">#${sw.board_seq}</span>` : ""}</div><div class="row gap-sm"><span class="chip chip-green">运行 ${sw.running_count}</span><span class="chip chip-cyan">待命 ${sw.waiting_count}</span><span class="chip chip-muted">结束 ${sw.killed_count}</span></div></div>${aliveW.length ? `<div class="table-wrap"><table><thead><tr><th>状态</th><th>Worker</th><th>卡点 & 耗时</th><th>最新动作</th><th>分支</th><th style="text-align:right">更新</th></tr></thead><tbody>${renderChildRows(aliveW, false)}</tbody></table></div>` : `<div class="muted">无存活 Worker。</div>`}${killedW.length && state.showKilledChildren ? `<div class="muted mt-sm">已结束 Worker (${killedW.length})</div><div class="table-wrap"><table><tbody>${renderChildRows(killedW, false)}</tbody></table></div>` : ""}${sw.latest_substantive ? `<div class="card-activity"><strong>Board #${sw.latest_substantive.seq} · ${esc(sw.latest_substantive.agent)}</strong>: ${esc(sw.latest_substantive.text)}</div>` : ""}</div>` : "";
          const subsHtml = subs.length
            ? `<div class="tree-section"><div class="tree-section-head"><div class="tree-section-title"><span class="chip chip-indigo">SUBAGENTS</span><span>子 Agent</span></div><span class="chip chip-muted">存活 ${aliveS.length}/${subs.length}</span></div>${aliveS.length ? `<div class="table-wrap"><table><tbody>${renderChildRows(aliveS, true)}</tbody></table></div>` : `<div class="muted">无存活子 Agent。</div>`}${killedS.length && state.showKilledChildren ? `<div class="table-wrap mt-sm"><table><tbody>${renderChildRows(killedS, true)}</tbody></table></div>` : ""}</div>` : "";
          return `
            <div class="tree-card ${esc(a.activity_state || "")}">
              <div class="tree-parent-head">
                <div style="flex:1;min-width:260px">
                  <div class="tree-parent-title">
                    <span class="dot ${dotCls}"></span>
                    <span>${esc(a.title)}</span>
                    ${a.is_self ? `<span class="chip chip-purple">当前看板</span>` : ""}
                    <span class="chip ${chipCls}">${esc(label)}</span>
                    ${ledChip}
                    ${bn.stage ? stagePillHtml(bn) : ""}
                    <span class="chip chip-muted chip-mono">${esc(a.short_id)}</span>
                  </div>
                  <div class="card-goal">${esc(bn.detail || a.last_action || a.focus || a.summary || "")}</div>
                  ${bn.total_active_sec ? breakdownBarHtml(bn.stats, bn.total_active_sec) : ""}
                  <div class="chip-row">
                    <span class="chip chip-muted">更新 ${esc(relTime(a.last_activity_iso))}</span>
                    ${(a.issue_details || []).slice(0, 8).map((it) => `<a class="chip ${it.state === "OPEN" ? "chip-amber" : "chip-cyan"} chip-mono" href="${esc(it.url)}" target="_blank" rel="noreferrer">#${it.number}</a>`).join("")}
                    ${(a.worktrees || []).slice(0, 4).map((w) => `<span class="chip chip-muted chip-mono">wt:${esc(w.branch)}${w.dirty_count ? ` (+${w.dirty_count})` : ""}</span>`).join("")}
                  </div>
                </div>
                <button class="btn btn-secondary" type="button" data-agent-id="${esc(a.id)}">查看详情</button>
              </div>
              ${rcaStrip}${swarmHtml}${subsHtml}
            </div>`;
        }).join("")
      : `<div class="panel muted">当前筛选条件下没有匹配的 Mumbo Agent 会话。</div>`;

    const orphans = d.orphan_worktrees || [];
    const ow = $("#orphanWtPanel");
    if (orphans.length) {
      ow.classList.remove("hidden");
      $("#orphanWtCount").textContent = orphans.length;
      $("#orphanWtList").innerHTML = `<table><thead><tr><th>Worktree</th><th>分支</th><th>原因</th><th>脏文件</th><th>清理命令</th></tr></thead><tbody>` +
        orphans.map((o) => `<tr>
          <td class="mono">${esc(o.name)}</td>
          <td class="mono">${esc(o.branch)}</td>
          <td>${esc(o.reason)}</td>
          <td class="mono">${o.dirty_count || 0}</td>
          <td><button type="button" class="act-btn act-btn-xs" data-copy-cmd="${esc(o.cleanup_cmd)}">📋 复制 cleanup</button></td>
        </tr>`).join("") + `</tbody></table>`;
    } else {
      ow.classList.add("hidden");
    }

    const wts = d.mumbo_worktrees || [];
    const aw = $("#allWtWrap");
    if (wts.length) {
      aw.classList.remove("hidden");
      $("#allWtCount").textContent = wts.length;
      $("#allWtList").innerHTML = `<table><thead><tr><th>名称</th><th>分支</th><th>关联 Issue</th><th>脏文件</th><th>最近提交</th></tr></thead><tbody>` +
        wts.map((w) => `<tr>
          <td class="mono">${esc(w.name)}</td>
          <td class="mono">${esc(w.branch)}</td>
          <td class="mono">${(w.issues || []).map((n) => `#${n}`).join(" ") || "—"}</td>
          <td class="mono">${w.dirty_count || 0}</td>
          <td class="muted"><span class="mono">${esc(w.last_commit_sha)}</span> ${esc(w.last_commit_subject)}</td>
        </tr>`).join("") + `</tbody></table>`;
    } else {
      aw.classList.add("hidden");
    }
  }

  function epicCardHtml(e, expanded = false) {
    const t = Math.max(e.total, 1);
    const agBadges = (e.local_agents || []).map((ag) => `<span class="chip ${ag.is_running ? "chip-green" : "chip-muted"}">${ag.is_running ? "● " : ""}${esc(ag.short_id)}</span>`).join("");
    const stChip = e.state === "CLOSED" ? `<span class="chip chip-green">已完成</span>` : `<span class="chip chip-amber">进行中</span>`;
    return `
      <details class="epic-card" ${expanded ? "open" : ""}>
        <summary class="epic-summary">
          <div class="epic-head">
            <div class="epic-title">${stChip} <a href="${esc(e.url)}" target="_blank" rel="noreferrer" onclick="event.stopPropagation()">#${e.number}</a> ${esc(e.title)}</div>
            <div class="row gap-sm wrap">${agBadges}<span class="epic-pct">${e.total ? `${e.done}/${e.total} (${e.percent}%)` : `${e.percent}%`}</span></div>
          </div>
          ${e.total ? `<div class="progress-track">
            <div class="prog-done" style="width:${((e.done / t) * 100).toFixed(1)}%"></div>
            <div class="prog-me" style="width:${((e.in_progress_me / t) * 100).toFixed(1)}%"></div>
            <div class="prog-other" style="width:${((e.in_progress_other / t) * 100).toFixed(1)}%"></div>
            <div class="prog-blocked" style="width:${((e.blocked / t) * 100).toFixed(1)}%"></div>
          </div>` : ""}
        </summary>
        <div class="epic-items">
          ${(e.items || []).map((it) => `<div class="epic-item">${statusBadge(it.status)}<div style="flex:1">${it.issue ? `<a class="mono" href="${esc(it.url)}" target="_blank" rel="noreferrer">#${it.issue}</a> ` : ""}<span>${esc(it.text)}</span>${it.owners && it.owners.length ? ` <span class="chip chip-muted">${esc(it.owners.join(","))}</span>` : ""}</div></div>`).join("") || `<span class="muted">暂无可解析子单。</span>`}
        </div>
      </details>`;
  }

  function renderProjects(d) {
    // 1. Rolling Preview & Release panel
    const rel = d.release_status || {};
    const pv = rel.preview || {};
    const rq = d.repo_quality || {};
    const git = rq.git || {};
    if (pv.exists) {
      const behind = git.commits_since_preview;
      $("#releasePanelMeta").textContent = `${pv.tag} · ${pv.asset_count} 个资产 · ${behind != null ? `落后 main ${behind} 提交` : ""} · 更新于 ${relTime(pv.latest_asset_at || pv.published_at)}`;
      $("#releaseAssetsTable").innerHTML = (pv.assets || []).length
        ? `<table><thead><tr><th>资产</th><th>平台</th><th>大小</th><th>更新时间</th></tr></thead><tbody>` +
          pv.assets.map((a) => `<tr>
            <td class="mono"><a href="${esc(a.url)}" target="_blank" rel="noreferrer">${esc(a.name)}</a></td>
            <td><span class="chip chip-cyan">${esc(a.platform)}</span></td>
            <td class="mono">${a.size_mb} MB</td>
            <td class="muted">${relTime(a.updated_at)}</td>
          </tr>`).join("") + `</tbody></table>`
        : `<div class="muted">暂无资产。</div>`;
    } else {
      $("#releasePanelMeta").textContent = "未检测到 preview Release";
      $("#releaseAssetsTable").innerHTML = `<div class="muted">暂无 Rolling Preview 产物。</div>`;
    }

    const rRuns = rel.release_runs || [];
    $("#releaseRunsTable").innerHTML = rRuns.length
      ? `<table><thead><tr><th>状态</th><th>Workflow</th><th>触发</th><th>更新</th></tr></thead><tbody>` +
        rRuns.map((r) => {
          const isRun = r.status === "in_progress" || r.status === "queued";
          const cls = isRun ? "chip-amber" : (r.conclusion === "failure" ? "chip-red" : "chip-green");
          const lbl = isRun ? r.status : (r.conclusion || r.status);
          return `<tr>
            <td><span class="chip ${cls}">${esc(lbl)}</span></td>
            <td><a href="${esc(r.url)}" target="_blank" rel="noreferrer">${esc(r.workflow)}</a></td>
            <td class="muted mono">${esc(r.event || "-")}</td>
            <td class="muted">${relTime(r.updated_at || r.created_at)}</td>
          </tr>`;
        }).join("") + `</tbody></table>`
      : `<div class="muted">暂无近期发版 Run。</div>`;

    // 2. 24h velocity charts
    const vel = d.velocity_24h || {};
    $("#velocityMeta").textContent = `24h 合入 ${vel.total ?? 0} PR · 24h 提交 ${git.commits_24h ?? 0} · 7d 提交 ${git.commits_7d ?? 0}`;
    renderBarChart($("#velByAuthor"), vel.by_author, "var(--cyan)", 8);
    renderBarChart($("#velByScope"), vel.by_scope, "var(--indigo)", 10);
    const hrs = vel.by_hour || [];
    const maxH = Math.max(...hrs.map((b) => b.count), 1);
    $("#velByHour").innerHTML = hrs.length
      ? hrs.map((b) => {
          const pct = Math.max(4, Math.round((b.count / maxH) * 100));
          const lbl = localHourLabel(b.iso) || b.label.slice(0, 2) + "h";
          return `<div class="spark-col" title="${esc(lbl)}: ${b.count} PR"><span class="spark-val">${b.count || ""}</span><div class="spark-bar" style="height:${b.count ? pct : 3}%;opacity:${b.count ? 1 : 0.25}"></div><span class="spark-lbl">${esc(lbl)}</span></div>`;
        }).join("")
      : `<div class="muted">暂无小时分布</div>`;

    // 3. 10-Module Matrix
    const mods = d.modules || [];
    $("#modulesMatrix").innerHTML = mods.map((m) => `
      <div class="mod-card" data-jump-area="${esc(m.label)}">
        <div class="mod-head">
          <span class="mod-name"><code>${esc(m.label)}</code> · ${esc(m.name)}</span>
          <span class="mod-pct">${m.percent}%</span>
        </div>
        <div class="mod-stack">${esc(m.stack)}</div>
        <div class="progress-track"><div class="prog-done" style="width:${m.percent}%"></div></div>
        <div class="mod-stats">
          <span class="chip chip-muted">已关 ${m.closed}/${m.total}</span>
          ${m.in_progress ? `<span class="chip chip-amber">进行中 ${m.in_progress}</span>` : ""}
          ${m.claimable ? `<span class="chip chip-green">可认领 ${m.claimable}</span>` : ""}
          ${m.waiting_dep ? `<span class="chip chip-indigo">等依赖 ${m.waiting_dep}</span>` : ""}
          ${m.needs_spec ? `<span class="chip chip-amber">待补 ${m.needs_spec}</span>` : ""}
          ${m.open_prs ? `<span class="chip chip-cyan">PR ${m.open_prs}</span>` : ""}
        </div>
      </div>`).join("");

    // 4. Milestones
    const ms = d.milestones || [];
    $("#milestonesList").innerHTML = ms.length
      ? ms.map((m) => `
          <details class="epic-card">
            <summary class="epic-summary">
              <div class="epic-head">
                <div class="epic-title">${m.url ? `<a href="${esc(m.url)}" target="_blank" rel="noreferrer" onclick="event.stopPropagation()">${esc(m.title)}</a>` : esc(m.title)} <span class="chip chip-muted">${esc(m.state)}</span></div>
                <span class="epic-pct">${m.total_issues ? `${m.closed_issues}/${m.total_issues} (${m.percent}%)` : `ROADMAP ${m.percent}%`}</span>
              </div>
              <div class="progress-track"><div class="prog-done" style="width:${m.percent}%"></div></div>
              ${m.acceptance ? `<div class="muted mt-sm"><strong>验收：</strong>${esc(m.acceptance)}</div>` : ""}
            </summary>
            <div class="epic-items">
              ${(m.issues || []).map((i) => `<div class="epic-item">${statusBadge(i.state === "CLOSED" ? "done" : (i.backlog_bucket || "open"))}<a class="mono" href="${esc(i.url)}" target="_blank" rel="noreferrer">#${i.number}</a><span>${esc(i.title)}</span>${i.priority ? `<span class="chip chip-muted">${esc(i.priority)}</span>` : ""}</div>`).join("")}
              ${!m.issues.length && (m.roadmap_items || []).length ? m.roadmap_items.map((r) => `<div class="epic-item">${statusBadge(r.checked ? "done" : "todo")}<span>${esc(r.text)}</span></div>`).join("") : ""}
            </div>
          </details>`).join("")
      : `<div class="muted">暂无里程碑数据。</div>`;

    // 5. Tracking Epics (open + closed)
    let eps = d.epics || [];
    if (state.epicFilter !== "all") eps = eps.filter((e) => e.state === state.epicFilter);
    $("#epicsList").innerHTML = eps.length
      ? eps.map((e, idx) => epicCardHtml(e, idx === 0)).join("")
      : `<div class="muted">当前筛选下暂无 Tracking Epic。</div>`;

    // 6. UI Reference Kits & QA Suites
    const uiRef = rq.ui_reference || {};
    const kits = uiRef.kits || [];
    $("#uiRefMeta").textContent = `${uiRef.kit_count ?? 0} 套 · ${uiRef.total_screenshots ?? 0} 张截图`;
    $("#uiRefTable").innerHTML = kits.length
      ? `<table><thead><tr><th>Kit</th><th>规范</th><th>截图 (Light/Dark)</th><th>更新</th></tr></thead><tbody>` +
        kits.map((k) => `<tr>
          <td class="mono"><strong>${esc(k.slug)}</strong>${k.has_readme ? "" : ` <span class="chip chip-amber">无 README</span>`}</td>
          <td class="mono">${k.spec_docs} md</td>
          <td class="mono">${k.screenshots_total} <span class="muted">(${k.screenshots_light}L/${k.screenshots_dark}D)</span></td>
          <td class="muted">${relTime(k.updated_at)}</td>
        </tr>`).join("") + `</tbody></table>`
      : `<div class="muted">未检测到 docs/ui-reference/ 归档。</div>`;

    const suites = rq.qa_suites || [];
    $("#qaSuitesList").innerHTML = suites.map((s) => `
      <div class="qa-card">
        <div>
          <div style="font-weight:600;font-size:12.5px">${s.present ? "🟢" : "⚪"} ${esc(s.name)}</div>
          <div class="muted">${esc(s.desc)} · <code>${esc(s.file)}</code></div>
        </div>
        <button type="button" class="act-btn act-btn-xs primary" data-copy-cmd="${esc(s.cmd)}">📋 复制</button>
      </div>`).join("");

    // 7. My Open PRs & Issues
    const myPrs = (d.mine && d.mine.open_prs) || [];
    const ciSum = (d.mine && d.mine.ci_summary) || {};
    $("#myPrsSummary").textContent = `共 ${myPrs.length} 个（✅ ${ciSum.success || 0} / ❌ ${ciSum.failure || 0} / ⏳ ${ciSum.pending || 0} · AM ${ciSum.auto_merge || 0}）`;
    $("#myPrsTable").innerHTML = myPrs.length
      ? `<table><thead><tr><th>PR</th><th>CI Gate & 策略</th><th>更新</th></tr></thead><tbody>` +
        myPrs.map((pr) => `<tr>
          <td><div><a class="mono" href="${esc(pr.url)}" target="_blank" rel="noreferrer">#${pr.number}</a> ${esc(pr.title)}</div><div class="muted mono">${esc(pr.head_branch)}</div></td>
          <td><div class="chip-row" style="margin-top:0">${ciBadge(pr.ci)}${autoMergeBadge(pr)}${mergeStateBadge(pr.merge_state)}</div>${(pr.ci && pr.ci.failed_checks && pr.ci.failed_checks.length) ? `<div class="muted" style="color:var(--red)">失败: ${esc(pr.ci.failed_checks.join(", "))}</div>` : ""}</td>
          <td class="muted">${relTime(pr.updated_at)}</td>
        </tr>`).join("") + `</tbody></table>`
      : `<div class="muted">暂无 Open PR。</div>`;

    const myIssues = (d.mine && d.mine.issues) || [];
    const me = (d.meta && d.meta.me) || "HOTXIANG";
    $("#myIssuesSummary").textContent = `共 ${myIssues.length} 单`;
    $("#myIssuesTable").innerHTML = myIssues.length
      ? `<table><thead><tr><th>Issue</th><th>自检 / 关联</th><th>操作</th></tr></thead><tbody>` +
        myIssues.map((i) => {
          const isStalled = i.stall_verdict === "STALLED";
          const cmd = `scripts/agent-flow.sh inspect ${i.number} --owner ${me}`;
          return `<tr>
            <td><a class="mono" href="${esc(i.url)}" target="_blank" rel="noreferrer">#${i.number}</a> ${esc(i.title)}</td>
            <td><div class="chip-row" style="margin-top:0"><span class="chip ${isStalled ? "chip-red" : "chip-green"}" title="${esc((i.stall_reasons || []).join("; "))}">${isStalled ? "STALLED" : "ACTIVE"}</span>${(i.linked_prs || []).map((p) => `<a class="chip chip-cyan" href="${esc(p.url)}" target="_blank" rel="noreferrer">PR #${p.number}</a>`).join("")}${(i.local_agents || []).map((a) => `<span class="chip ${a.is_running ? "chip-green" : "chip-muted"}">${esc(a.short_id)}</span>`).join("")}</div></td>
            <td><button type="button" class="act-btn act-btn-xs" data-copy-cmd="${esc(cmd)}">inspect</button></td>
          </tr>`;
        }).join("") + `</tbody></table>`
      : `<div class="muted">暂无已认领 Issue。</div>`;

    // 8. Recent merged PRs
    let merged = d.merged_prs || [];
    if (state.mergedFilter === "24h") merged = merged.filter((p) => p.merged_24h);
    else if (state.mergedFilter === "mine") merged = merged.filter((p) => p.is_mine);
    else if (state.mergedFilter === "others") merged = merged.filter((p) => !p.is_mine);
    $("#mergedList").innerHTML = merged.length
      ? `<table><thead><tr><th>PR</th><th>作者</th><th>合入时间</th></tr></thead><tbody>` +
        merged.slice(0, 60).map((p) => `<tr>
          <td><a class="mono" href="${esc(p.url)}" target="_blank" rel="noreferrer">#${p.number}</a> ${esc(p.title)}</td>
          <td><span class="chip ${p.is_mine ? "chip-cyan" : "chip-indigo"}">${esc(p.author)}</span></td>
          <td class="muted">${relTime(p.merged_at)}</td>
        </tr>`).join("") + `</tbody></table>`
      : `<div class="muted">暂无合入记录。</div>`;
  }

  function renderBarChart(el, obj, colorVar, limit = 10) {
    const entries = Object.entries(obj || {}).slice(0, limit);
    if (!entries.length) { el.innerHTML = `<div class="muted">暂无数据</div>`; return; }
    const maxV = Math.max(...entries.map(([, v]) => v), 1);
    el.innerHTML = entries.map(([k, v]) => `
      <div class="bar-row">
        <div class="bar-label" title="${esc(k)}">${esc(k)}</div>
        <div class="bar-bg"><div class="bar-fill" style="width:${((v / maxV) * 100).toFixed(1)}%;background:${colorVar}"></div></div>
        <div class="bar-val">${v}</div>
      </div>`).join("");
  }

  function syncSelect(sel, placeholder, values, current) {
    sel.innerHTML = [`<option value="">${esc(placeholder)}</option>`]
      .concat(values.map((v) => `<option value="${esc(v)}" ${v === current ? "selected" : ""}>${esc(v)}</option>`)).join("");
  }

  function renderRemaining(d) {
    const rem = d.remaining || {};
    const me = (d.meta && d.meta.me) || "HOTXIANG";
    renderBarChart($("#chartPriority"), rem.by_priority, "var(--cyan)", 6);
    renderBarChart($("#chartArea"), rem.by_area, "var(--indigo)", 10);

    syncSelect($("#remArea"), "全部模块", Object.keys(rem.by_area || {}), state.remArea);
    syncSelect($("#remType"), "全部类型", Object.keys(rem.by_type || {}), state.remType);
    syncSelect($("#remMs"), "全部里程碑", Object.keys(rem.by_milestone || {}), state.remMs);

    const q = state.remSearch.trim().toLowerCase();
    let list = rem.issues || [];
    if (state.remBucket !== "all") list = list.filter((i) => i.backlog_bucket === state.remBucket);
    if (state.remPrio === "__none__") list = list.filter((i) => !i.priority);
    else if (state.remPrio) list = list.filter((i) => i.priority === state.remPrio);
    if (state.remArea) list = list.filter((i) => (i.areas || []).includes(state.remArea) || (state.remArea === "未标注模块" && !(i.areas || []).length));
    if (state.remType) list = list.filter((i) => (i.types || []).includes(state.remType));
    if (state.remMs) list = list.filter((i) => (i.milestone ? i.milestone.split(":", 1)[0].trim() : "未排里程碑") === state.remMs);
    if (q) list = list.filter((i) => (`#${i.number} ${i.title} ${(i.open_blockers || []).map((b) => `#${b}`).join(" ")}`).toLowerCase().includes(q));

    $("#remCountInfo").textContent = `显示 ${list.length} / 总未认领 ${rem.total || 0}（可直接认领 ${rem.claimable || 0} · 等依赖 ${rem.waiting_dep || 0} · 待补规范 ${rem.needs_spec || 0} · 待决策 ${rem.open_decision || 0} · 阻塞 ${rem.blocked || 0}）`;
    $("#remTable").innerHTML = list.length
      ? `<table><thead><tr><th>生命周期</th><th>Issue</th><th>优先级</th><th>模块 / 依赖</th><th>认领</th></tr></thead><tbody>` +
        list.map((i) => {
          const [bCls, bLbl] = BUCKET_META[i.backlog_bucket] || ["chip-muted", i.backlog_bucket || "open"];
          const claimCmd = `scripts/agent-flow.sh claim ${i.number} --owner ${me} --agent antigravity`;
          return `<tr>
            <td><span class="chip ${bCls}">${esc(bLbl)}</span></td>
            <td><div><a class="mono" href="${esc(i.url)}" target="_blank" rel="noreferrer">#${i.number}</a> ${esc(i.title)}</div><div class="muted">${esc(i.milestone || "")}</div></td>
            <td>${i.priority ? `<span class="chip ${i.priority === "prio:p0" ? "chip-red" : i.priority === "prio:p1" ? "chip-amber" : "chip-muted"}">${esc(i.priority)}</span>` : `<span class="muted">—</span>`}</td>
            <td><div class="chip-row" style="margin-top:0">${(i.areas || []).map((a) => `<span class="chip chip-muted">${esc(a)}</span>`).join("")}${(i.open_blockers || []).map((b) => `<span class="chip chip-indigo chip-mono">等 #${b}</span>`).join("")}${i.blocks && i.blocks.length ? `<span class="chip chip-cyan chip-mono">阻断 ${i.blocks.length} 单</span>` : ""}</div></td>
            <td>${i.backlog_bucket === "claimable" ? `<button type="button" class="act-btn act-btn-xs primary" data-copy-cmd="${esc(claimCmd)}">复制 claim</button>` : `<span class="muted">—</span>`}</td>
          </tr>`;
        }).join("") + `</tbody></table>`
      : `<div class="muted">没有符合筛选条件的未认领 Issue。</div>`;
  }

  function renderOthers(d) {
    const q = state.othersSearch.trim().toLowerCase();
    const contribs = (d.others && d.others.contributors) || [];
    $("#othersMeta").textContent = `共 ${contribs.length} 位贡献者 · ${(d.others && d.others.issue_count) || 0} 单 / ${(d.others && d.others.pr_count) || 0} Open PR`;
    const html = contribs.map((c) => {
      const issues = q ? c.issues.filter((i) => `${c.name} #${i.number} ${i.title}`.toLowerCase().includes(q)) : c.issues;
      const openPrs = q ? c.open_prs.filter((p) => `${c.name} #${p.number} ${p.title} ${p.head_branch}`.toLowerCase().includes(q)) : c.open_prs;
      const mergedPrs = q ? c.merged_prs.filter((p) => `${c.name} #${p.number} ${p.title}`.toLowerCase().includes(q)) : c.merged_prs;
      if (q && !issues.length && !openPrs.length && !mergedPrs.length) return "";
      return `
        <div class="panel">
          <div class="panel-head">
            <h2>${esc(c.name)}</h2>
            <div class="row gap-sm"><span class="chip chip-indigo">Issue ${issues.length}</span><span class="chip chip-cyan">Open PR ${openPrs.length}</span><span class="chip chip-green">近期合入 ${mergedPrs.length}</span></div>
          </div>
          ${openPrs.length ? `<h3>Open PR</h3><div class="table-wrap mb-sm"><table><tbody>${openPrs.map((p) => `<tr><td><a class="mono" href="${esc(p.url)}" target="_blank" rel="noreferrer">#${p.number}</a> ${esc(p.title)}</td><td class="mono muted">${esc(p.head_branch)}</td><td>${ciBadge(p.ci)} ${autoMergeBadge(p)}</td></tr>`).join("")}</tbody></table></div>` : ""}
          ${issues.length ? `<h3>已认领 Issue（请避开重复开发）</h3><div class="table-wrap mb-sm"><table><tbody>${issues.map((i) => `<tr><td><a class="mono" href="${esc(i.url)}" target="_blank" rel="noreferrer">#${i.number}</a> ${esc(i.title)}</td><td class="muted">${(i.areas || []).join(", ")}</td><td class="muted">${relTime(i.updated_at)}</td></tr>`).join("")}</tbody></table></div>` : ""}
          ${mergedPrs.length ? `<h3>近期已合入</h3><div class="muted">${mergedPrs.slice(0, 8).map((p) => `<a href="${esc(p.url)}" target="_blank" rel="noreferrer">#${p.number}</a> ${esc(p.title.slice(0, 46))}`).join(" · ")}</div>` : ""}
        </div>`;
    }).join("");
    $("#othersContainer").innerHTML = html || `<div class="panel muted">暂无他人活跃记录。</div>`;
  }

  async function openAgentDrawer(convId) {
    if (!convId) return;
    $("#drawerBackdrop").classList.remove("hidden");
    $("#agentDrawer").classList.remove("hidden");
    $("#drawerTitle").textContent = "加载会话详情…";
    $("#drawerMeta").textContent = convId;
    $("#drawerBody").innerHTML = `<div class="muted">读取中…</div>`;
    try {
      const resp = await fetch(`/api/agent/${encodeURIComponent(convId)}`);
      if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
      const d = await resp.json();
      $("#drawerTitle").textContent = d.title || d.short_id;
      $("#drawerMeta").textContent = `${d.id} · ${d.run_state || ""} · step ${d.step_count || 0}`;
      const secs = [];
      if (d.stage) secs.push(`<div class="drawer-sec"><h3>当前阶段</h3><div>${stagePillHtml(d.stage)}</div><div class="muted mt-sm">${esc(d.stage.detail || d.last_action || "—")}</div></div>`);
      if ((d.worktrees || []).length) secs.push(`<div class="drawer-sec"><h3>关联 Worktree</h3>${d.worktrees.map((w) => `<div class="board-msg"><div class="mono"><strong>${esc(w.branch)}</strong> (${esc(w.name)})</div><div class="muted mono">${esc(w.path)}</div></div>`).join("")}</div>`);
      if ((d.board || []).length) secs.push(`<div class="drawer-sec"><h3>Swarm Board（最近 ${d.board.length} 条）</h3><div class="board-list">${d.board.map((m) => `<div class="board-msg"><div class="board-msg-head"><strong>#${m.seq} ${esc(m.agent)}</strong><span>${esc(m.time)}</span></div><div class="board-msg-text">${esc(m.text)}</div></div>`).join("")}</div></div>`);
      if ((d.recent_steps || []).length) secs.push(`<div class="drawer-sec"><h3>近期步骤</h3><div class="board-list">${d.recent_steps.slice(0, 12).map((s) => `<div class="board-msg"><div class="board-msg-head"><span>s${s.step_index} · ${esc(s.type)}</span><span>${esc(relTime(s.created_at))}</span></div><div class="board-msg-text">${esc(s.summary)}</div></div>`).join("")}</div></div>`);
      $("#drawerBody").innerHTML = secs.join("") || `<div class="muted">暂无更多详情。</div>`;
    } catch (err) {
      $("#drawerBody").innerHTML = `<div class="muted" style="color:var(--red)">加载失败：${esc(err.message)}</div>`;
    }
  }

  function closeDrawer() {
    $("#drawerBackdrop").classList.add("hidden");
    $("#agentDrawer").classList.add("hidden");
  }

  async function openTaskLog(ownerId, taskId, title) {
    state.logCtx = { ownerId, taskId, title };
    $("#logModalBackdrop").classList.remove("hidden");
    $("#taskLogModal").classList.remove("hidden");
    $("#logModalTitle").textContent = `实时日志 · ${title || taskId}`;
    $("#logModalMeta").textContent = `${ownerId}/${taskId}`;
    $("#logModalBody").textContent = "加载中…";
    try {
      const resp = await fetch(`/api/task-log/${encodeURIComponent(ownerId)}/${encodeURIComponent(taskId)}`);
      if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
      const d = await resp.json();
      $("#logModalMeta").textContent = `${ownerId}/${taskId} · ${d.size_bytes} bytes · 更新于 ${fmtClock(d.mtime_iso)}`;
      const flags = [];
      if (d.has_error) flags.push(`<span class="chip chip-red">检测到 error / FAIL</span>`);
      if (d.has_lock) flags.push(`<span class="chip chip-amber">Cargo 文件锁等待</span>`);
      if (d.has_hung_test) flags.push(`<span class="chip chip-amber">测试 >60s</span>`);
      const fl = $("#logModalFlags");
      fl.innerHTML = flags.join(" ");
      fl.classList.toggle("hidden", !flags.length);
      const html = esc(d.tail_text || "").split("\n").map((ln) => {
        if (/error:|--- FAIL:|FAILED|fatal error:/i.test(ln)) return `<span class="log-line-err">${ln}</span>`;
        if (/Blocking waiting for file lock/i.test(ln)) return `<span class="log-line-lock">${ln}</span>`;
        return ln;
      }).join("\n");
      const body = $("#logModalBody");
      body.innerHTML = html || "(空日志)";
      body.scrollTop = body.scrollHeight;
    } catch (err) {
      $("#logModalBody").textContent = `读取日志失败：${err.message}`;
    }
  }

  function closeLogModal() {
    $("#logModalBackdrop").classList.add("hidden");
    $("#taskLogModal").classList.add("hidden");
  }

  async function openReport() {
    $("#modalBackdrop").classList.remove("hidden");
    $("#reportModal").classList.remove("hidden");
    $("#reportContent").textContent = "生成中…";
    try {
      const resp = await fetch("/api/report.md");
      if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
      state.reportMd = await resp.text();
      $("#reportContent").textContent = state.reportMd;
    } catch (err) {
      $("#reportContent").textContent = `生成失败：${err.message}`;
    }
  }

  function closeReport() {
    $("#modalBackdrop").classList.add("hidden");
    $("#reportModal").classList.add("hidden");
  }

  // Event bindings
  $$(".tab").forEach((b) => b.addEventListener("click", () => switchTab(b.dataset.tab)));
  $$("[data-jump]").forEach((el) => el.addEventListener("click", () => switchTab(el.dataset.jump)));
  $("#btnRefresh").addEventListener("click", () => fetchDashboard(true));
  $("#btnReport").addEventListener("click", openReport);
  $("#modalClose").addEventListener("click", closeReport);
  $("#modalBackdrop").addEventListener("click", closeReport);
  $("#btnCopyReport").addEventListener("click", () => copyText(state.reportMd, "已复制 Markdown 简报"));
  $("#btnDownloadReport").addEventListener("click", () => {
    const blob = new Blob([state.reportMd], { type: "text/markdown;charset=utf-8" });
    const a = document.createElement("a");
    a.href = URL.createObjectURL(blob);
    a.download = `mumbo-progress-${new Date().toISOString().slice(0, 10)}.md`;
    a.click();
    URL.revokeObjectURL(a.href);
  });

  $("#drawerClose").addEventListener("click", closeDrawer);
  $("#drawerBackdrop").addEventListener("click", closeDrawer);
  $("#logModalClose").addEventListener("click", closeLogModal);
  $("#logModalBackdrop").addEventListener("click", closeLogModal);
  $("#btnLogRefresh").addEventListener("click", () => {
    if (state.logCtx) openTaskLog(state.logCtx.ownerId, state.logCtx.taskId, state.logCtx.title);
  });
  $("#btnLogOpenDrawer").addEventListener("click", () => {
    if (state.logCtx) { closeLogModal(); openAgentDrawer(state.logCtx.ownerId); }
  });

  $("#autoRefresh").addEventListener("change", (e) => { state.autoRefresh = e.target.checked; });

  function bindPills(sel, key, rerender) {
    $$(sel + " .pill").forEach((btn) => btn.addEventListener("click", () => {
      state[key] = btn.dataset.filter;
      $$(sel + " .pill").forEach((b) => b.classList.toggle("active", b === btn));
      rerender(state.data);
    }));
  }
  bindPills("#rcaFilters", "rcaFilter", renderRcaTab);
  bindPills("#agentFilters", "agentFilter", renderAgents);
  bindPills("#epicFilters", "epicFilter", renderProjects);
  bindPills("#mergedFilters", "mergedFilter", renderProjects);
  bindPills("#remBucketFilter", "remBucket", renderRemaining);

  $("#agentStageFilter").addEventListener("change", (e) => { state.agentStageFilter = e.target.value; renderAgents(state.data); });
  $("#showKilledChildren").addEventListener("change", (e) => { state.showKilledChildren = e.target.checked; renderAgents(state.data); });
  $("#agentSearch").addEventListener("input", (e) => { state.agentSearch = e.target.value; renderAgents(state.data); });

  $("#remPrio").addEventListener("change", (e) => { state.remPrio = e.target.value; renderRemaining(state.data); });
  $("#remArea").addEventListener("change", (e) => { state.remArea = e.target.value; renderRemaining(state.data); });
  $("#remType").addEventListener("change", (e) => { state.remType = e.target.value; renderRemaining(state.data); });
  $("#remMs").addEventListener("change", (e) => { state.remMs = e.target.value; renderRemaining(state.data); });
  $("#remSearch").addEventListener("input", (e) => { state.remSearch = e.target.value; renderRemaining(state.data); });
  $("#othersSearch").addEventListener("input", (e) => { state.othersSearch = e.target.value; renderOthers(state.data); });

  document.addEventListener("click", (e) => {
    const copyBtn = e.target.closest("[data-copy-cmd]");
    if (copyBtn) { e.stopPropagation(); copyText(copyBtn.dataset.copyCmd); return; }

    const logBtn = e.target.closest("[data-task-log-owner]");
    if (logBtn) {
      e.stopPropagation();
      openTaskLog(logBtn.dataset.taskLogOwner, logBtn.dataset.taskLogId, logBtn.dataset.taskLogTitle);
      return;
    }

    const drBtn = e.target.closest("[data-drawer-id]");
    if (drBtn) { e.stopPropagation(); openAgentDrawer(drBtn.dataset.drawerId); return; }

    const jtBtn = e.target.closest("[data-jump-tab]");
    if (jtBtn) { e.stopPropagation(); switchTab(jtBtn.dataset.jumpTab, jtBtn.dataset.jumpAnchor || ""); return; }

    const areaCard = e.target.closest("[data-jump-area]");
    if (areaCard) {
      state.remArea = areaCard.dataset.jumpArea;
      state.remBucket = "all";
      $$("#remBucketFilter .pill").forEach((b) => b.classList.toggle("active", b.dataset.filter === "all"));
      renderRemaining(state.data);
      switchTab("remaining");
      return;
    }

    const bnBtn = e.target.closest("[data-bn-stage]");
    if (bnBtn) {
      state.agentStageFilter = bnBtn.dataset.bnStage;
      $("#agentStageFilter").value = state.agentStageFilter;
      state.agentFilter = "active";
      $$("#agentFilters .pill").forEach((b) => b.classList.toggle("active", b.dataset.filter === "active"));
      renderAgents(state.data);
      switchTab("agents");
      return;
    }

    const agEl = e.target.closest("[data-agent-id]");
    if (agEl && !e.target.closest("a")) {
      openAgentDrawer(agEl.dataset.agentId);
    }
  });

  // Live duration tick + auto-refresh loop
  setInterval(() => {
    $$("[data-live-since]").forEach((el) => {
      const ts = Date.parse(el.dataset.liveSince);
      if (Number.isFinite(ts)) {
        el.textContent = fmtDuration(Math.max(0, Math.floor((Date.now() - ts) / 1000)));
      }
    });
    if (state.autoRefresh) {
      state.countdown -= 1;
      if (state.countdown <= 0) {
        state.countdown = 10;
        fetchDashboard(false);
      }
      $("#countdown").textContent = `${state.countdown}s`;
    }
  }, 1000);

  fetchDashboard(false);
})();
