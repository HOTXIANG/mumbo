# Mumbo 开发进度与 Agent 看板 (`tools/dev-dashboard`)

零外部依赖、纯只读的本机/局域网开发进度 Web 看板，专为 `HOTXIANG/mumbo` monorepo 的多端架构、Governance 规范与 LiveKit/MCP 栈设计。

> 注意：本工具是**本地开发与多 Agent 协作进度看板**，并非 `#48` 跟踪的生产级 `mumbo-server` Web Operations Panel（`admin/`）。

## 核心特性

- **工作区精准隔离**：默认仅展示属于 Mumbo（`HOTXIANG/mumbo` 与 `../mumbo-wt/`）的 Antigravity Agent / Swarm / Subagent 会话，过滤掉无关仓库会话（可传 `--all-projects` 切换查看全部）。
- **里程碑与 ROADMAP 聚合**：合并 GitHub Milestones（`M0`–`M5`）与 `docs/ROADMAP.md` 验收标准及实际 Issue 开关状态。
- **9 大模块矩阵 (`area:*`)**：实时统计 `server`、`apple`、`android`、`windows`、`linux`、`web`、`livekit`、`protocol`、`ci` 的完成度、进行中、可认领、等待依赖、待补规范与 Open PR 数。
- **Tracking Epic 解析**：自动识别跟踪总览单（如 `#18`、`#48`、`#78`），同时解析 `- [ ]` 复选框清单与 Markdown 表格中的子单引用。
- **依赖 DAG 与任务生命周期**：解析 `Depends on #<id>`，将未认领任务清晰划分为可直接认领（`claimable`）、等待前置依赖（`waiting_dep`）、待补规范（`needs_spec`）、待架构决策（`open_decision`）和已阻塞（`blocked`）。
- **PR Governance 与 Auto-Merge 态势**：追踪 `CI Gate`、`PR Governance`、`Repo Hygiene & YAML Validation`、`autoMergeRequest`、`do-not-merge` 与 `mergeStateStatus`。
- **多工具链与本地栈健康**：监控 `go` / `swift` / `cargo` / `gradle` / `node` 进程排队、CPU/磁盘，只读探测本机 loopback 服务（`mumbo-server :8080`、LiveKit `:7880`、Redis `:6379`、Admin `:8090`、MCP 调试桥 `:8081`–`:8083`）及相邻 `../livekit` Fork 干净状态。
- **卡死自检与孤儿 Worktree 清理**：复用 `scripts/validate_governance.py` 的 `is_owner_label` 与 `evaluate_stall_status` 判断我方认领单是否 `STALLED`，并发现关联 Issue 已关闭或 PR 已合入的待清理 `mumbo-wt` worktree。
- **Markdown 简报导出**：`GET /api/report.md` 一键复制或下载开发进度简报。

## 启动方式

```bash
# 仅限本机访问（默认 127.0.0.1:8788）
make dev-dashboard

# 局域网访问（显式传入 --host 0.0.0.0）
./tools/dev-dashboard/start.sh --host 0.0.0.0 --port 8788

# 或通过环境变量覆写
MUMBO_DASHBOARD_HOST=0.0.0.0 MUMBO_DASHBOARD_PORT=8788 make dev-dashboard
```

默认端口选用 `8788`，避开 `8080`（`mumbo-server`）、`8081`–`8083`（客户端 MCP 调试桥）、`8090`（Admin 面板）、`7880`（LiveKit）、`6379`（Redis）以及 `8787`（`mw-game` 看板）。

## CLI 参数

| 参数 | 默认值 | 说明 |
| --- | --- | --- |
| `--host` | `127.0.0.1` | 绑定地址（局域网访问传 `0.0.0.0`） |
| `--port` | `8788` | 监听端口 |
| `--repo-dir` | 自动推导仓库根目录 | Mumbo Git 仓库路径 |
| `--livekit-dir` | `$LIVEKIT_SRC_DIR` 或相邻 `../livekit` | 可选，LiveKit Fork 仓库路径 |
| `--all-projects` | 关闭 | 显示所有工作区的 Antigravity 会话 |

## HTTP 接口

- `GET /`：看板前端页面（零 CDN，纯原生 HTML/CSS/JS）
- `GET /api/health`：健康检查（`{"ok": true}`）
- `GET /api/dashboard`：完整聚合 JSON 快照
- `GET /api/agent/<conv_id>`：单个会话/Swarm 详情与 Board 消息
- `GET /api/task-log/<conv_id>/<task_id>`：后台任务日志尾部（最多 16 KiB）
- `GET /api/report.md`：Markdown 进度简报
- `POST /api/refresh`：强制刷新缓存（内置 5 秒冷却避免频繁触发 `gh`）

## 安全与只读保证

- 纯 Python 标准库实现，零第三方依赖，前端零外部 CDN。
- 严格只读：不修改 GitHub Issue/PR、不操作 Git 分支/worktree、不写入 Agent 状态。
- 仅探测 loopback（`127.0.0.1`）端口与 `/healthz`，绝不读取或暴露 `LIVEKIT_API_SECRET`、`MUMBO_MCP_AUTH_TOKEN` 或任何 JWT。
- 静态文件服务内置严格的 `Path.resolve()` 路径穿越防护。
