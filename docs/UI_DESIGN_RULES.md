# UI Design Rules / 统一 UI 设计与跨端复刻规范（Apple 基准）

These rules are **mandatory** for every AI coding agent and human contributor working on end-user client UI in `mumbo-org/mumbo`.

本规范对所有参与 `mumbo-org/mumbo` 客户端 UI 设计与开发的 AI Agent 与人类贡献者**强制生效**，确立以 **Apple 平台为唯一视觉与交互基准**、其他平台使用原生 SDK 模仿复刻 Apple UI 效果的统一流程。

---

## 1. Core Objective: Apple-First UI Design Benchmark / 核心目标：以 Apple 平台为基准的统一 UI 设计

- **EN:**
  - **Single source of truth:** Apple (`clients/apple/`, iOS 17+ / macOS 14+) is the authoritative UI/UX design benchmark for all end-user Mumbo clients.
  - **Apple aesthetics & ergonomics first:** Every new screen, component, or visual/interaction change MUST be designed and built on Apple first, following Apple Human Interface Guidelines (HIG), SwiftUI + Liquid Glass / translucency depth, crisp typography, balanced spacing, subtle glows/shadows, smooth spring motion, accessible hit targets, and adaptive compact vs. split-view layouts.
  - **Cross-platform visual replication:** Android (`clients/android/`), Windows (`clients/windows/`), Linux (`clients/linux/`), and optional Web (`clients/web/`) MUST **imitate and faithfully replicate** Apple's visual look, layout proportions, surface/glass layering, semantic colors, icon hierarchy, and interaction logic — rather than diverging into unrelated Material 3, Fluent, or Adwaita visual styles.
  - **Native-First SDK boundary preserved ([ADR-0002](adr/0002-native-client-sdks.md)):** Replicating Apple's visual appearance is a *design* mandate, NOT permission to introduce Electron, Flutter, React Native, or WebView shells. Each platform MUST continue using its official native UI SDK and LiveKit SDK to render the Apple-benchmark experience.
  - **Scope:** Applies to all end-user clients (`clients/apple/`, `clients/android/`, `clients/windows/`, `clients/linux/`, `clients/web/`). The internal server operations console (`admin/`) is outside the end-user client replication mandate, though clean visual polish is encouraged.
- **ZH:**
  - **唯一设计基准**：Apple 平台（`clients/apple/`，iOS 17+ / macOS 14+）是 `mumbo-org/mumbo` 所有终端用户客户端的唯一 UI/UX 基准。
  - **先按 Apple 规范、美学与人机工效设计**：所有新增页面、组件或视觉/交互改版，都必须先在 Apple 平台按 Apple HIG、SwiftUI + Liquid Glass / 半透明层次美学、清晰排版、留白节奏、微光与阴影、自然动效、触控/指针人机工效及自适应分栏规则完成设计与实现。
  - **其他平台模仿复刻 Apple 视觉效果**：Android（`clients/android/`）、Windows（`clients/windows/`）、Linux（`clients/linux/`）及可选 Web（`clients/web/`）必须**模仿并忠实复刻** Apple 端的视觉效果、布局比例、材质层次、语义色彩、图标层级与交互逻辑，而不是各自退回为风格迥异的 Material 3 / Fluent / Adwaita 默认视觉样式。
  - **坚持原生 SDK 技术边界（[ADR-0002](adr/0002-native-client-sdks.md)）**：复刻 Apple 视觉效果属于**设计与体验要求**，不代表放宽原生技术栈约束——禁止引入 Electron、Flutter、React Native 或 WebView 套壳，各平台仍须使用官方原生 UI SDK 与 LiveKit SDK 渲染统一体验。
  - **适用范围**：适用于全部终端用户客户端（`clients/*`）；`admin/` 为内部服务端运维后台，不强制复刻 Apple 客户端视觉，但仍鼓励保持整洁美观。

### Apple-Native Capability Replication Mandate / Apple 原生能力跨端强制复刻规则

Canonical tokens, verified metrics, and platform-by-platform native implementation primitives are maintained in [`docs/ui-reference/apple-native-parity/README.md`](ui-reference/apple-native-parity/README.md).

- **EN:**
  - **Zero "OS-only" excuses:** Windows (`clients/windows/`), Linux (`clients/linux/`), Web (`clients/web/`), and Android (`clients/android/`) **MUST** custom-build Apple system/HIG capabilities using their native UI SDKs. Skipping, downgrading, or omitting a capability under an *"OS-only"* or *"this platform lacks a built-in control"* excuse is **NOT permitted**.
  - **Mandatory replicated capabilities:**
    1. **Interactive iMessage Photo Stack & Single-Image Tail:** Card-by-card flipping (drag/swipe, wheel/trackpad cycling on desktop/web, hover chevrons, `←`/`→` keyboard arrows, `1 / N` counter badge, `Stack ↔ Grid` toggle), single-image bubble tail with bottom-corner-color-sampled gradient fill, and context menu (`Copy Image`, `Open in Quick Look`, `Show as Grid` / `Show as Stack`).
    2. **Spacebar Quick Look Preview:** Keyboard Spacebar open/close toggle (plus `Esc` close and `←`/`→` sibling navigation), proportional 100%-scale sizing clamped between `360 × 280` logical units and `78%` of visible viewport (`maxPanelScreenFraction = 0.78`), and zero-flicker exact-thumbnail zoom transition (order out / animate back before tearing down source frame references).
    3. **Liquid Glass Soft Scroll-Edge Blur/Fade:** `scrollEdgeEffectStyle(.soft)` parity (`MumboScrollEdgeEffectModifier` / `View.mumboScrollEdgeEffect`) across scrollable chat timelines, channel sidebar, and sheets/dialogs (plus horizontal strips where applicable), gated by `hasContent` so empty states stay clean.
    4. **Live Photo Inline Playback & HDR Fallback (target parity, `#590`–`#594`):** Inline hover (desktop/web) or long-press (touch) Live Photo motion playback and graceful SDR tone-mapped fallback when HDR display or decoding is unavailable.
    5. **Chrome, Gestures, Badges & Contrast Tokens:**
       - Pull-down-to-reveal / pull-up-to-hide sidebar search with transition cooldown (`0.28s`), pull reveal/dismiss thresholds (`28.0pt` / `18.0pt`), and suppressed/overlay scrollers so scrollbars never flash or compress channel rows during animation.
       - Concentric 3-button toolbar pill (`Deafen | Mute | Leave` when in voice; `pillHeight = 36pt`, `pillRadius = 18pt`, `buttonSlotWidth = 36pt`, icon-only red `phone.down.fill` hangup).
       - Start-point-latched horizontal timestamp swipe deconflicted from both Photo Stack interactions and full-bubble selectable text / hyperlinks.
       - Red circular unread count badges (`minWidth/minHeight = 18pt`, `0pt` horizontal padding for `< 10`, `5pt` for `>= 10`, capped at `99+`).
       - Clickable sender header pills opening the user profile inspector popover/sheet.
       - Light/Dark contrast-safe self-ID accent color (Dark: cyan; Light: deeper blue `rgb(0.0, 0.44, 0.72)` / `#0070B8`).
  - **Only 5 narrow OS-level chrome exceptions are permitted:**
    1. OS window titlebar / min-max-close controls
    2. System tray / menu bar host
    3. Android Foreground Service ongoing notification
    4. OS runtime permission dialogs
    5. Standard OS shortcut modifiers (`Ctrl` vs `Cmd`)
  - **Native-First SDK boundary ([ADR-0002](adr/0002-native-client-sdks.md)) remains strictly enforced:** Replicating these capabilities never permits Electron, Flutter, React Native, or WebView shells.
- **ZH:**
  - **禁止以“OS 专属”为借口跳过复刻**：Windows（`clients/windows/`）、Linux（`clients/linux/`）、Web（`clients/web/`）与 Android（`clients/android/`）**必须**使用各自原生 UI SDK 自研复刻 Apple 系统/HIG 能力。禁止以“仅限 macOS/iOS”或“平台没有内置控件”为由省略或降级。
  - **强制跨端复刻能力清单**：
    1. **交互式 iMessage 照片堆叠与单图尾标**：逐张翻页（拖拽/滑动、桌面与 Web 端滚轮/触控板切换、悬停箭头、键盘 `←`/`→` 方向键、`1 / N` 计数徽章、`Stack ↔ Grid` 切换）、单图气泡底部取色渐变尾标，以及右键/长按菜单（`Copy Image`、`Open in Quick Look`、`Show as Grid` / `Show as Stack`）。
    2. **空格键 Quick Look 预览**：键盘 Spacebar 开关预览（并支持 `Esc` 关闭、`←`/`→` 切换同消息/上下文图片）、按 100% 等比尺寸计算并限制在 `360 × 280` 逻辑单位至可见视口 `78%`（`maxPanelScreenFraction = 0.78`）之间，以及零闪烁精确缩略图缩放转场（关闭时先退场/回缩，再销毁源帧引用）。
    3. **Liquid Glass 柔和滚动边缘模糊/渐隐**：在可滚动聊天时间线、频道侧边栏、弹窗/抽屉及横向滚动条带上对齐 `scrollEdgeEffectStyle(.soft)`（`MumboScrollEdgeEffectModifier` / `View.mumboScrollEdgeEffect`），并通过 `hasContent` 门控确保空态保持干净。
    4. **Live Photo 内联播放与 HDR 回退（目标对齐项，`#590`–`#594`）**：桌面/Web 悬停或移动端长按内联播放 Live Photo 动态画面，在硬件或解码不支持 HDR 时平滑回退为 SDR 色调映射渲染。
    5. **外壳交互、手势、徽章与对比度令牌**：
       - 侧边栏下拉显示 / 上推隐藏搜索框，带 `0.28s` 切换冷却、拉动显示/收起阈值（`28.0pt` / `18.0pt`），并隐藏或使用覆盖式滚动条，避免动画期间闪烁或挤压频道行。
       - 同心三键工具栏胶囊（通话中顺序为 `Deafen | Mute | Leave`；`pillHeight = 36pt`、`pillRadius = 18pt`、`buttonSlotWidth = 36pt`，挂断键为无底色纯红 `phone.down.fill` 图标）。
       - 起点锁存（start-point-latched）的横向滑动时间戳，与照片堆叠交互及整泡可选文本/超链接彻底解冲突。
       - 红色圆形未读数徽章（`minWidth/minHeight = 18pt`，`< 10` 水平内边距 `0pt`，`>= 10` 为 `5pt`，上限 `99+`）。
       - 可点击发送者头部胶囊打开用户资料检视器 popover/sheet。
       - 浅/深色高对比度自身标识强调色（Dark：青色 cyan；Light：深蓝 `rgb(0.0, 0.44, 0.72)` / `#0070B8`）。
  - **仅允许以下 5 项狭义系统壳层例外**：
    1. 系统窗口标题栏与最小化/最大化/关闭按钮
    2. 系统托盘 / 菜单栏宿主
    3. Android Foreground Service 持续通知
    4. 系统运行时权限弹窗
    5. 系统标准快捷键修饰键（`Ctrl` vs `Cmd`）
  - **继续严守原生 SDK 边界（[ADR-0002](adr/0002-native-client-sdks.md)）**：复刻上述能力不放宽技术栈限制，严禁引入 Electron、Flutter、React Native 或 WebView 套壳。

### Cross-Platform Native Liquid Glass Material Strategy & Scroll-Performance Red Line / 跨端原生液态玻璃材质策略与滚动性能红线

Canonical material tokens, static-vs-scrolling surface classifications, graceful fallback rules, and platform mappings are maintained in [`docs/ui-reference/liquid-glass-materials/README.md`](ui-reference/liquid-glass-materials/README.md).

- **EN:**
  - **Approved per-platform native-SDK helper libraries & rendering strategies:**
    - **Apple (`clients/apple/`):** SwiftUI `.glassEffect` (macOS 26+ / iOS 26+ with Swift `>= 6.2`) via `PlatformTypes.swift` (`GlassEffectModifier`, `RedGlassCapsuleModifier`, `TintedGlassRowModifier`, `ClearGlassModifier`, `MumboScrollEdgeEffectModifier`), falling back cleanly to `.regularMaterial` / `.ultraThinMaterial` on macOS 14–25 / iOS 17–25 (and unmodified native scroll containers for `MumboScrollEdgeEffectModifier`).
    - **Android (`clients/android/`):** `io.github.feice11:mochi-compose` (Apache-2.0, Maven Central; native Kotlin/Compose) delivering AGSL `RuntimeShader` refractive glass, G2 continuous corners, and iOS-matched spring physics on API 33+; graceful non-shader translucent fallback on `Android < API 33` (`minSdk 24`–`32`) and reduced-motion/transparency states.
    - **Windows (`clients/windows/`):** WinUI 3 `XamlCompositionBrushBase` + Win2D `LiquidGlassBrush` custom composition effect brush; graceful fallback to native Acrylic / layered translucent tinted brush under Windows reduced transparency, low-power/battery-saver mode, or unsupported composition environments.
    - **Linux (`clients/linux/`):** GTK4 / GSK `gsk::PathBuilder` G2 continuous squircle + `gsk::BlurNode` native scene-graph rendering. Deprecated `GskGLShader` and heavy `wgpu` rendering backends are **explicitly banned** in the GTK4 UI layer; gracefully degrade to flat translucent CSS surfaces on software renderers (e.g., `llvmpipe` / Cairo fallback) or reduced-transparency/motion preferences.
    - **Web (`clients/web/`):** Zero-CDN inline SVG `feDisplacementMap` refraction filter layered with CSS `backdrop-filter` / `-webkit-backdrop-filter`, building on existing `--glass-bg`, `--glass-bg-elevated`, `--glass-blur`, and `--chat-glass-blur` tokens in `clients/web/src/styles/theme.css`. Degrade cleanly on `prefers-reduced-motion`, `prefers-reduced-transparency`, mobile Safari, and engines lacking full SVG filter `backdrop-filter: url(#...)` displacement.
  - **Mandatory Scroll-Performance Red Line:**
    - **Static floating chrome ONLY (heavy refractive/blur shaders allowed):**
      1. Top concentric 3-button toolbar pill (`Deafen | Mute | Leave`)
      2. Floating composer capsule and embedded circular icon/send controls
      3. Popovers, sheets, dialogs, and modal/overlay panels (e.g., profile inspector, channel picker, Quick Look frame chrome)
      4. Scroll-edge soft blur/fade overlays (`mumboScrollEdgeEffect` parity)
      5. Photo Stack floating badges and controls (`1 / N` counter capsule, `Stack ↔ Grid` pill, hover chevrons)
    - **Scrolling rows & items (heavy refractive/blur shaders FORBIDDEN):** Heavy refractive/blur shaders MUST **NEVER** be applied per-item on scrolling message rows or channel-tree rows — including per-bubble or per-row live `backdrop-filter`, AGSL `RuntimeShader`, Win2D refractive effect brushes, or `gsk::BlurNode` instances inside virtualized scrolling lists. Use flat/tinted scroll-safe surfaces with hairline borders instead.
    - **Mandatory graceful degradation:** Older OS versions (`Android < API 33`, macOS/iOS `< 26`), Windows reduced transparency / low power, Linux software renderers (`llvmpipe` / Cairo), and Web `prefers-reduced-motion` / `prefers-reduced-transparency` / mobile Safari MUST fall back cleanly with intact contrast, legible text, and zero broken surfaces.
  - **Native-First SDK boundary ([ADR-0002](adr/0002-native-client-sdks.md)) strictly preserved:** Approved material libraries and rendering primitives operate strictly inside each platform's native UI SDK — zero Electron, Flutter, React Native, or WebView shells, and zero external CDN dependencies on Web.
- **ZH:**
  - **各平台获批原生 SDK 辅助库与渲染策略**：
    - **Apple（`clients/apple/`）：** 通过 `PlatformTypes.swift`（`GlassEffectModifier`、`RedGlassCapsuleModifier`、`TintedGlassRowModifier`、`ClearGlassModifier`、`MumboScrollEdgeEffectModifier`）在 macOS 26+ / iOS 26+（Swift `>= 6.2`）使用 SwiftUI `.glassEffect`；在 macOS 14–25 / iOS 17–25 平滑回退至 `.regularMaterial` / `.ultraThinMaterial`（`MumboScrollEdgeEffectModifier` 回退为未修改的原生滚动容器）。
    - **Android（`clients/android/`）：** 使用 `io.github.feice11:mochi-compose`（Apache-2.0，Maven Central；原生 Kotlin/Compose），在 API 33+ 提供 AGSL `RuntimeShader` 折射玻璃、G2 连续圆角与对齐 iOS 的弹簧物理；在 `Android < API 33`（`minSdk 24`–`32`）及减弱动态效果/降低透明度状态下优雅回退至无着色器半透明材质。
    - **Windows（`clients/windows/`）：** 使用 WinUI 3 `XamlCompositionBrushBase` + Win2D `LiquidGlassBrush` 自定义合成效果画刷；在 Windows 降低透明度、省电/低功耗模式或不支持合成效果的环境中，优雅回退至原生 Acrylic / 分层半透明着色画刷。
    - **Linux（`clients/linux/`）：** 使用 GTK4 / GSK `gsk::PathBuilder` 绘制 G2 连续超椭圆圆角并配合 `gsk::BlurNode` 原生场景图渲染。在 GTK4 UI 层**明确禁用**已弃用的 `GskGLShader` 与沉重的 `wgpu` 渲染后端；在软件渲染器（如 `llvmpipe` / Cairo 回退）或降低透明度/减弱动态效果偏好下优雅降级为扁平半透明 CSS 表面。
    - **Web（`clients/web/`）：** 使用零 CDN 内联 SVG `feDisplacementMap` 折射滤镜叠加 CSS `backdrop-filter` / `-webkit-backdrop-filter`（基于 `clients/web/src/styles/theme.css` 现有的 `--glass-bg`、`--glass-bg-elevated`、`--glass-blur`、`--chat-glass-blur` 令牌）。在 `prefers-reduced-motion`、`prefers-reduced-transparency`、移动端 Safari 以及不支持完整 `backdrop-filter: url(#...)` SVG 位移滤镜的引擎上干净降级。
  - **强制滚动性能红线**：
    - **仅限静态悬浮外壳（允许使用重度折射/模糊着色器）**：
      1. 顶部同心三键工具栏胶囊（`Deafen | Mute | Leave`）
      2. 底部悬浮输入胶囊与内嵌圆形图标/发送按钮
      3. 浮层气泡框、抽屉、弹窗与模态面板（如用户资料检视器、频道选择器、Quick Look 外框）
      4. 滚动边缘柔和模糊/渐隐覆盖层（`mumboScrollEdgeEffect` 对齐项）
      5. 照片堆叠悬浮徽章与控件（`1 / N` 计数胶囊、`Stack ↔ Grid` 药丸、悬停切换箭头）
    - **滚动列表行/条目（严禁使用重度折射/模糊着色器）**：**严禁**在虚拟化滚动列表内的消息行或频道树行上逐项挂载重度折射/模糊着色器——包括逐气泡或逐行的实时 `backdrop-filter`、AGSL `RuntimeShader`、Win2D 折射效果画刷或 `gsk::BlurNode` 实例。滚动行必须改用扁平/轻着色的滚动安全表面并搭配细线描边。
    - **强制优雅降级**：旧版系统（`Android < API 33`、macOS/iOS `< 26`）、Windows 降低透明度/低功耗、Linux 软件渲染器（`llvmpipe` / Cairo）以及 Web `prefers-reduced-motion` / `prefers-reduced-transparency` / 移动端 Safari 必须干净回退，确保表面无破损、文本清晰可读、对比度不退化。
  - **严守原生 SDK 边界（[ADR-0002](adr/0002-native-client-sdks.md)）**：所有获批材质库与渲染原语均须严格运行在各平台原生 UI SDK 内——禁止引入 Electron、Flutter、React Native 或 WebView 套壳，Web 端禁止引入外部 CDN 依赖。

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
    1. **Screenshots (`screenshots/`):** Clean Light & Dark captures across key form factors (compact mobile, tablet/desktop split or window) and states (empty, active/connected, disabled/muted, error/stale). Use **synthetic demo data only** (zero personal credentials, private hostnames, or PII). Optimize PNG dimensions and file size to keep the repository lightweight. For canonical macOS Liquid Glass reference baselines, **MUST** capture from a focused active-key window (`NSApp.isActive && window.isKeyWindow`) via real WindowServer composition (`screencapture -x -o -l <windowID>` or `SCScreenshotManager`) — see [macOS Active/Key-Window Capture Rule for Liquid Glass Reference Screenshots](#macos-activekey-window-capture-rule-for-liquid-glass-reference-screenshots--macos-液态玻璃参考截图的前台激活与焦点窗口强制规范) below — **and** strictly from the real `MumboApp` executable's production SwiftUI scenes (never dummy showcase layouts or detached `.borderless` subviews) — see [Real Production App Scene Capture Rule for macOS ui-reference Baselines](#real-production-app-scene-capture-rule-for-macos-ui-reference-baselines--macos-参考截图必须源自真实-mumboapp-生产场景的强制规范) below.
    2. **Layout Metrics & Design Tokens:** Exact corner radii, padding/spacing, row heights, font sizes/weights, glass/blur/material layering & shadow parameters, semantic colors, and responsive width breakpoints.
    3. **Interaction & State Logic:** Navigation hierarchy, state transitions, animation/haptic cadence, edge cases (long-name truncation, focus loss, disconnected/stale handling, scroll thresholds), and accessibility labels.
- **ZH:**
  - Apple 端完成并验证后、在向其他平台复刻**之前**，必须将视觉效果与交互逻辑归档到 `docs/ui-reference/`（基线页面更新 [`docs/ui-reference/neomumble/`](ui-reference/neomumble/README.md)，新功能新建 `docs/ui-reference/<feature-slug>/`）：
    1. **截图归档（`screenshots/`）**：保存浅色与深色模式下的关键形态截图（移动端紧凑视图、平板/桌面分栏或主窗口）及核心状态（空态、连接/激活态、闭麦/禁用态、错误/陈旧态）。**严禁**包含真实凭据、私有地址或个人数据，仅可使用合成演示数据；PNG 需做尺寸与体积优化。规范级 macOS 液态玻璃参考基线**必须**来自前台激活且获得焦点的窗口（`NSApp.isActive && window.isKeyWindow`）并经真实 WindowServer 合成截图（`screencapture -x -o -l <windowID>` 或 `SCScreenshotManager`）——详见下方 [macOS 液态玻璃参考截图的前台激活与焦点窗口强制规范](#macos-activekey-window-capture-rule-for-liquid-glass-reference-screenshots--macos-液态玻璃参考截图的前台激活与焦点窗口强制规范)——**且必须**直接源自真实 `MumboApp` 可执行文件的生产 SwiftUI 场景（严禁假展示布局或脱离主应用壳层的 `.borderless` 子视图截图）——详见下方 [macOS 参考截图必须源自真实 MumboApp 生产场景的强制规范](#real-production-app-scene-capture-rule-for-macos-ui-reference-baselines--macos-参考截图必须源自真实-mumboapp-生产场景的强制规范)。
    2. **布局尺寸与设计令牌**：精确记录圆角、内边距/间距、行高、字号/字重、玻璃/模糊材质层次与阴影参数、语义色以及响应式宽度阈值。
    3. **交互与状态逻辑**：记录导航层级、状态流转、动效/触觉反馈节奏、边界行为（长名称省略、失焦处理、断连/陈旧态、滚动阈值）与无障碍语义标签。

### macOS Active/Key-Window Capture Rule for Liquid Glass Reference Screenshots / macOS 液态玻璃参考截图的前台激活与焦点窗口强制规范

- **EN:**
  - **Why focus state matters on macOS:** On macOS (especially macOS 26+ Liquid Glass and AppKit/SwiftUI translucent materials), rendering depends directly on `controlActiveState`, `NSApp.isActive`, and `NSWindow.isKeyWindow`. An **active key window** renders true refractive `.glassEffect` translucency, bright rim/specular highlights, saturated semantic tints, and crisp focus indicators; an **inactive, unfocused, or offscreen** window downgrades glass and vibrancy into flat, muted, desaturated gray chrome that misrepresents foreground runtime appearance and corrupts cross-platform replication targets.
  - **Mandatory active-key precondition:** Before capturing any canonical macOS baseline under `docs/ui-reference/`, **MUST** ensure `NSApp.isActive && window.isKeyWindow`:
    1. Host the view in a focusable `NSWindow` (e.g., `.titled` style mask, or a subclass overriding `canBecomeKey == true` and `canBecomeMain == true`).
    2. Activate the application (`NSApp.activate`), call `window.makeKeyAndOrderFront(nil)`, and let WindowServer settle across run-loop ticks.
    3. Verify/assert `NSApp.isActive && window.isKeyWindow` immediately before taking the screenshot.
  - **Mandatory WindowServer composition:** Capture strictly via real WindowServer composition using `/usr/sbin/screencapture -x -o -l <windowID>` or `SCScreenshotManager` (ScreenCaptureKit).
  - **Forbidden for canonical macOS baselines:**
    - Unfocused or background windows (`!NSApp.isActive || !window.isKeyWindow`).
    - Non-focusable default `.borderless` `NSWindow` instances (which default to `canBecomeKey == false` and `canBecomeMain == false` in AppKit).
    - Offscreen `NSView.cacheDisplay(in:to:)` or SwiftUI `ImageRenderer` captures. (*Note:* `ImageRenderer` and `cacheDisplay` remain permitted solely for non-visual offline unit/smoke assertions such as `XCTAssertNotNil(renderer.cgImage)` that do not emit canonical `docs/ui-reference/` PNGs.)
  - **Narrow comparison exception (`*-unfocused-*`):** Unfocused or inactive captures are permitted **only** when explicitly documenting inactive-state behavior, and MUST be named with `*-unfocused-*` (e.g., `foo-light-unfocused-bar.png` or `foo-unfocused-dark.png`) alongside a corresponding focused active-key baseline.
  - **Capture provenance & no silent fallback:** Every `docs/ui-reference/<feature-slug>/README.md` archiving macOS captures MUST record capture provenance: macOS version, active/key assertion status (`NSApp.isActive && window.isKeyWindow`), and capture method (`screencapture -x -o -l <windowID>` vs. `SCScreenshotManager`). Silent fallback to offscreen `cacheDisplay` when WindowServer capture fails or returns an empty/tiny PNG is **forbidden** — fail loudly with a clear error instead.
- **ZH:**
  - **为何 macOS 焦点状态至关重要**：在 macOS（尤其是 macOS 26+ Liquid Glass 及 AppKit/SwiftUI 半透明材质）上，渲染效果直接取决于 `controlActiveState`、`NSApp.isActive` 与 `NSWindow.isKeyWindow`。**前台激活且获得焦点的窗口**才会呈现真实的 `.glassEffect` 折射通透感、明亮边缘高光、饱满的语义着色与清晰焦点指示；**未激活、失焦或离屏**窗口会将玻璃与 vibrancy 降级为扁平、暗淡、低饱和度的灰暗外壳，严重偏离用户实际前台观感并误导跨端复刻基准。
  - **强制前台焦点前置条件**：在采集任何归档至 `docs/ui-reference/` 的规范级 macOS 基线截图前，**必须**确保 `NSApp.isActive && window.isKeyWindow`：
    1. 使用可获得焦点的 `NSWindow`（如 `.titled` 样式，或重写 `canBecomeKey == true` 与 `canBecomeMain == true` 的子类）承载视图。
    2. 激活应用（`NSApp.activate`），调用 `window.makeKeyAndOrderFront(nil)`，并让 WindowServer 跨 run-loop 周期完成合成稳定。
    3. 在执行截图前紧接校验/断言 `NSApp.isActive && window.isKeyWindow`。
  - **强制真实 WindowServer 合成**：截图必须通过真实 WindowServer 合成路径采集，即 `/usr/sbin/screencapture -x -o -l <windowID>` 或 `SCScreenshotManager`（ScreenCaptureKit）。
  - **规范级 macOS 基线明令禁止**：
    - 未聚焦或后台窗口（`!NSApp.isActive || !window.isKeyWindow`）。
    - 默认不可获得焦点的 `.borderless` `NSWindow` 实例（AppKit 中默认 `canBecomeKey == false` 且 `canBecomeMain == false`）。
    - 离屏 `NSView.cacheDisplay(in:to:)` 或 SwiftUI `ImageRenderer` 渲染导出。（*说明：*`ImageRenderer` 与 `cacheDisplay` 仍允许仅用于不产出 `docs/ui-reference/` 规范 PNG 的离线非视觉单元/冒烟断言，例如 `XCTAssertNotNil(renderer.cgImage)`。）
  - **狭义对比例外（`*-unfocused-*`）**：仅当需要显式记录失焦/非激活态表现时允许采集失焦截图，且文件名**必须**包含 `*-unfocused-*` 标识（例如 `foo-light-unfocused-bar.png` 或 `foo-unfocused-dark.png`），并同时附带对应的前台焦点基线截图。
  - **采集溯源与禁止静默回退**：所有归档 macOS 截图的 `docs/ui-reference/<feature-slug>/README.md` 都**必须**记录采集溯源信息：macOS 版本、前台/焦点断言状态（`NSApp.isActive && window.isKeyWindow`）及采集方式（`screencapture -x -o -l <windowID>` 或 `SCScreenshotManager`）。当 WindowServer 截图失败或输出过小/空 PNG 时，**严禁**静默回退到离屏 `cacheDisplay`——必须显式报错失败。

### Real Production App Scene Capture Rule for macOS ui-reference Baselines / macOS 参考截图必须源自真实 MumboApp 生产场景的强制规范

- **EN:**
  - **Why real production scenes matter:** Focused active-key WindowServer capture guarantees authentic composition *of* the window, while this rule guarantees authenticity *inside* the window. Dummy showcase layouts and detached subviews silently diverge from the shipped app — omitting real `NavigationSplitView` chrome, toolbar placement, Liquid Glass layering, sheet/popover presentation, window vibrancy, and keyboard/focus rings — which misleads cross-platform replication on Android, Windows, Linux, and Web.
  - **FORBIDDEN for full-screen / window / sheet / Settings / Mixer `docs/ui-reference/` baselines:**
    - Dummy or throwaway SwiftUI showcase apps.
    - Hand-assembled fake `VStack` / `HStack` layouts mimicking app chrome, sidebars, toolbars, or window headers.
    - Detached `.borderless` `NSWindow` subview captures outside the real `MumboApp` scene graph.
  - **MANDATORY capture path:**
    - Launch the **real `MumboApp` executable** via a staged `.app` bundle with a complete `Contents/Info.plist` (`DTPlatformName=macosx`, `DTPlatformVersion`, `DTSDKName=macosx<ver>`, `DTSDKBuild`) and normalized `LC_BUILD_VERSION.sdk >= 26.0` on macOS 26+ (via `scripts/capture-macos-ui-reference.sh`; never launch a bare unbundled Mach-O with stale `sdk 14.0`, which causes AppKit to fall back to macOS 14 window chrome and traffic lights), running its real production SwiftUI scenes:
      - `WindowGroup("Mumbo")` → `MumboWorkspaceView` (`clients/apple/Sources/MumboApp/MumboApp.swift:47-53`, `clients/apple/Sources/MumboUI/MumboRootView.swift:291`)
      - `Settings { PreferencesView(...) }` (`clients/apple/Sources/MumboApp/MumboApp.swift:160-169`)
      - `Window("Audio Plugin Mixer", id: MumboWindowID.audioMixer)` (`clients/apple/Sources/MumboApp/MumboApp.swift:148-156`)
      - Real `.sheet` / `.popover` / `QLPreviewPanel` presentations attached to those production scenes
    - Seed with **100% synthetic data** (`MockVoiceTransport` at `clients/apple/Sources/MumboCore/VoiceTransport.swift:710` + in-memory `MumboSessionStore`, zero real credentials, PII, or private hostnames).
    - Satisfy the active/key-window precondition above (`NSApp.isActive && window.isKeyWindow`) and capture via real WindowServer composition (`/usr/sbin/screencapture -x -o -l <windowNumber>` or `SCScreenshotManager`), with zero silent `cacheDisplay` / `ImageRenderer` fallback.
  - **Narrow exception (`*-component-matrix-*`):** Explicit `*-component-matrix-*` micro-state comparison images are permitted **only** when they embed unmodified production SwiftUI components to compare isolated micro-states side by side. They **MUST NEVER** replace full-window screen baselines.
  - **Required provenance in `docs/ui-reference/<slug>/README.md`:** In addition to the `#747` fields (macOS version, `NSApp.isActive && window.isKeyWindow` assertion status, and capture method), every `docs/ui-reference/<slug>/README.md` archiving macOS captures **MUST** record:
    - Exact **real `MumboApp` scene name** (e.g., `WindowGroup("Mumbo") / MumboWorkspaceView`, `Settings { PreferencesView }`, `Window("Audio Plugin Mixer")`, or attached `.sheet`/`.popover`/`QLPreviewPanel`).
    - Exact **reproducible command** (`scripts/capture-macos-ui-reference.sh --scenario <id>`, canonical command convention introduced by the companion Apple capture-mode task).
    - **Staged bundle & SDK provenance** logged to `stderr` before launch: `host_macos`, `linked_sdk` (`LC_BUILD_VERSION.sdk >= 26.0` on macOS 26+), `sdk_build`, and `bundle_path`.
  - **Historical root-cause examples (read-only audit citations from baseline `32ceedb`):**
    - `clients/apple/Tests/MumboUITests/MacReferenceScreenshotHarness.swift:91` — default `styleMask: NSWindow.StyleMask = [.borderless]` encourages detached standalone subview windows instead of real production app windows.
    - `clients/apple/Tests/MumboUITests/MessageActionsUITests.swift:170-239` — hand-assembled fake `statesShowcase` `VStack` mimicking message-action sections (and lines `157-168` capture a detached `MessagesView` without the real `MumboApp` shell/chrome).
    - `clients/apple/Tests/MumboUITests/LiveStageAndGoLiveViewTests.swift:210-299` — captures detached `LiveStageView` and `GoLiveSheetView` instances directly instead of presenting them inside real `MumboApp` windows/sheets.
    - `docs/ui-reference/neomumble-chrome-v3/README.md:17` — at baseline `32ceedb`, documented mirrored sidebar tokens rendered via offscreen `NSHostingView.cacheDisplay` rather than capturing the real `MumboApp` window (subsequently recaptured in focused state by `#784`).
- **ZH:**
  - **为何必须源自真实生产场景**：前台焦点 WindowServer 截图规范确保了窗口**外部合成**的真实性，本规范则确保窗口**内部内容**的真实性。假展示布局与脱离主应用的孤立子视图会悄然偏离真实发布应用——缺失真实的 `NavigationSplitView` 壳层、工具栏排布、Liquid Glass 分层、sheet/popover 弹出形态、窗口 vibrancy 与键盘/焦点环——从而误导 Android、Windows、Linux 与 Web 的跨端复刻基准。
  - **全屏 / 主窗口 / Sheet / Settings / Mixer 规范级 `docs/ui-reference/` 基线明令禁止**：
    - 虚假或一次性的 SwiftUI 展示 App（dummy showcase apps）。
    - 手工拼装、模仿应用壳层/侧边栏/工具栏/窗口标题栏的假 `VStack` / `HStack` 布局。
    - 脱离真实 `MumboApp` 场景图的 `.borderless` `NSWindow` 孤立子视图截图。
  - **强制采集路径**：
    - 通过暂存 `.app` bundle 启动**真实的 `MumboApp` 可执行文件**，bundle 必须包含完整 `Contents/Info.plist`（`DTPlatformName=macosx`、`DTPlatformVersion`、`DTSDKName=macosx<ver>`、`DTSDKBuild`）且在 macOS 26+ 上将 `LC_BUILD_VERSION.sdk` 归一化为 `>= 26.0`（统一经 `scripts/capture-macos-ui-reference.sh` 启动，严禁直接启动无 bundle 且 `sdk` 停留在 `14.0` 的裸 Mach-O 二进制，以免 AppKit 回退至 macOS 14 窗口外壳与交通灯），并运行其真实生产 SwiftUI 场景：
      - `WindowGroup("Mumbo")` → `MumboWorkspaceView`（`clients/apple/Sources/MumboApp/MumboApp.swift:47-53`，`clients/apple/Sources/MumboUI/MumboRootView.swift:291`）
      - `Settings { PreferencesView(...) }`（`clients/apple/Sources/MumboApp/MumboApp.swift:160-169`）
      - `Window("Audio Plugin Mixer", id: MumboWindowID.audioMixer)`（`clients/apple/Sources/MumboApp/MumboApp.swift:148-156`）
      - 挂载在上述生产场景中的真实 `.sheet` / `.popover` / `QLPreviewPanel` 呈现界面
    - 使用 **100% 合成数据** 注入（`clients/apple/Sources/MumboCore/VoiceTransport.swift:710` 的 `MockVoiceTransport` + 内存版 `MumboSessionStore`，严禁真实凭据、个人隐私信息或私有主机名）。
    - 严格满足上方前台焦点窗口前置条件（`NSApp.isActive && window.isKeyWindow`）并通过真实 WindowServer 合成采集（`/usr/sbin/screencapture -x -o -l <windowNumber>` 或 `SCScreenshotManager`），严禁静默回退至 `cacheDisplay` / `ImageRenderer`。
  - **狭义例外（`*-component-matrix-*`）**：仅当需要并排对比孤立微状态且内部嵌入**未经修改的真实生产 SwiftUI 组件**时，才允许使用显式命名的 `*-component-matrix-*` 对比图；此类图片**绝不得**替代完整窗口页面基线。
  - **`docs/ui-reference/<slug>/README.md` 强制溯源字段**：除 `#747` 要求的 macOS 版本、`NSApp.isActive && window.isKeyWindow` 断言状态与采集方式外，所有归档 macOS 截图的 `docs/ui-reference/<slug>/README.md` 还**必须**记录：
    - 精确的**真实 `MumboApp` 场景名**（如 `WindowGroup("Mumbo") / MumboWorkspaceView`、`Settings { PreferencesView }`、`Window("Audio Plugin Mixer")` 或所挂载的 `.sheet`/`.popover`/`QLPreviewPanel`）。
    - 精确的**可复现命令**（`scripts/capture-macos-ui-reference.sh --scenario <id>`，此为配套 Apple 采集模式任务引入的规范命令约定）。
    - 启动前打印至 `stderr` 的 **bundle 与 SDK 溯源字段**：`host_macos`、`linked_sdk`（macOS 26+ 上 `LC_BUILD_VERSION.sdk >= 26.0`）、`sdk_build`、`bundle_path`。
  - **历史根因示例（基于基线 `32ceedb` 的只读审计引用）**：
    - `clients/apple/Tests/MumboUITests/MacReferenceScreenshotHarness.swift:91` — 默认 `styleMask: NSWindow.StyleMask = [.borderless]` 导致孤立子视图窗口取代真实生产应用窗口。
    - `clients/apple/Tests/MumboUITests/MessageActionsUITests.swift:170-239` — 手工拼装假 `statesShowcase` `VStack` 模仿消息操作区（第 `157-168` 行亦直接截取脱离 `MumboApp` 外壳的 `MessagesView`）。
    - `clients/apple/Tests/MumboUITests/LiveStageAndGoLiveViewTests.swift:210-299` — 直接截取孤立的 `LiveStageView` 与 `GoLiveSheetView` 实例，未在真实 `MumboApp` 窗口/sheet 中呈现。
    - `docs/ui-reference/neomumble-chrome-v3/README.md:17` — 在 `32ceedb` 基线时记录了通过离屏 `NSHostingView.cacheDisplay` 渲染镜像侧边栏令牌（后续已在 `#784` 中以焦点态重新采集）。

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
- [ ] Canonical macOS Liquid Glass reference screenshots under `docs/ui-reference/` were captured from a focused active-key window (`NSApp.isActive && window.isKeyWindow`) via `screencapture -x -o -l <windowID>` or `SCScreenshotManager`, with capture provenance recorded and zero silent offscreen `cacheDisplay` / `ImageRenderer` fallbacks (unless explicitly labeled `*-unfocused-*` comparison shots alongside a focused baseline).
- [ ] Canonical macOS full-screen / window / sheet / Settings / Mixer baselines under `docs/ui-reference/` come strictly from the real `MumboApp` executable's production scenes (`WindowGroup("Mumbo")` / `MumboWorkspaceView`, `Settings { PreferencesView }`, `Window("Audio Plugin Mixer")`, real `.sheet`/`.popover`/`QLPreviewPanel`) launched via a staged `.app` bundle with `Contents/Info.plist` and normalized `LC_BUILD_VERSION.sdk >= 26.0` on macOS 26+ (via `scripts/capture-macos-ui-reference.sh`), seeded with 100% synthetic data (`MockVoiceTransport` + in-memory `MumboSessionStore`) — zero dummy showcase apps, hand-assembled fake `VStack`/`HStack` chrome, bare unbundled `sdk 14.0` launches, or detached `.borderless` subview captures (only explicit `*-component-matrix-*` unmodified-component micro-state sheets allowed, never replacing full-window baselines) — and `docs/ui-reference/<slug>/README.md` records exact scene name, reproducible command (`scripts/capture-macos-ui-reference.sh --scenario <id>`), and bundle/SDK provenance (`host_macos`, `linked_sdk`, `sdk_build`, `bundle_path`).
- [ ] Non-Apple implementation faithfully replicates the Apple reference using the platform's native UI SDK (no Electron/Flutter/React Native/WebView).
- [ ] Apple-native interactive capabilities required by the mandate are replicated natively (no skipped `"OS-only"` features, or linked tracking Issue if intentionally out of scope for a single PR).
- [ ] Scroll-edge soft blur/fade, Spacebar Quick Look sizing/zoom, Photo Stack flipping/context menu, Live Photo/HDR fallback, pull-to-reveal sidebar search, and contrast-safe self-ID accent match [`docs/ui-reference/apple-native-parity/README.md`](ui-reference/apple-native-parity/README.md).
- [ ] Liquid Glass refractive/blur shaders are restricted strictly to static floating chrome (zero per-item shaders on scrolling message/channel rows), use only approved native-SDK primitives with graceful fallbacks, and follow [`docs/ui-reference/liquid-glass-materials/README.md`](ui-reference/liquid-glass-materials/README.md).
- [ ] Only the 5 narrow OS-level chrome exceptions (window titlebar/min-max-close, system tray/menu bar, Android ongoing notification, OS permission dialogs, `Ctrl` vs `Cmd`) deviate from the Apple benchmark, and each is explicitly documented in the PR.
