# NeoMumble Screens Catalog（页面与组件图谱）

> Source baseline: `HOTXIANG/mumble-iphoneos`（仅用仓库相对路径）。  
> 每页均标注 **保留（Preserve）** 的视觉/交互体验与 **适配（Adapt）** 到 Mumbo（Go 控制面 + LiveKit SFU + 跨平台原生）的差异说明，并关联对应需求 Issue（总览 `#18`）。

---

## 1. Welcome & Adaptive Entry Shell

- **源码**：`Source/Classes/SwiftUI/WelcomeView.swift`、`MumbleContentView.swift`、`MumbleNavigationView.swift`、`MumbleApp.swift`
- **布局要点**：
  - 品牌 Glass Logo（Light 用紫色玻璃 / Dark 用深色玻璃，带双层微弱光晕）
  - 主操作卡：`Favourite Servers`、`Recent Connections`（最多 10 条，iOS 左滑 / macOS 右键删）、`LAN Discovery`（欢迎页可见期扫描）
  - 横屏手机宽度 `>= 600pt` 自动切换左右并排布局
  - macOS 偏好设置走菜单 `Settings` 场景，iOS 左上角齿轮弹 sheet
- **Preserve**：层次清晰的卡片玻璃态、冷启动/欢迎页**零开麦**、自适应分栏与 `usesTabletLayout` 环境值。
- **Adapt（`#20` / `#30`）**：将 `host:port + serverPassword` 与 `_mumble._tcp.` 替换为 Mumbo 控制面 URL / Deep Link / 可选 `_mumbo._tcp.`。

## 2. First-Run VAD Onboarding Splash

- **源码**：`Source/Classes/SwiftUI/WelcomeView.swift`（`VADOnboardingSplashView`）；Mumbo 基准实现：`clients/apple/Sources/MumboUI/VADOnboardingView.swift`
- **布局要点**：圆角卡片（`cornerRadius: 20pt`、`primary@0.05` 填充 + `primary@0.09` 1pt 描边）、`waveform.badge.mic` 靛蓝标题图标、三色实时电平条（`AudioBarView`）、`Silence Below` / `Speech Above` 阈值滑块、`Silence Hold`（`0–300 ms`，`10 ms` 步进）、`Input Mic Gain`（`0–200%`，`5%` 步进，`>100%` 提示 `90%` 峰值软限幅保护）、底部 `Skip` / `Continue` 胶囊按钮。
- **Preserve**：直观的三区红/黄/绿引导体验、从 `AudioSettingsView` / `PreferencesView` 点击 `Show VAD Tutorial Again` 时经 `MumboAudioSessionCoordinator` 的 `5s` preserve token 交接本地麦克风监听不闪断；冷启动 `WelcomeView` 绝不主动开麦，仅用户显式点击 `Set Up Microphone` 后申请 `.vadOnboarding` 租约，退出或超时自动释放至 `.idleAmbient`。
- **Adapt（`#27` / `#298`）**：`#27-D1=B`、`#27-D3=B`、`#27-D4=A`；三模式（`VAD` / `PTT` / `Continuous`）、`Silence Hold`、`0–200%` 软限幅增益与 `Sidetone`（仅偏好持久化）均已落地 Apple 端（参考图：`screenshots/macos-vad-onboarding-{light,dark}.png`、`screenshots/macos-preferences-audio-{light,dark}.png`）。

## 3. Favourite Servers & Server Editor

- **源码**：`Source/Classes/SwiftUI/FavouriteServerListView.swift`、`FavouriteServerEditView.swift`、`Models/ServerPingModel.swift`
- **布局要点**：按显示名排序的 `ClearGlassModifier` 圆角行（iOS `27pt` / macOS `18pt`），左侧名称/地址/用户名与认证状态盾牌，右侧 RTT（绿 `≤125` / 黄 `≤250` / 红 `>250`）与 `cur/max` 人数（满员红）。
- **Preserve**：离页即停 + 代次校验的延迟探活生命周期隔离、编辑删除确认与 Widget 固定操作。
- **Adapt（`#19` / `#20`）**：移除 X.509 客户端证书锁定与 Murmur UDP ping，改为控制面 Base URL + 账号/访客凭据 + HTTP/WSS 探活。

## 4. Connected Channel Tree & User Rows

- **源码**：`Source/Classes/SwiftUI/Channel/ChannelListView.swift`、`ChannelView.swift`、`ChannelDataModels.swift`
- **布局要点（含 macOS 分栏 ASCII 线框）**：

```text
+-------------------------------------------------------------------+
| [=] Local Dev                         [Deafen] [Mute] [More ...]  |
+---------------------------+---------------------------------------+
| v # Root (3)              |  Alex  09:41                          |
|   v # Lobby (2)   [pin]   |    Welcome to Mumbo Studio!           |
|     (o) Alex*   120% [M]  |                                       |
|     ( ) Sam     [auth]    |  --- Sam joined Lobby ---             |
|   > # Music Studio   [L]  |                                       |
|   > # Gaming (0/8)        |                                       |
|     👂 Listener: Pat      +---------------------------------------+
|                           |  [+ Image]  Message #Lobby...  [Send] |
+---------------------------+---------------------------------------+
```

- **Preserve**：macOS 紧凑行高 `24pt` / iOS `27pt`、当前频道绿色发光、说话绿环、本地音量 ≠100% 胶囊徽标、监听者行（`ListenerRow`）、拖拽/点选移动用户提示条、迟滞分栏（`<602` / `>626`）。
- **Adapt（`#22` / `#23`）**：修复 NeoMumble 中未接入过滤的 `channelSearchText`；用稳定的 `serverId`/`channelId`/`userId` 替代 `session` 整数与 `serverHost`。

## 5. Messages View, Rich Text Editor & Image Gallery

- **源码**：`Source/Classes/SwiftUI/Channel/MessagesView.swift`、`MessageBodyTextView.swift`、`IOSMessageTextView.swift`、`RichTextEditor*.swift`
- **布局要点**：
  - 同发送者连续消息合并为带粘性头像头的分组；仅跨分钟或组末显示时间戳
  - 系统事件居中胶囊（相邻去重）；私聊紫色气泡内联标注 `PM to / PM from`
  - 乐观发送 + `15s` 超时未收到回显/权限拒绝标红 `Not sent`
  - 图片支持相册/粘贴/拖拽、缩略图缓存、全屏左右翻页画廊（iOS 手势缩放/下拉关；macOS QuickLook）
  - 富文本编辑器（描述/简介）提供 `Visual / Source` 双模式
- **Preserve**：粘性分组阅读感、24pt 自动吸底阈值、`Cmd+Return` 换行、`Return` 发送、图片压缩反馈。
- **Adapt（`#24` / `#325` / `#358`）**：淘汰 `MUMessagesDatabase` 临时库启动即删与内联 Base64 HTML，解决 `InfoViews` 无净化 XSS 风险；Mumbo Apple 基准（PR `#357`）已落地控制面持久化历史（`Load earlier messages`）、跨频道紫色私信卡片、居中系统事件胶囊、原生 `AttributedString` 受限 Markdown（零 `WKWebView`，原始 HTML 转义、仅允许安全链接协议）、乐观发送 `Not sent` + `Retry` 与全屏缩放/翻页图片画廊（Light/Dark 参考截图见 `screenshots/macos-messages-chat-{light,dark}.png`、`screenshots/macos-messages-dm-{light,dark}.png` 与 `screenshots/macos-image-gallery-{light,dark}.png`，详细令牌见 [`README.md`](README.md) 第 9 节）。

## 6. User Audio Settings Popover & User Stats / Info

- **源码**：`Source/Classes/SwiftUI/Channel/UserAudioSettingsView.swift`、`UserStatsView.swift`、`InfoViews.swift`
- **布局要点**：单用户 `0%–300%` 滑块（`100% ± 0.025` 磁吸）、本地静音开关、重置默认值；`UserStatsView` 每 `6s` 刷新连接/包统计/RTT/带宽。
- **Preserve**：清晰的单用户增益与静音入口、磁吸反馈。
- **Adapt（`#26` / `#28`）**：在 `UserAudioSettingsView` 补齐缺失的 DSP 快捷入口；统计面板替换为 WebRTC（RTT、抖动、丢包、码率、Codec、连接质量）；按控制面 `userId` 持久化而非易变 `session`。

## 7. Admin Views: Channel Edit, ACL/Groups, Ban List, Registered Users & Tokens

- **源码**：`ChannelEditView.swift`、`ChannelACL*.swift`、`BanListView.swift`、`RegisteredUserListView.swift`、`AccessTokensView.swift`
- **macOS 管理弹窗结构线框**：

```text
+--------------------------------------------------+
| Edit Channel: Music Studio   [Properties | ACL]  |
+--------------------------------------------------+
| Name:        [ Music Studio                   ]  |
| Description: [ Visual | Source ] Rich Editor     |
| Position:    [ 10 ]    Max Users: [ 16 ]         |
| Password:    [ •••••••• ] (leave blank to keep)  |
|                             [Delete]  [Cancel][OK]|
+--------------------------------------------------+
```

- **Preserve**：`Properties / ACL` 双 Tab、草稿克隆（Cancel 丢弃）、继承条目半透明只读、三态权限切换（Allow/Deny/Unset）交互清晰度。
- **Adapt（`#25`）**：修复 NeoMumble 缺陷（`resetUserComment` 误清自己、`RegisteredUserListView` 仅删本地、IPv6 封禁解析归零）；频道密码改为独立一等字段而非 `#password` ACL 伪规则；权限模型（ACL vs RBAC）与 LiveKit `VideoGrant` 映射待 `#25` 决策。

## 8. DAW Audio Plugin Mixer（4 Fixed + Dynamic Remote Tracks）

- **源码**：`Source/Classes/SwiftUI/Preferences/AudioPluginMixerView.swift`、`AudioPluginRackManager.swift`、`AudioPluginChainPresets.swift`
- **轨道结构线框**：

```text
+-------------+----------------------------------------------------+
| Tracks      | Insert Chain (Input)          Buffer: [256 v]      |
| [IN] Input  | [1] Gate        [Mix 100%] [SC: None v] [Bypass]   |
| [MON] Side  | [2] EQ          [Mix 100%] [SC: None v] [Bypass]   |
| [USR] Alex  | [3] Compressor  [Mix  80%] [SC: Alex v] [Bypass]   |
| [M1] Master | [+ Add Slot]   [Save Preset]  [Undo Chain]         |
| [M2] Master |----------------------------------------------------|
| Sends:      | IN -> M1 (AUD)   IN -> MON (AUD)   Alex -> IN (SC) |
+-------------+----------------------------------------------------+
```

- **Preserve**：4 固定轨（`input`/`sidetone`/`masterBus1`/`masterBus2`）+ 动态 `remoteUser:<id>`、可变槽位（默认 8 / 上限 100）、防环 Send 路由、5s 哨兵 Safe Mode 恢复、预设导入导出与一键撤销。
- **Adapt（`#4` / `#29`）**：消除实时热路径 `NSLock`/堆分配/`NSDictionary` 装箱；LiveKit 音频挂接点、侧链可行性、跨平台插件格式与 Preset v2 Schema 见 `#29`。

## 9. Preferences（iOS Grouped List vs macOS TabView）

- **源码**：`Source/Classes/SwiftUI/Preferences/PreferencesView.swift`、`+iOS.swift`、`+macOS.swift`、`+SharedViews+iOS.swift`、`LogSettingsView.swift`、`AboutView.swift`
- **布局要点**：iOS 为单 `NavigationStack` 分组列表；macOS 为带自适应尺寸的 `TabView`（General / Input / Output / Notifications / TTS / Handoff / Certificates / Advanced / Logging）。
- **Preserve**：分类清晰、通知 8 类细粒度开关、日志分级实时调整与导出、外观/语言设置。
- **Adapt（`#28` / `#31`）**：补齐桌面输出设备选择；移除 `WeakNetwork*`、`ForceCELTMode`、`NetworkForceTCP` 及 X.509 证书管理页；替换 ObjC `object_setClass` 语言切换与 `/usr/bin/ditto` 日志打包；更新 About 为 Mumbo 与 Apache-2.0。

## 10. Floating PTT Button & Glass Toast Banners

- **源码**：`Source/Classes/SwiftUI/Components/PTTButton.swift`、`ToastView.swift`
- **布局要点**：80×80pt 可拖拽圆形浮窗（待机蓝 / 按下红放大 1.1×）；Toast 为 `24pt` 圆角玻璃横幅（macOS/iPad 最大 `620pt`，聊天横幅 `6s` / 系统状态 `3s`，上滑关闭）。
- **Preserve**：触觉反馈、防抖冷却（瞬态提示 `4s` 冷却）、失焦自动松麦。

## 11. macOS Menu Bar & 5-State Status Icon

- **源码**：`Source/Classes/SwiftUI/MUStatusBarController.swift`、`MumbleApp.swift`
- **布局要点**：右上角非模板彩色 SF Symbol 5 态（拒听红 > 闭麦橙 > 说话绿 > 空闲灰 > 断开半透明）；右键菜单按连接态自动隐显 `Mute`/`Deafen`/`Disconnect` 及分隔线；应用菜单快捷键 `⇧⌘M`、`⇧⌘D`、`⌥⌘M`、`⌘W`。
- **Adapt（`#30`）**：决策关闭主窗是直接退出还是最小化至系统托盘继续通话。

## 12. Widgets & Live Activity / Dynamic Island

- **源码**：`MumbleWidget/MumbleServerWidget.swift`、`MumbleLiveActivity.swift`、`MumbleActivityAttributes.swift`
- **布局要点**：小/中/大号 Widget 展示 Favourites 与 Recent（App Group 仅传无敏感元数据）；灵动岛支持双独立胶囊（发言波形 / 闭麦 / 拒听）、展开态（频道、人数、发言者 + 溢出计数）、锁屏态（长名称截断保护、动态字体封顶 `xLarge`、陈旧 `isStale` 等待更新提示）。
- **Preserve**：静态稳定波形省电、VoiceOver 完整语义播报、断连启动清理残留活动。
- **Adapt（`#30`）**：深链接改用 Mumbo URL 契约；Android 对应 Foreground Service 持续通知。
