# Unified Audio & VAD Preferences UI Reference（Apple 基准规范）

> **来源基线**：`clients/apple/`（macOS 14+ / iOS 17+，SwiftUI + Material 分层，纯合成演示数据）。  
> **关联 Issue**：`#374`（将全部 Audio/VAD 设置收拢至 `PreferencesView` 的 `Audio` 标签页，退役重复的 `AudioSettingsView` 弹窗，移除主工作区音量电平条与频道顶栏应用级设置按钮）。  
> **跨端规范**：Android / Windows / Linux / Web 须严格遵循 [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) 与 [`docs/ui-reference/neomumble/design-tokens.md`](../neomumble/design-tokens.md)，使用各自原生 UI SDK 忠实复刻以下视觉效果、布局比例、语义色彩与交互逻辑（禁止套壳 WebView/Electron/Flutter）。

---

## 1. Screenshots（浅/深色合成数据截图，2× Retina）

| 视图 / 状态 | Light Mode | Dark Mode | 尺寸 (px, 2×) |
| --- | :---: | :---: | :---: |
| 偏好设置 Audio 标签页（`PreferencesView` — Audio Devices / Input Channel Mapping / Microphone Meter / Transmit Mode / Output / Priority Speaker Ducking） | ![Preferences Audio Light](screenshots/preferences-audio-light.png) | ![Preferences Audio Dark](screenshots/preferences-audio-dark.png) | `1360 × 2160` |
| 已连接主工作区（`MumboWorkspaceView` — 精简顶栏与 `sidebarFooter`，零主界面电平条，零频道内应用设置按钮） | ![Workspace Connected Light](screenshots/workspace-connected-light.png) | ![Workspace Connected Dark](screenshots/workspace-connected-dark.png) | `2200 × 1360` |

> **合成演示数据与渲染注记（零真实用户数据 / 零隐私信息）**：
> - 所有截图均使用 RFC 2606 保留域名（`voice.example.test` / `rtc.example.test`）与合成角色（`Alex Rivera`、`Maya Chen`、`Studio USB Mic`、`Studio Headphones`、`Mumbo Demo HQ`）。
> - `preferences-audio-{light,dark}.png` 与 `workspace-connected-light.png` 由真实 `MumboUI` 组件经 AppKit `NSHostingView` + `cacheDisplay` 2× Retina 离屏渲染。
> - `workspace-connected-dark.png` 的右侧详情栏（含 `activeChannelVoiceBar` 与消息区）由真实 `MumboWorkspaceView` 渲染；因 macOS 27 离屏 `cacheDisplay` 对 `darkAqua` 下的 `NavigationSplitView` `ScrollView` 侧栏渲染空白背景，左侧栏采用同色系合成 SwiftUI 视图对齐展示 `Filter channels or users`、频道树与精简 `sidebarFooter` 布局。
> - 离屏非激活窗口中 macOS 开关、按钮与分段选择器呈中性灰态（激活态呈系统强调色）。

---

## 2. Layout Metrics & Design Tokens

| 组件 / 元素 | 尺寸 / 圆角 / 间距 | 字体 / 字重 | 材质 / 语义色 |
| --- | --- | --- | --- |
| `PreferencesView` 统一标签容器 | macOS `minWidth: 580, minHeight: 480`，分组 `Form` (`.formStyle(.grouped)`)；iOS `NavigationStack` 路径导航 | 系统标准表单排版 | 原生分组背景，支持 `MumboPreferencesTab`（9 标签页）与外部 `selectedTab` 绑定直达 `.audio` |
| `Audio Devices` 分组 | Input/Output 选择器、macOS `Input Channel Mapping`（`Stereo Mix` / `Mono` / `Stereo Pair`）、`Sample Rate` (`48 kHz (locked)`) | 提示 `.caption` / `.caption2` | 无设备时显示 `System Default`；切设备自动钳制越界声道 |
| `Microphone Meter` 分组 | `AudioBarView` 高 **`20pt`**，圆角 `4pt`，下附实时状态（`Muted` / `Live input`）与百分比 | `.caption.monospacedDigit()` | 阈值严格绑定 `preferences.vadLowerThreshold` / `preferences.vadUpperThreshold`（零硬编码 `0.08` / `0.25`） |
| `Input Mic Gain` / VAD 滑块 | Mic Gain `0–200%`（步进 `5%`，偏离 `100%` 显示 `100%` 复位按钮）；`Silence Hold` `0–300 ms`（步进 `10 ms`） | `.caption.monospacedDigit()` | `>100%` 展示软限幅提示文案 |
| `Transmit Mode` 分组 | 分段选择器 `Voice Activity` / `Push to Talk` / `Continuous` | `.segmented` | 仅绑定 `$preferences.transmitMode` 与 `$preferences.showPTTButton` 单一数据源 |
| `Output` / `Priority Speaker Ducking` | Output Volume `0–200%`（`±2.5%` 吸附 `100%`）；Duck Level `0–100%`（步进 `5%`） | `.caption.monospacedDigit()` | 单位增益 `100%` 时呈系统强调色，否则提供 `Reset` 按钮 |
| `activeChannelVoiceBar`（主工作区频道顶栏） | 单行 `HStack spacing: 10pt`，内边距 `16h / 12v` | 标题 `.headline`，状态 `.caption` | `.regularMaterial`；仅保留频道身份、Info/Edit/Pin、通话操作（Share/Camera/Streams）及 Join/Leave，**移除** `Audio` / `E2EE` 设置按钮与电平条行 |
| `sidebarFooter`（侧栏底部） | 内边距 `10h / 8v`，行内 `spacing: 8pt`；在线圆点 `7×7pt`、RTT 圆点 `6×6pt` | 频道名 `.caption.weight(.semibold)`，RTT `.caption2.monospacedDigit()`（单行不换行） | `.ultraThinMaterial`；**移除** `AudioBarView` 电平条，仅保留身份摘要、当前语音频道名、RTT 与红色挂断胶囊 |

---

## 3. Interaction & State Logic（交互与单一数据源不变量）

1. **单一偏好数据源**：
   - 全部音频与 VAD 设置（输入/输出设备、声道映射、Mic Gain、VAD 三阈值、Transmit Mode、PTT 快捷键与悬浮按钮、Output Volume、Priority Speaker Ducking、Sidetone、Voice Processing、Audio Loopback Test、TTS 语音播报）均严格收拢在 `PreferencesView`（`Audio` 标签页），由 `MumboPreferencesStore` 作为唯一持久化真源。
   - `MumboSessionStore` 的 `transmitMode` 与 `showPTTButton` 与 `preferences` 双向同步，并在 `bindPreferences(_:)` 切换绑定时自动解绑旧实例并同步全部参数到 `VoiceTransport`。
2. **统一设置入口**：
   - 主窗口工具栏移除重复的 `slider.horizontal.3` 按钮，仅保留单一 `Preferences`（`gearshape`）入口。
   - `.mumboOpenAudioSettings` 通知直达 `PreferencesView` 的 `.audio` 标签页（macOS `TabView(selection:)` 与 iOS `NavigationStack(path:)` 均支持）。
   - `AudioSettingsView` 退役为轻量兼容转发壳，直接渲染 `PreferencesView(..., initialTab: .audio)`，消除两套分叉表单。
   - `SFrame E2EE` 配置入口迁至 `PreferencesView` → `Advanced` → `Security & Encryption` 分组，保持频道顶栏专注于通话状态与操作。
3. **音频租约生命周期（`.inputSettings`）**：
   - 进入 `PreferencesView` 的 `Audio` 标签页时获取 `.inputSettings` 租约并在设备变更时钳制声道映射；切换离开标签页或关闭偏好设置时释放租约。
   - 从 `Audio` 标签页启动 `VADOnboardingView` 时，先签发 `5s` preserve token 并释放 `.inputSettings`，返回且仍在 `Audio` 标签页时重新获取租约，避免本地监听抖动。
4. **电平条放置边界**：
   - 主工作区（`MumboRootView.swift` 的 `sidebarFooter` 与 `activeChannelVoiceBar`）**严禁**放置 `AudioBarView`。
   - `AudioBarView` 仅允许出现在校准/配置表面（`PreferencesView` 的 `Audio` 标签页、`AudioLoopbackSectionView`、`VADOnboardingView` 及 `AudioPluginMixerView`），并读取实时用户偏好阈值。

### Accessibility / VoiceOver 标签
- 频道顶栏仅保留频道语义操作标签：`"Channel Info"`、`"Edit Channel"`、`"Pin Channel"` / `"Unpin Channel"`。
- 侧栏底部 RTT 标签保持 `.lineLimit(1)` 与 `.fixedSize(horizontal: true, vertical: false)`，防止窄栏下换行截断。
