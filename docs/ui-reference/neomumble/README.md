# NeoMumble UI Reference Kit（视觉与交互参考包）

> **来源基线**：`HOTXIANG/mumble-iphoneos`（iOS 17+ / macOS 14+，SwiftUI + Liquid Glass，仅包含合成演示数据与开源品牌视觉参考）。  
> **用途定位**：本目录为 `HOTXIANG/mumbo` 全平台客户端（`clients/apple/`、`android`、`windows`、`linux`、`web`）提供**永久 UI 视觉与交互参考**，而非要求直接复制 Murmur / MumbleKit 的业务字段或协议逻辑。
>
> 相关文档：
> - 需求拆解与待决策总览：Issue `#18`（子单 `#19`–`#32`）
> - SwiftUI 迁移审计：[`../../architecture/neomumble-ui-migration.md`](../../architecture/neomumble-ui-migration.md)
> - 设计令牌与布局尺寸：[`design-tokens.md`](design-tokens.md)
> - 页面与组件图谱（含 macOS / 管理页线框）：[`screens-catalog.md`](screens-catalog.md)
> - 频道编辑/移动、密码入房、详情页（受限 Markdown）与服务器级置顶/隐藏规范（`#296`）：[`channel-management.md`](channel-management.md)

---

## 1. Glass Logo 视觉参考（`assets/`）

| Dark Mode (`logo-dark-glass.png`) | Light Mode Purple (`logo-purple-glass.png`) | Light Mode Bright (`logo-bright-glass.png`) |
| :---: | :---: | :---: |
| ![Logo Dark Glass](assets/logo-dark-glass.png) | ![Logo Purple Glass](assets/logo-purple-glass.png) | ![Logo Bright Glass](assets/logo-bright-glass.png) |

---

## 2. Welcome & VAD Onboarding（欢迎页与首次开麦引导）

| iPhone Dark | iPhone Light | VAD Onboarding (Dark) |
| :---: | :---: | :---: |
| ![Welcome Dark](screenshots/iphone-welcome-dark.png) | ![Welcome Light](screenshots/iphone-welcome-light.png) | ![VAD Onboarding](screenshots/iphone-vad-onboarding-dark.png) |

- **Preserve**：品牌双层微光 Glass Logo、清晰的首屏操作层级、三色实时 VAD 阈值引导条、**冷启动/欢迎页严禁开麦**（`#27`）。
- **Adapt**：控制面 URL / Deep Link 取代 `host:port + serverPassword`（`#20`）；VAD/NS/AEC 策略待 `#27` 拍板。

---

## 3. Server Directory（收藏服务器列表）

| iPhone Dark | iPhone Light |
| :---: | :---: |
| ![Favourites Dark](screenshots/iphone-favourites-dark.png) | ![Favourites Light](screenshots/iphone-favourites-light.png) |

- **Preserve**：`ClearGlassModifier` 圆角行（iOS `27pt` / macOS `18pt`）、右侧 RTT 延迟色彩分级（绿 `≤125ms` / 黄 `≤250ms` / 红 `>250ms`）与 `cur/max` 人数徽标、离页即停探活生命周期。
- **Adapt**：移除 X.509 证书状态盾牌与 Murmur UDP ping（`#19` / `#20`）。

---

## 4. Connected Channels & Messages（已连接频道树与消息流）

| Channels Dark | Channels Light | Messages Dark | Messages Light |
| :---: | :---: | :---: | :---: |
| ![Channels Dark](screenshots/iphone-channels-dark.png) | ![Channels Light](screenshots/iphone-channels-light.png) | ![Messages Dark](screenshots/iphone-messages-dark.png) | ![Messages Light](screenshots/iphone-messages-light.png) |

- **Preserve**：当前所在频道绿色高亮发光、顶栏紧凑 `Deafen / Mute` 与断开按钮（红/橙语义区分）、底部悬浮胶囊双 Tab、消息粘性分组与 `24pt` 吸底阈值。
- **Adapt**：补齐未接入过滤的频道搜索（`#22`）；消息持久化、附件存储与富文本格式待 `#24` 决策。

---

## 5. iPad Split-View（平板分栏参考）

| Welcome Split (Dark) | Channels + Messages Split (Dark) | Channels + Messages Split (Light) |
| :---: | :---: | :---: |
| ![iPad Welcome Split Dark](screenshots/ipad-welcome-split-dark.png) | ![iPad Split Dark](screenshots/ipad-channels-messages-split-dark.png) | ![iPad Split Light](screenshots/ipad-channels-messages-split-light.png) |

- **Preserve**：宽屏迟滞阈值切换（失活 `< 602pt` / 激活 `> 626pt`）、`usesTabletLayout` 根环境值传递、左侧频道树 + 右侧实时聊天的双栏协同体验。

---

## 6. Preferences & DAW Audio Plugin Mixer（设置与音频机架）

| Preferences (Dark) | Preferences (Light) | Audio Settings | Notifications | Logs | About |
| :---: | :---: | :---: | :---: | :---: | :---: |
| ![Prefs Dark](screenshots/iphone-preferences-root-dark.png) | ![Prefs Light](screenshots/iphone-preferences-root-light.png) | ![Audio Prefs](screenshots/iphone-preferences-audio-dark.png) | ![Notifications](screenshots/iphone-preferences-notifications-dark.png) | ![Logs](screenshots/iphone-preferences-logs-dark.png) | ![About](screenshots/iphone-preferences-about-dark.png) |

| Mixer (iPhone Dark) | Mixer (iPhone Light) | Mixer (iPad Dark) |
| :---: | :---: | :---: |
| ![iPhone Mixer Dark](screenshots/iphone-mixer-dark.png) | ![iPhone Mixer Light](screenshots/iphone-mixer-light.png) | ![iPad Mixer Dark](screenshots/ipad-mixer-dark.png) |

- **Preserve**：分组导航清晰的偏好设置、细粒度事件通知开关、5 级分级日志开关、4 固定轨 + 动态用户轨插件机架与 Safe Mode 保护。
- **Adapt**：移除 `WeakNetwork*` / `ForceCELTMode` / `NetworkForceTCP` / X.509 证书管理页；补齐桌面端输出设备选择（`#28`）；LiveKit 音频挂接点与跨平台插件方案见 `#29` / `#31`。

---

## 7. Live Activity & Dynamic Island（实时活动与灵动岛）

| 双胶囊发言态 | 双胶囊闭麦态 | 双活动分体态 | 展开态 | 陈旧待更新态 | 锁屏长名称 | 锁屏大字号 |
| :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| ![Dual Speaking](screenshots/live-activity-dual-speaking.png) | ![Dual Muted](screenshots/live-activity-dual-muted.png) | ![Dual Island](screenshots/live-activity-dual-island.png) | ![Expanded](screenshots/live-activity-expanded.png) | ![Stale](screenshots/live-activity-expanded-stale.png) | ![Long Names](screenshots/live-activity-lock-long-names.png) | ![Large Type](screenshots/live-activity-lock-large-type.png) |

- **Preserve**：静态稳定波形（省电）、长名称省略保护、动态字体上限 `xLarge`、`isStale` 明确视觉反馈、完整 VoiceOver 标签（`#30`）。
- **Note**：Android 端对应 Foreground Service 持续通知与媒体/通话样式卡片（`#5` / `#32`）。

---

## 8. macOS Desktop（macOS 原生窗口参考）

| Welcome (Dark) | Welcome (Light) |
| :---: | :---: |
| ![macOS Welcome Dark](screenshots/macos-welcome-dark.png) | ![macOS Welcome Light](screenshots/macos-welcome-light.png) |

| Favourite Servers (Dark) | Favourite Servers (Light) |
| :---: | :---: |
| ![macOS Favourites Dark](screenshots/macos-favourites-dark.png) | ![macOS Favourites Light](screenshots/macos-favourites-light.png) |

| Connected Split-View (Dark) | Connected Split-View (Light) |
| :---: | :---: |
| ![macOS Channels + Messages Dark](screenshots/macos-channels-messages-split-dark.png) | ![macOS Channels + Messages Light](screenshots/macos-channels-messages-split-light.png) |

| Settings — General (Dark) | Settings — Input Setting (Dark) |
| :---: | :---: |
| ![macOS Settings General](screenshots/macos-preferences-general-dark.png) | ![macOS Settings Input](screenshots/macos-preferences-input-dark.png) |

| DAW Audio Plugin Mixer (Dark) | DAW Audio Plugin Mixer (Light) |
| :---: | :---: |
| ![macOS Mixer Dark](screenshots/macos-mixer-dark.png) | ![macOS Mixer Light](screenshots/macos-mixer-light.png) |

| Mumbo VAD Onboarding (Light) | Mumbo VAD Onboarding (Dark) | Mumbo Audio Settings (Light) | Mumbo Audio Settings (Dark) |
| :---: | :---: | :---: | :---: |
| ![Mumbo VAD Onboarding Light](screenshots/macos-vad-onboarding-light.png) | ![Mumbo VAD Onboarding Dark](screenshots/macos-vad-onboarding-dark.png) | ![Mumbo Audio Settings Light](screenshots/macos-preferences-audio-light.png) | ![Mumbo Audio Settings Dark](screenshots/macos-preferences-audio-dark.png) |

- **Preserve**：macOS 紧凑行高 `24pt`、默认主窗 `1100×820`（最小 `480×400`）、原生标题栏与右上方 `Deafen / Mute / Disconnect` 胶囊控制组、9 标签页 `Settings` 窗口（含输入设备选择、`Mono / Stereo Pair` 声道映射与 `Show VAD Tutorial Again`）、独立 `960×640` DAW 插件混音器窗口（左侧 `IN`/`MON`/`M1`/`M2` + 底部 `Buffer 256` / `Plugins`，右侧 `Track Sends` 与可变插入槽位）。
- **Mumbo Apple Baseline (`#298`)**：已落地三模式传输切换（`Voice Activity` / `Push to Talk` / `Continuous`）、`Silence Hold`（`0–300 ms`，步进 `10 ms`）、`Input Mic Gain`（`0–200%`，`>90%` 峰值起 C1 连续软限幅保护，`#27-D3=B`）、`Sidetone` 开关与音量（`0–100%`，仅持久化偏好，AU 侧音 DSP 路由另行排期），以及 `VADOnboardingView`（通过 `5s` preserve token 与 `inputSettings` 无缝交接本地麦克风监听；冷启动 Welcome 页严禁开麦）。注：上述 4 张 Mumbo 截图为离屏非激活窗口渲染（合成数据），实际激活态下 `Continue` 胶囊与滑块轨道呈系统强调色/靛蓝。
- **Adapt**：移除 X.509 `Certificates` 标签页（`#19`），补齐桌面端输出设备选择器（`#28`）；Windows WinUI 3 与 Linux GTK4/libadwaita 端须使用各自原生 UI SDK 复刻 macOS 端的视觉效果、双栏布局、材质层次、语义色与交互逻辑（遵循 [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) 与 `#32`）。

---

## 使用约束

1. 截图均为 NeoMumble 实机/模拟器合成演示数据，不包含个人凭据或私有地址。
2. 遵循 [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) 与 [`ADR-0002`](../../adr/0002-native-client-sdks.md)：所有新增/改版 UI 均须先在 Apple 平台按 Apple 规范、美学与人机工效设计实现，并将截图、布局尺寸与交互逻辑归档至 `docs/ui-reference/`；其他平台须在保持各自原生 UI SDK 栈的前提下，模仿复刻 Apple 端的视觉效果、材质层次、间距比例、语义色与交互逻辑（仅系统级窗口控制、托盘、通知与权限弹窗等 OS 壳层按平台惯例适配）。
3. 本目录所有 PNG 均已做尺寸与体积优化，总体积保持轻量以友好控制仓库大小。
