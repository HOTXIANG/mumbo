# Standalone Audio Plugin Mixer & Local Mic Monitor UI Reference（Apple 基准规范）

> **来源基线**：`clients/apple/`（macOS 14+ / iOS 17+，SwiftUI + Material 分层，纯合成演示数据）。  
> **关联 Issue**：`#376`（将 `AudioPluginMixerView` 从模态弹窗改为工作区独立页面，并为 macOS/iOS 补齐零网络上行的 `.localMonitor` 实时本地麦克风监控驱动）。  
> **跨端规范**：Android / Windows / Linux / Web 须严格遵循 [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) 与 [`docs/ui-reference/neomumble/design-tokens.md`](../neomumble/design-tokens.md)，使用各自原生 UI SDK 忠实复刻以下视觉效果、布局比例、语义色彩与交互逻辑（禁止套壳 WebView/Electron/Flutter）。

---

## 1. Screenshots（浅/深色合成数据截图，2× Retina）

| 视图 / 状态 | Light Mode | Dark Mode | 尺寸 (px, 2×) |
| --- | :---: | :---: | :---: |
| 独立工作区页面：`AudioPluginMixerView`（`Local Monitor · Zero network uplink` 状态指示、`IN`/`MON`/`M1`/`M2` 实时 VU 条、4 轨侧栏、预设工具栏） | ![Standalone Audio Plugin Mixer Light](screenshots/audio-mixer-standalone-light.png) | ![Standalone Audio Plugin Mixer Dark](screenshots/audio-mixer-standalone-dark.png) | `1840 × 1200` |
| 语音活动向导：`VADOnboardingView`（实时输入电平 `48%`、`Silence Below` / `Speech Above` / `Silence Hold` / `Input Mic Gain` 校准滑块） | ![VAD Onboarding Light](screenshots/vad-onboarding-light.png) | ![VAD Onboarding Dark](screenshots/vad-onboarding-dark.png) | `1040 × 1360` |

> **合成演示数据与渲染注记（零真实用户数据 / 零隐私信息）**：
> - 所有截图均由真实 `MumboUI` 组件经 AppKit `NSHostingView` + `cacheDisplay` 2× Retina 离屏渲染，使用纯合成数值（`inputRMS: 0.38`、`inputPeak: 0.56`、`localAudioLevel: 0.48`、`48 kHz · 256f`）。
> - 离屏非激活窗口中 macOS 主按钮（`Add Plugin`、`Add`、`Continue`）呈现系统非激活中性色；激活窗口中呈系统强调色。

---

## 2. Layout Metrics & Design Tokens

| 组件 / 元素 | 尺寸 / 圆角 / 间距 | 字体 / 字重 | 材质 / 语义色 |
| --- | --- | --- | --- |
| `standaloneHeader`（独立页头） | 内边距 `16h / 10v`，`spacing: 12pt`，底部 `Divider()` | 标题 `.headline`；返回按钮 `.subheadline.weight(.medium)`；状态 `.caption` | `.regularMaterial`；左侧 `< Channels`（未连接服务器时为 `< Back`），右侧 `Add Plugin` |
| 本地音频模式指示器 | 圆点 `7×7pt`，`spacing: 6pt` | `.caption` / `.caption2` | `.localMonitor` / `.activeVoiceCall` 为绿色，`.idleAmbient` 为中性灰；本地监控态附 `· Zero network uplink` |
| 响应式轨道选择区 | 宽度 `>= 680pt` 显示左侧 `228pt` `trackSidebar`；宽度 `< 680pt` 切换顶部 `compactTrackStrip` | 轨道徽章 `.caption2.weight(.bold).monospaced()` | 侧栏使用 `.ultraThinMaterial`；选中项使用系统强调色圆角矩形 `10pt` |
| 内容卡片（`Track Sends` / `meterStrip` / `Plugin Chain`） | 圆角 `14pt`，内边距 `12pt`–`14pt`，卡片间距 `14pt` | 分区标题 `.headline`，说明 `.caption` | `Color.primary.opacity(0.045)` 填充 + `Color.primary.opacity(0.09)` `1pt` 描边（避免大面积滚动卡片使用交互态 Liquid Glass 导致深色对比度问题） |
| 底部预设栏（`presetBar`） | 内边距 `16h / 10v`，`spacing: 8pt`；`Restore` 紧凑文案防止窄栏截断 | 右侧采样率/缓冲 `.caption2.monospacedDigit()` | `.ultraThinMaterial`；保留完整 `accessibilityLabel("Restore Previous Chain")` 与 tooltip |
| `VADOnboardingView` 校准卡片 | 最大宽 `460pt`，圆角 `20pt`，内边距 `18pt`，`AudioBarView` 高 `24pt` | 标题 `.title2.rounded.bold`，数值 `.caption.monospacedDigit()` | 拒绝/受限权限提示使用 `Color.orange.opacity(0.14)` 圆角 `12pt` 非阻塞横幅 |

---

## 3. Navigation & Interaction Logic（导航与音频租约不变量）

1. **独立工作区页面路由（`MumboWorkspacePage`）**：
   - 枚举定义：`MumboWorkspacePage.channels` 与 `MumboWorkspacePage.audioMixer`。
   - **已连接服务器时**：工具栏 `waveform.path.ecg` 按钮（支持切换并高亮激活态）、参与者右键菜单 `"Audio Mixer"` 与 `PreferencesView` → `Audio Rack` → `"Open Audio Plugin Mixer…"` 全部将 `MumboWorkspaceView` 详情区域切换为独立 `AudioPluginMixerView` 页面（保留侧栏频道树；点击任意频道或页头 `< Channels` 均返回 `.channels`）。
   - **未连接服务器时**：通过 `.mumboOpenAudioMixer` 打开独立 `AudioPluginMixerView` 页面，页头返回按钮文案自动切换为 `< Back` 返回 `WelcomeView`。
   - 完全移除 `MumboRootView.swift` 的 `.sheet(isPresented: $showingAudioMixer)`、`PreferencesView.swift` 的 `.sheet(isPresented: $showingMixer)` 以及 `AudioPluginMixerView.swift` 的模态 `Close` 按钮。
2. **`.localMonitor` 本地麦克风监控驱动（零网络上行）**：
   - macOS 与 iOS 均通过 `LocalMonitorAudioEngineDriver`（基于 `AVAudioEngine` input tap + `MumboLockFreeAtomics` 无锁快照）驱动本地输入电表，仅在 4 类白名单租约激活时启动。
   - **冷启动零开麦**：`WelcomeView` 冷启动处于 `.idleAmbient`，绝不自动请求或激活麦克风。
   - **内存与并发安全**：释放/重配/`deinit` 前严格先执行 `removeTap(onBus: 0)` 与 `engine.stop()`；音频回调闭包不捕获 `self`，仅读写无锁原子槽位、`MumboInStreamAudioGate` 与 `MumboAtomicInputChannelMapping`，严格遵守所选输入设备、输入增益（含软限幅）与声道映射，且不连接 `outputNode`、不触碰 LiveKit `Room`（零网络上行、零啸叫）。
3. **权限与租约交接**：
   - `VADOnboardingView`、`AudioPluginMixerView` 与 `PreferencesView` 的 `Audio` 标签页在权限为 `.undetermined` 时主动请求麦克风权限（含异步返回后的视图可见性守卫防止租约泄漏）；`.denied` / `.restricted` 时展示清晰的非阻塞橙色提示横幅，用户仍可调整阈值或编辑插件链。
   - 从 `PreferencesView` `Audio` 标签页启动 `VADOnboardingView` 继续使用 `5s` preserve token 实现无缝无抖动交接，返回后若仍在 `Audio` 标签页则重新获取 `.inputSettings`。
   - 加入语音频道时由 `MumboAudioSessionCoordinator` 串行执行 `stopLocalMonitor -> enterActiveCallMode`，杜绝硬件会话冲突。
   - 在 `.localMonitor` 模式下，`MumboSessionStore` 保留实时本地校准电平（即使此前在 `.ptt` 模式下静音），离开 `.localMonitor` 后恢复常规静音抑制。

### Accessibility / VoiceOver 标签
- 独立页头返回按钮：`"Back to Channels"` / `"Back to Back"`（按当前导航上下文动态生成）。
- 工具栏混音器按钮：`"Audio Plugin Mixer"`。
- 预设恢复按钮：`"Restore Previous Chain"`。
