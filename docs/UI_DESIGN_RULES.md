# UI Design Rules / 统一 UI 设计与跨端复刻规范（Apple 基准）

These rules are **mandatory** for every AI coding agent and human contributor working on end-user client UI in `HOTXIANG/mumbo`.

本规范对所有参与 `HOTXIANG/mumbo` 客户端 UI 设计与开发的 AI Agent 与人类贡献者**强制生效**，确立以 **Apple 平台为唯一视觉与交互基准**、其他平台使用原生 SDK 模仿复刻 Apple UI 效果的统一流程。

---

## 1. Core Objective: Apple-First UI Design Benchmark / 核心目标：以 Apple 平台为基准的统一 UI 设计

- **EN:**
  - **Single source of truth:** Apple (`clients/apple/`, iOS 17+ / macOS 14+) is the authoritative UI/UX design benchmark for all end-user Mumbo clients.
  - **Apple aesthetics & ergonomics first:** Every new screen, component, or visual/interaction change MUST be designed and built on Apple first, following Apple Human Interface Guidelines (HIG), SwiftUI + Liquid Glass / translucency depth, crisp typography, balanced spacing, subtle glows/shadows, smooth spring motion, accessible hit targets, and adaptive compact vs. split-view layouts.
  - **Cross-platform visual replication:** Android (`clients/android/`), Windows (`clients/windows/`), Linux (`clients/linux/`), and optional Web (`clients/web/`) MUST **imitate and faithfully replicate** Apple's visual look, layout proportions, surface/glass layering, semantic colors, icon hierarchy, and interaction logic — rather than diverging into unrelated Material 3, Fluent, or Adwaita visual styles.
  - **Native-First SDK boundary preserved ([ADR-0002](adr/0002-native-client-sdks.md)):** Replicating Apple's visual appearance is a *design* mandate, NOT permission to introduce Electron, Flutter, React Native, or WebView shells. Each platform MUST continue using its official native UI SDK and LiveKit SDK to render the Apple-benchmark experience.
  - **Scope:** Applies to all end-user clients (`clients/apple/`, `clients/android/`, `clients/windows/`, `clients/linux/`, `clients/web/`). The internal server operations console (`admin/`) is outside the end-user client replication mandate, though clean visual polish is encouraged.
- **ZH:**
  - **唯一设计基准**：Apple 平台（`clients/apple/`，iOS 17+ / macOS 14+）是 `HOTXIANG/mumbo` 所有终端用户客户端的唯一 UI/UX 基准。
  - **先按 Apple 规范、美学与人机工效设计**：所有新增页面、组件或视觉/交互改版，都必须先在 Apple 平台按 Apple HIG、SwiftUI + Liquid Glass / 半透明层次美学、清晰排版、留白节奏、微光与阴影、自然动效、触控/指针人机工效及自适应分栏规则完成设计与实现。
  - **其他平台模仿复刻 Apple 视觉效果**：Android（`clients/android/`）、Windows（`clients/windows/`）、Linux（`clients/linux/`）及可选 Web（`clients/web/`）必须**模仿并忠实复刻** Apple 端的视觉效果、布局比例、材质层次、语义色彩、图标层级与交互逻辑，而不是各自退回为风格迥异的 Material 3 / Fluent / Adwaita 默认视觉样式。
  - **坚持原生 SDK 技术边界（[ADR-0002](adr/0002-native-client-sdks.md)）**：复刻 Apple 视觉效果属于**设计与体验要求**，不代表放宽原生技术栈约束——禁止引入 Electron、Flutter、React Native 或 WebView 套壳，各平台仍须使用官方原生 UI SDK 与 LiveKit SDK 渲染统一体验。
  - **适用范围**：适用于全部终端用户客户端（`clients/*`）；`admin/` 为内部服务端运维后台，不强制复刻 Apple 客户端视觉，但仍鼓励保持整洁美观。

---

## 2. Mandatory 3-Stage UI Development Workflow / 强制三阶段 UI 开发流程

### Stage 1 — Design & Build on Apple First / 阶段一：先在 Apple 平台设计与实现

- **EN:**
  - Design, implement, and verify new or materially changed UI in `clients/apple/` first.
  - Cover both **Light** and **Dark** appearances, compact mobile (iPhone) and wide split-view / desktop (iPad / macOS) layouts, Dynamic Type / VoiceOver labels, and motion/haptic feedback where applicable.
  - Keep UI decoupled from media/network transport (e.g., `VoiceTransport`) so offline tests remain fast.
- **ZH:**
  - 所有新增或显著改版的界面，先在 `clients/apple/` 中完成设计、实现与验证。
  - 覆盖**浅色 / 深色**外观、紧凑移动端（iPhone）与宽屏分栏/桌面端（iPad / macOS）布局、动态字体 / VoiceOver 标签以及必要的动效与触觉反馈。
  - 保持 UI 与媒体/网络传输层解耦（如 `VoiceTransport`），确保离线单元测试快速运行。

### Stage 2 — Capture Screenshots & Record Layout/Logic Spec / 阶段二：截图归档并记录布局与交互逻辑

- **EN:**
  - Once Apple UI is implemented and verified, record its visual appearance and behavioral spec under `docs/ui-reference/` (updating [`docs/ui-reference/neomumble/`](ui-reference/neomumble/README.md) for baseline screens or creating `docs/ui-reference/<feature-slug>/` for new features) **before** porting to other platforms:
    1. **Screenshots (`screenshots/`):** Clean Light & Dark captures across key form factors (compact mobile, tablet/desktop split or window) and states (empty, active/connected, disabled/muted, error/stale). Use **synthetic demo data only** (zero personal credentials, private hostnames, or PII). Optimize PNG dimensions and file size to keep the repository lightweight.
    2. **Layout Metrics & Design Tokens:** Exact corner radii, padding/spacing, row heights, font sizes/weights, glass/blur/material layering & shadow parameters, semantic colors, and responsive width breakpoints.
    3. **Interaction & State Logic:** Navigation hierarchy, state transitions, animation/haptic cadence, edge cases (long-name truncation, focus loss, disconnected/stale handling, scroll thresholds), and accessibility labels.
- **ZH:**
  - Apple 端完成并验证后、在向其他平台复刻**之前**，必须将视觉效果与交互逻辑归档到 `docs/ui-reference/`（基线页面更新 [`docs/ui-reference/neomumble/`](ui-reference/neomumble/README.md)，新功能新建 `docs/ui-reference/<feature-slug>/`）：
    1. **截图归档（`screenshots/`）**：保存浅色与深色模式下的关键形态截图（移动端紧凑视图、平板/桌面分栏或主窗口）及核心状态（空态、连接/激活态、闭麦/禁用态、错误/陈旧态）。**严禁**包含真实凭据、私有地址或个人数据，仅可使用合成演示数据；PNG 需做尺寸与体积优化。
    2. **布局尺寸与设计令牌**：精确记录圆角、内边距/间距、行高、字号/字重、玻璃/模糊材质层次与阴影参数、语义色以及响应式宽度阈值。
    3. **交互与状态逻辑**：记录导航层级、状态流转、动效/触觉反馈节奏、边界行为（长名称省略、失焦处理、断连/陈旧态、滚动阈值）与无障碍语义标签。

### Stage 3 — Faithfully Replicate on Other Native Platforms / 阶段三：在其他原生平台忠实复刻

- **EN:**
  - Implement Android (Jetpack Compose), Windows (WinUI 3), Linux (GTK4/libadwaita), and optional Web (TypeScript) strictly against the archived Apple screenshots and spec under `docs/ui-reference/`.
  - Recreate Apple's visual look using the closest native surface primitives (e.g., Compose `RenderEffect` / blur & translucent layers, WinUI 3 Acrylic / Mica / layered brushes, GTK4 translucent CSS surfaces & custom corner radii, Web `backdrop-filter`), matching rounded cards/capsules, spacing rhythm, semantic color highlights, icon hierarchy, split-view breakpoints, and interaction behavior.
  - **Allowed OS-Level Chrome Exceptions:** Adapt **only** OS-mandated system integration points where platform APIs/conventions require it:
    - OS window titlebar / min-max-close controls
    - System tray / menu bar host
    - Android Foreground Service ongoing notification
    - OS runtime permission dialogs
    - Standard OS shortcut modifiers (`Ctrl` vs `Cmd`)
    - Inside the application canvas, preserve high visual and ergonomic fidelity to the Apple reference.
- **ZH:**
  - Android（Jetpack Compose）、Windows（WinUI 3）、Linux（GTK4/libadwaita）及可选 Web（TypeScript）必须严格对照 `docs/ui-reference/` 中归档的 Apple 截图与规范进行复刻实现。
  - 使用各平台最接近的原生渲染原语复刻 Apple 的视觉观感（如 Compose `RenderEffect`/模糊半透明层、WinUI 3 Acrylic/Mica 与分层画刷、GTK4 半透明 CSS 材质与自定义圆角、Web `backdrop-filter`），保持圆角卡片/胶囊、间距节奏、语义高亮色、图标层级、分栏阈值与交互行为一致。
  - **允许的最小系统壳层例外**：仅在操作系统强约束或系统集成入口处按平台惯例适配，例如：
    - 系统窗口标题栏与最小化/最大化/关闭按钮
    - 系统托盘 / 菜单栏宿主
    - Android Foreground Service 持续通知
    - 系统运行时权限弹窗
    - 系统标准快捷键修饰键（`Ctrl` vs `Cmd`）
    - 在应用主画布内部，必须与 Apple 基准保持高度视觉与人机工效一致。

### Narrow Exceptions to Stage Order / 阶段顺序的狭义例外

- **EN:** Bypassing Stage 1 is allowed **only** for:
  1. Bug fixes on an already-replicated non-Apple screen that do not alter visual design or interaction logic.
  2. Strictly OS-exclusive surfaces with no Apple counterpart (e.g., Android Foreground Service notification). Even then, reuse Apple design tokens and semantic colors, and document the rationale in the Issue/PR.
- **ZH:** 仅在以下两种情况下允许跳过阶段一：
  1. 对**已完成复刻**的非 Apple 页面修复功能缺陷，且不改动视觉设计与交互逻辑。
  2. 无 Apple 对应物的纯系统专属界面（如 Android Foreground Service 持续通知）。即便如此，仍须复用 Apple 设计令牌与语义色，并在 Issue/PR 中说明原因。

---

## 3. Issue & PR Governance Gates for UI Changes / UI 变更的 Issue 与 PR 门禁

- **EN:**
  - **Non-Apple UI Issues** MUST reference the target `docs/ui-reference/` path (screenshots + layout/logic spec), or explicitly declare `Depends on #<apple-issue-id>` when the Apple baseline is not yet merged.
  - **Apple UI PRs** introducing or materially modifying screens MUST update/add `docs/ui-reference/` screenshots and layout/logic specs (in the same PR, or in a linked follow-up Issue if a capture environment is unavailable in that run).
  - **Non-Apple UI PRs** MUST cite the exact `docs/ui-reference/` screenshots/spec being replicated and explicitly list any unavoidable OS-level chrome deviations in the PR summary or verification section.
- **ZH:**
  - **非 Apple 端 UI Issue** 必须引用对应的 `docs/ui-reference/` 路径（截图与布局/逻辑说明）；若 Apple 端尚未合入，须显式声明 `Depends on #<apple-issue-id>`。
  - **Apple 端 UI PR** 在新增或显著修改页面时，必须同步更新或新增 `docs/ui-reference/` 下的截图与布局/逻辑说明（如当前运行环境无法截图，必须在 PR 中关联后续补图 Issue）。
  - **非 Apple 端 UI PR** 必须注明所复刻的 `docs/ui-reference/` 截图与规范路径，并在摘要或验证章节显式列出不可避免的系统壳层差异项。

---

## 4. Quick UI Checklist / UI 提交前自查

- [ ] New/changed UI was designed and built on Apple (`clients/apple/`) first per Apple HIG, aesthetics, and ergonomics (unless a documented narrow exception applies).
- [ ] Light/Dark screenshots (synthetic data only, optimized PNGs) plus layout tokens and interaction logic are recorded under `docs/ui-reference/`.
- [ ] Non-Apple implementation faithfully replicates the Apple reference using the platform's native UI SDK (no Electron/Flutter/React Native/WebView).
- [ ] Any OS-level chrome deviation is limited to system integration boundaries and explicitly documented in the PR.
