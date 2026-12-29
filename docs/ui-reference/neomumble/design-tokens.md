# NeoMumble Design Tokens & Layout Metrics

> Source baseline: `HOTXIANG/mumble-iphoneos` SwiftUI layer (`Source/Classes/SwiftUI/`), reconciled against Mumbo `origin/main` @ `af0787d4` and focused active key-window macOS 27.3.1 captures (`#746` / `#787` / PR `#942`).
>
> Cross-references: [`liquid-glass-materials/README.md`](../liquid-glass-materials/README.md) (recalibrated 8-dimension deltas & Scroll-Performance Red Line), [`focused-apple-visual-audit/README.md`](../focused-apple-visual-audit/README.md) (9-screen PASS/FAIL audit matrix), [`apple-native-parity/README.md`](../apple-native-parity/README.md).
>
> 本文提取自 NeoMumble 源码，作为 Mumbo 以 Apple 平台为基准的视觉与交互参考（详见 [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md)）。所有非 Apple 原生端（`android`、`windows`、`linux`、`web`）须在各自原生 UI SDK 下**模仿并复刻 Apple 端的视觉效果、材质层次、间距比例、语义色与交互逻辑**，而非退回为各自平台的默认视觉风格（仅系统级窗口控制/托盘/通知等 OS 壳层按平台惯例适配）。

---

## 1. Liquid Glass & Material Modifiers

源码：`clients/apple/Sources/MumboUI/PlatformTypes.swift`（对标 `Source/Classes/SwiftUI/PlatformTypes.swift`）

| Modifier | OS 26+ (Liquid Glass) | Fallback (iOS 17–25 / macOS 14–25) | Light / Dark 阴影、Tint 与 Active-Window 差异 | 默认圆角 |
| --- | --- | --- | --- | --- |
| `GlassEffectModifier` (`:335-378`) | `.glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))` | `.background(.regularMaterial, in: RoundedRectangle(cornerRadius:))` + `1 pt` `primary @ 0.08` 描边 | Light: shadow `black@0.10 r=8 y=3`（fb `0.08 r=6 y=2`）；Dark: 无中性阴影（实测 `#942` Welcome 卡片底边 `Δ=0.0`，顶缘 `#6d6d6d` 亮边 `Δ+49`）。焦点窗口呈现清晰 `#ffffff` / `~white@0.24` 顶缘高光与实时折射；失焦/被 `.sheet` 覆盖时退暗约 `17–20%`。 | `12pt`（Welcome 卡片 `27pt`，Toast `24pt`） |
| `RedGlassCapsuleModifier` (`:382-415`) | `.glassEffect(.regular.tint(.red.opacity(0.5)).interactive(), in: Capsule())` | `.background(.red.opacity(0.6), in: Capsule())` | Light: shadow `black@0.10 r=7 y=2`（fb `0.08 r=5 y=2`）；Dark: 无中性阴影。焦点窗口保留饱满红色语义着色（区别于标题栏无底色纯红挂断图标 `#f32e31` L / `#ff7272` D）；被模态遮罩覆盖时饱和度大幅回落。 | `Capsule` |
| `TintedGlassRowModifier` (`:419-481`) | `.regular.tint(isHighlighted ? highlightTint : .clear).interactive()`（`PlatformTypes.swift:449-450`；修正旧文误写 `.clear.interactive().tint(...)`） | 高亮: `highlightColor@0.16`(L) / `0.15`(D)；常规: `black@0.05`(L) / `.clear`(D) | 高亮 tint: `highlightColor@0.28`(L) / `0.50`(D)（`:442-444`）；Light shadow `black@0.08/0.06 r=4 y=1`（fb `0.07/0.05 r=3 y=1`），Dark 无阴影。`#942` 焦点实测 `#Studio A`：`#aed3f4` (`sat 28.7%`, L) / `#246ba1` (`sat 77.6%`, D) 搭配清晰顶缘高光；`Go Live` sheet 遮罩后退暗至 `#a7b6c3` / `#1e3a4f`。注：非 Apple 端虚拟滚动行须遵守 Tier 3（禁止逐行实时着色器）。 | iOS `13pt` / macOS `12pt` |
| `ClearGlassModifier` (`:485-552`) | `.glassEffect(.regular.tint(subtleTint).interactive(), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))` | `.ultraThinMaterial` + Light `black@0.05` 叠层 | Light tint: `lightTintOpacity: 0.12`（`:498`），shadow `black@0.10 r=7 y=2`（fb `× 0.8, r-2`）；Dark tint `.clear`、无中性阴影，靠 `0.75 pt` 亮边区分层次。焦点态卡片在 Light 下可见明显软阴影衰减（Welcome 卡片底 `Δ-35 → -17`）。 | `12pt`（Favourite 行 iOS `27pt` / macOS `18pt`） |
| `ChannelTopScrollEdgeModifier` / `MumboScrollEdgeEffectModifier` (`:249-330`) | 内容滚入顶栏下方时才显示 `.scrollEdgeEffectStyle(.soft/.hard/.automatic, for: edges).scrollEdgeEffectHidden(isHidden, for: edges)`（`hasContent` 门控） | 返回未修改的原生滚动容器（no-op） | 避免静止/空态列表出现多余模糊条；Preferences / Chat 滚动至顶栏下方时呈现柔和渐隐磨砂 | — |

**SwiftUI 跨 SDK 编译提示**：在较低 Xcode/SDK 下需用 `#if compiler(>=6.2)` 或 `#available(iOS 26.0, macOS 26.0, *)` 守卫 Liquid Glass API。

---

## 2. Brand Logos & Glow Pairing

源码：`Source/Classes/SwiftUI/WelcomeView.swift`、`Source/Classes/SwiftUI/MumbleUIComponents.swift`

| 场景 | Dark Mode 资源 | Light Mode 资源 | 阴影 / 光晕参数 |
| --- | --- | --- | --- |
| `WelcomeView` 主 Logo | `assets/logo-dark-glass.png` | `assets/logo-purple-glass.png` | 块阴影 `black@0.22 r=14 y=6`；双层光晕 Light `rgb(0.55, 0.50, 1.0)@0.16 r=7` / Dark `white@0.18 r=9`（内层 `0.30` / `0.35r`） |
| `WelcomeHeaderView` 头部 | `assets/logo-dark-glass.png` | `assets/logo-bright-glass.png` | Light `black@0.30 r=22 y=10`；Dark `black@0.22 r=12 y=5`；macOS `120×120pt` / iOS `200×200pt` |
| 横屏手机 Logo 尺寸 | — | — | `effectiveLogoSize = 112pt`（`isLandscapePhone`） |

---

## 3. Semantic Colors & Status Badges

### 3.1 Cross-Platform Neutral Grays（`PlatformTypes.swift`）

| Token | iOS / macOS 映射 |
| --- | --- |
| `systemGray2` | `systemGray @ 0.65` |
| `systemGray3` | `systemGray @ 0.50` |
| `systemGray4` | `systemGray @ 0.35` |
| `systemGray5` | `systemGray @ 0.20` |
| `secondarySystemBackground` | iOS `UIColor.secondarySystemBackground` / macOS `NSColor.controlBackgroundColor` |

### 3.2 Voice, Channel & Latency Semantics

| 状态 | 颜色 / 图标 | 阈值或说明 | 来源 |
| --- | --- | --- | --- |
| 自身标识 Self-ID 强调色 | Light `#0070B8` (`rgb(0.0, 0.44, 0.72)`) / Dark `Color.cyan`（Web `--self-accent: #64d2ff`） | 焦点态高对比度（Reply 竖条实测 Light `#386db2` / Dark `#78cefa`） | `PlatformTypes.swift:54-58` |
| 当前所在频道 | `.green` 文字 + `.shadow(.green.opacity(0.35))` | `#942` 焦点 Dark 选中行实测 `#7fffb8` vs `#246ba1` (`4.58:1`)，无全行绿底 | `ChannelView.swift` / `ChannelTreeView.swift` |
| 延迟 Ping 优 | `.green` | `<= 125 ms` | `ServerPingModel.swift` |
| 延迟 Ping 中 | `.yellow` | `126–250 ms` | `ServerPingModel.swift` |
| 延迟 Ping 差 | `.red` | `> 250 ms` | `ServerPingModel.swift` |
| 频道 / 服务器满员 / 未读徽章 | `.red`（未读徽章跨端锚点 `#D70015` L `5.38:1` / `#C62828` 或 `#D70015` D `>= 4.5:1`） | `cur >= max && max > 0`；`#942` 实测 macOS 27 `Color.red` 未读徽章 Light `#ef2b2e` (`4.15:1`) / Dark `#ff7171` (`2.67:1`)，`LIVE 2` 徽章 `#d35049` (L) / `#d8494b` (D) | `ServerPingModel.swift` / `ChannelTreeView.swift:1154-1162` |
| 工具栏 Deafen（自耳聋） | `.red` (`speaker.slash.fill`) | 激活时连带 Mute 图标也变 `.red`；`Leave` 无底色纯红图标 `#f32e31` (L) / `#ff7272` (D) | `ChannelListView.swift` / `MumboRootView.swift:196-203` |
| 工具栏 Mute（自闭麦） | `.orange` (`mic.slash.fill`) | 未耳聋时的独立闭麦态；Edit 横幅竖条实测 `#eb9641` (L) / `#ec9a46` (D) | `ChannelListView.swift` / `MessageActionsUI.swift` |
| macOS 状态栏 5 态 | 拒听 `.systemRed` / 闭麦 `.systemOrange` / 说话 `.systemGreen` / 空闲 `.secondaryLabelColor` / 断开 `.tertiaryLabelColor` | `isTemplate = false`，16pt SF Symbol，菜单内图标 13pt template | `MUStatusBarController.swift` |
| Toast 通知 | error `.red` (`exclamationmark.triangle.fill`) / success `.green` (`checkmark.circle.fill`) / info `.blue` (`info.circle.fill`) | 系统消息横幅 20pt 图标；聊天横幅 34×34 圆形头像 | `ToastView.swift` |
| PTT 浮动按钮 | 待机 `.blue` (`mic.slash.fill`) / 按下 `.red` (`mic.fill`) | 80×80pt 圆形，按下 `scaleEffect(1.1)`，阴影 `black@0.3 r=5 y=3` | `PTTButton.swift` |
| 频道行辅助徽标 | 数量胶囊 `primary@0.12`（minHeight `20pt`）；橙色圈提示 `orange@0.18` | 临时/锁定/链接/置顶徽标 | `ChannelView.swift` |

### 3.3 VAD 3-Zone Audio Meter & Input Gain (`AudioBarView.swift` / `VADOnboardingView.swift`)

- 高度固定 `24pt`（`PreferencesView` `20pt` / `AudioSettingsView` `22pt`），圆角 `4pt`，外框 `secondary@0.2` 1pt 描边。
- 三个分区（背景 `opacity(0.2)`，前景实色）：
  1. 静音区 `[0, lower]`：`.red`
  2. 迟滞过渡区 `[lower, upper]`：`.yellow`
  3. 说话区 `[upper, 1.0]`：`.green`
- 阈值标线：两条 `2pt` 宽 `.primary.opacity(0.5)` 竖线。
- 刷新频率：`TimelineView(.animation(minimumInterval: AudioMeterModel.refreshInterval))`（最高约 60Hz 快照读取）。
- `Silence Hold`：`0–300 ms`，步进 `10 ms`（默认 `100 ms`），`monospacedDigit()` 右对齐读数。
- `Input Mic Gain`：`0–200%`，步进 `5%`（默认 `100%`，`≠100%` 时显示 `100%` 重置按钮），软限幅膝点 `0.9`（C1 连续代数饱和，严格钳制 `[-1.0, 1.0]`）。
- `Transmit Mode` 分段选择器：`Voice Activity` / `Push to Talk` / `Continuous`。
- `Sidetone`：开关（默认关）+ 音量 `0–100%`（默认 `50%`，步进 `5%`；仅持久化偏好，AU 侧音总线路由在 `#298` 外另行排期）。
- `VADOnboardingView` 卡片容器：`cornerRadius: 20pt`，`primary@0.05` 填充 + `primary@0.09` 1pt 描边（确保 macOS 14–27 / iOS 17–27 浅深色离屏与实机均具高对比度）；底部 `Skip` + `Continue` 胶囊按钮（焦点态保持饱满蓝色主按钮对比度，无失焦灰洗）。

---

## 4. Typography, Spacing & Row Metrics

源码：`Source/Classes/SwiftUI/Core/Constants/UIConstants.swift`、`Source/Classes/SwiftUI/FavouriteServerListView.swift`

### 4.1 Channel Tree（`UIConstants`）

| 指标 | macOS | iOS |
| --- | --- | --- |
| `paneHorizontalPadding` | `16pt` | `16pt` |
| `rowSpacing` | `6pt` | `7pt` |
| `rowPaddingV` / `rowPaddingH` | `4pt` / `8pt` | `6pt` / `12pt` |
| `hSpacing` | `4pt` | `6pt` |
| `FontSize.body` / `icon` | `13pt` / `14pt` | `16pt` / `18pt` |
| `IconSize.arrow` / `arrowWidth` | `9pt` / `14pt` | `10pt` / `16pt` |
| `IconSize.channel` / `channelWidth` | `10pt` / `16pt` | `12pt` / `20pt` |
| `ContentHeight.row` | `24pt` | `27pt` |
| `Indent.unit`（每级缩进） | `12pt` | `16pt` |
| `kDropHighlightCornerRadius` | `12pt` | `13pt` |
| `kSplitScrollTopContentInset` | `14pt` | `10pt` |

### 4.2 Favourite Server Row（`FavouriteServerListView.swift`）

| 指标 | macOS | iOS |
| --- | --- | --- |
| `rowHStackSpacing` / `rowVerticalStackSpacing` | `10pt` / `3pt` | `16pt` / `4pt` |
| `rowHorizontalPadding` / `rowVerticalPadding` | `16pt` / `10pt` | `20pt` / `16pt` |
| `rowCornerRadius` | `18pt` | `27pt` |
| `title` / `host` / `username` 字号 | `14pt` / `12pt` / `11pt` | `17pt` / `14pt` / `12pt` |
| `ping` / `users` 字号 | `12pt` / `11pt` | `14pt` / `13pt` |

---

## 5. Layout Thresholds & Window Sizes

| 组件 / 场景 | 尺寸 / 阈值 | 源码 |
| --- | --- | --- |
| macOS 主窗口 | 最小 `480×400`；默认 `1100×820`；`autosaveName = "MumbleMainWindowFrame"` | `MumbleApp.swift` |
| macOS 频道工具栏音频按钮 | `40×28pt`，图标 `18pt` | `ChannelListView.swift` |
| WelcomeView 横屏手机左右并排 | `isLandscapePhone && availableWidth >= 600` | `WelcomeView.swift` |
| WelcomeView / Sheet 推荐尺寸 | min `500×500` / ideal `600×650`（部分弹窗 `400×300` / `500×450`） | `WelcomeView.swift` |
| ChannelView 分栏迟滞阈值 | `minServerListWidth = 300`、`minChatWidth = 300`、`splitDividerAllowance = 2`（失活 `< 602`）；`splitLayoutActivationPadding = 24`（激活 `> 626`） | `ChannelView.swift` |
| Toast 横幅最大宽度 | macOS / iPad `620pt`；iPhone `.infinity`（水平外边距 `16pt`） | `ToastView.swift` |
| 音量滑块 100% 磁吸 | 范围 `0.0...3.0`（0%–300%），`|value - 1.0| <= 0.025` 吸附回 `1.0` | `UserAudioSettingsView.swift` |
| DAW Mixer 独立编辑器窗口 | 默认 `960×640`（Mixer 主窗）/ `640×420`（插件 UI）/ `640×480`（通用参数面板） | `AudioPluginMixerView.swift` |
| DAW Mixer 缓冲帧档位 | `64 / 128 / 256 / 512 / 1024 / 2048`（默认 `256`，最小钳制 `64`） | `AudioPluginMixerView.swift` |

---

## 6. Motion & Haptics

- **iOS 触觉反馈**：
  - 取消类/关闭按钮：先触发 `InteractionFeedback.cancel()`（轻量反馈）再异步执行重清理，避免首帧卡顿。
  - 工具栏 Mute/Deafen：`PlatformImpactFeedback(style: .medium)` + `.contentTransition(.symbolEffect(.replace))`。
  - 浮动 PTT 按下：`UIImpactFeedbackGenerator(style: .heavy)` + `scaleEffect(1.1)`。
  - macOS：所有 `PlatformImpactFeedback` 为 no-op。
- **消息预览转场**（`MessagesView.swift`）：全屏图画廊弹入 `response: 0.34`，关闭 `response: 0.24`，阻尼 `0.92`。
