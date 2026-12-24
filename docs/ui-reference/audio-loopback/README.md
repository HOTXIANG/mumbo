# Audio Loopback Monitoring UI Reference（Apple 基准规范）

> **来源基线**：`clients/apple/`（macOS 14+ / iOS 17+，SwiftUI + Liquid Glass / Material 分层，纯合成演示数据）。  
> **关联 Issue**：`#261`（Apple 实现与参考归档），前置后端 API：`#260`（`d58c435`）。  
> **跨端规范**：Android / Windows / Linux / Web 须严格遵循 [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) 与 [`docs/ui-reference/neomumble/design-tokens.md`](../neomumble/design-tokens.md)，使用各自原生 UI SDK 忠实复刻以下视觉效果、布局比例、语义色彩与交互逻辑（禁止套壳 WebView/Electron/Flutter）。

---

## 1. Screenshots（浅/深色合成数据截图）

| 状态 | Light Mode | Dark Mode |
| --- | :---: | :---: |
| Audio Settings — Off（Server 可用） | ![Off Light](screenshots/loopback-settings-off-light.png) | ![Off Dark](screenshots/loopback-settings-off-dark.png) |
| Audio Settings — Local Active | ![Local Light](screenshots/loopback-settings-local-light.png) | ![Local Dark](screenshots/loopback-settings-local-dark.png) |
| Audio Settings — Server Active + Telemetry | ![Server Light](screenshots/loopback-settings-server-light.png) | ![Server Dark](screenshots/loopback-settings-server-dark.png) |
| Audio Settings — Server Disabled（Offline） | ![Disabled Light](screenshots/loopback-settings-server-disabled-light.png) | ![Disabled Dark](screenshots/loopback-settings-server-disabled-dark.png) |
| Workspace — Local Active Banner | ![Banner Local Light](screenshots/loopback-banner-local-light.png) | ![Banner Local Dark](screenshots/loopback-banner-local-dark.png) |
| Workspace — Server Active Banner | ![Banner Server Light](screenshots/loopback-banner-server-light.png) | ![Banner Server Dark](screenshots/loopback-banner-server-dark.png) |

> 所有截图均由真实 `MumboUI` 组件通过 `ImageRenderer` 离屏渲染，仅含合成演示数据（无真实地址、凭据、token 或个人数据）。

---

## 2. Layout Metrics & Design Tokens

| 组件 / 元素 | 尺寸 / 圆角 / 间距 | 字体 / 字重 | 材质 / 语义色 |
| --- | --- | --- | --- |
| 3 段互斥选择器容器 (`modePicker`) | 外内边距 `3pt`，段间距 `3pt`，圆角 `9pt` | — | 背景 `systemGray5` |
| 选择器选中胶囊 | 垂直内边距 `6pt`，圆角 `7pt` | `.caption` (`.semibold` / `.medium`) | `Off`: Light `.white` / Dark `systemGray2`；`Local`: `.teal` + 白字；`Server`: `.indigo` + 白字；Light 阴影 `black@0.10 r=3 y=1` |
| 选择器禁用项 (`Server`) | 保持等宽占位 | `.caption.weight(.medium)` | 前景 `.secondary.opacity(0.45)` + tooltip/caption 说明原因 |
| 禁用原因提示行 | 图标+文案 `spacing: 6pt` | `.caption` | `.secondary`，离线图标 `wifi.slash` / 服务端禁用图标 `exclamationmark.circle.fill` |
| 非发射中状态条 | `HStack spacing: 6pt`，padding `10h / 6v`，圆角 `8pt` | `.caption.weight(.medium)` | `Local`: `.teal@0.10(L)/0.18(D)`；`Server`: `.indigo@0.10(L)/0.18(D)`；含迷你 `Stop` 按钮 |
| 实时 3 区分区电平条 (`AudioBarView`) | 高度 `22pt`，圆角 `4pt`，边框 `1pt secondary@0.2` | 百分比 `.caption.monospacedDigit()` | 复用 NeoMumble 3 区色：红 `[0, lower]` / 黄 `[lower, upper]` / 绿 `[upper, 1.0]`，阈值标线 `2pt primary@0.5` |
| 回环音量滑块 | `0.0...1.0`，连续平滑无刻度噪点，默认 **`0.8`** (`80%`) | `.caption` + 数值宽 `38pt` `monospacedDigit` | 正常 `speaker.wave.1.fill` (`.secondary`)；耳聋静音态 `speaker.slash.fill` (`.red`) |
| 耳机防啸叫警告卡片 | `HStack spacing: 8pt`，padding `10pt`，圆角 `10pt`，描边 `1pt` | 标题 `.caption.weight(.semibold)`，正文 `.caption2` | 背景 `.orange@0.12(L)/0.16(D)`，边框 `.orange@0.28`，图标 `headphones` (`.orange`) |
| Server SFU 遥测卡片 (`LoopbackTelemetryGridView`) | padding `10pt`，圆角 `12pt`，4 列等宽指标间距 `8pt`；单格 padding `8h / 6v`，圆角 `8pt` | 标题 `.caption.weight(.semibold)`，标签 `.caption2`，值 `.caption.monospacedDigit().weight(.semibold)` | 背景 `black@0.035(L)` / `white@0.06(D)` + `1pt primary@0.08(L)/0.12(D)` 描边；单格 `primary@0.04(L)/0.08(D)`；质量圆点 7pt（`excellent`: `.green` / `good`: `.yellow` / `poor`/`lost`: `.red`） |
| 顶部全局激活横幅 (`MumboLoopbackBannerView`) | padding `14h / 8v`，底边 `1pt white@0.16`；左侧图标圆底 `24×24pt`；右侧 `Stop` 白色胶囊 `10h / 4v` | 标题 `.caption.weight(.semibold)`，副标题 `.caption2`，RTT 胶囊 `.caption2.monospacedDigit()` | `Local`: `.teal(0.95) -> .blue(0.86)` 水平渐变；`Server`: `.indigo(0.95) -> .purple(0.88)` 水平渐变；`Stop` 白底（Light `0.96` / Dark `0.92`）+ 主题色文字 |

### 动效与反馈
- 模式切换胶囊动画：`.spring(response: 0.24, dampingFraction: 0.85)`。
- 切换模式触发 `InteractionFeedback.action()`；点击 `Stop` 触发 `InteractionFeedback.cancel()`（macOS 为 no-op，iOS 为轻量触觉反馈）。

---

## 3. Interaction & State Logic（交互与安全不变量）

1. **严格互斥三态 (`MumboLoopbackMode`)**：`off` / `local` / `server` 任一时刻仅允许一个模式激活；从 `server` 切到 `local` 或 `off` 时，**先**停止传输并调用 `DELETE /api/v1/loopback/session/{id}` 清理旧会话，再进入新模式。
2. **立即暂停常规频道上行**：进入 `local` 或 `server` 后立即置位 `isChannelUplinkPausedForLoopback = true`；音频回调线程在完成 post-DSP / post-VAD-gate 监听 tap 后将上行缓冲置零（`local`）或释放常规频道麦克风采集（`server`），确保零音频泄漏至公共频道。
3. **默认增益与防啸叫**：回环增益默认 `0.8`（钳制 `0.0...1.0`，`NaN` 回落 `0.8`）；始终展示耳机防啸叫警告卡片。
4. **Deafen 联动静音**：`isDeafened || isServerDeafened` 为 `true` 时，立即静音 `local` 与 `server` 回环播放、电平条归零，并显示红色提示 `"Muted while deafened — loopback playback is silenced."`。
5. **Server 不可用置灰与原因**：
   - 未连接服务器：`"Connect to a Mumbo server to enable Server loopback."`（图标 `wifi.slash`）
   - `server_loopback_enabled == false`：`"Server loopback is disabled by this server's configuration."`（图标 `exclamationmark.circle.fill`）
   - 服务端未声明该字段（`nil`）：`"Server loopback is not advertised by this server."`
   - 若运行中服务端元数据变为不可用，自动停用 `server` 回环并写入 `loopbackError`。
6. **自动清理与代次隔离**：在 `Stop`、`disconnectFromServer()`、`leaveChannel()`、切换服务器、应用退出（`willTerminateNotification`）、传输失败或 `createLoopbackSession` 过期返回时，自动幂等调用 `DELETE /api/v1/loopback/session/{id}` 并恢复常规上行。
7. **Token 脱敏**：原始 `publisher_token`、`subscriber_token` 与 `room_name`（`mumbo-loopback-*`）严禁进入日志、错误弹窗、`CustomStringConvertible` / `Mirror`、事件缓冲或 MCP 快照。

### Accessibility / VoiceOver 标签
- 模式按钮：`"Loopback mode Off"` / `"Loopback mode Local"` / `"Loopback mode Server"`（选中项带 `.isSelected` trait，禁用项带 `.disabled(true)` + reason help）。
- 音量滑块：`"Loopback Volume"`，值 `"<N> percent"`。
- 顶部横幅：`"<title>. <subtitle>"`；`Stop` 按钮：`"Stop audio loopback"`。
- 防啸叫卡片 & 禁用原因行：`.accessibilityElement(children: .combine)`。
