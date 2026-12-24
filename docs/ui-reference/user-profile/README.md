# User Profile Inspector, Avatar Cache & Bio Editor UI Reference（Apple 基准规范）

> **来源基线**：`clients/apple/`（macOS 14+ / iOS 17+，SwiftUI + Material/Glass 分层，纯合成演示数据）。  
> **关联 Issue**：`#327`（Apple 实现与参考归档，已通过 PR `#364` 合入），前置后端 API：`#350`（`31d1296`），前置聊天/附件/Markdown 基线：`#325`（`1ed1edc`）。  
> **截图归档**：`#365`（已通过 macOS `NSHostingView` + `cacheDisplay` 2× Retina 离屏渲染归档全套浅/深色 PNG 截图）。  
> **跨端规范**：Android / Windows / Linux / Web 须严格遵循 [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) 与 [`docs/ui-reference/neomumble/design-tokens.md`](../neomumble/design-tokens.md)，使用各自原生 UI SDK 忠实复刻以下视觉效果、布局比例、语义色彩与交互逻辑（禁止套壳 WebView/Electron/Flutter）。

---

## 1. Screenshots（浅/深色合成数据截图，2× Retina）

| 视图 / 状态 | Light Mode | Dark Mode | 尺寸 (px, 2×) |
| --- | :---: | :---: | :---: |
| 用户资料检查器弹窗 (`UserProfileInspectorPopover`) | ![Inspector Popover Light](screenshots/inspector-popover-light.png) | ![Inspector Popover Dark](screenshots/inspector-popover-dark.png) | `712 × 624` |
| 管理员重置简介确认弹窗 (`moderatorResetBioSheet`) | ![Reset Bio Sheet Light](screenshots/inspector-reset-bio-sheet-light.png) | ![Reset Bio Sheet Dark](screenshots/inspector-reset-bio-sheet-dark.png) | `856 × 580` |
| 偏好设置 Profile 标签页 — Edit（`PreferencesView`） | ![Preferences Profile Edit Light](screenshots/preferences-profile-edit-light.png) | ![Preferences Profile Edit Dark](screenshots/preferences-profile-edit-dark.png) | `1360 × 1220` |
| 偏好设置 Profile 标签页 — Preview（`RestrictedMarkdownView`） | ![Preferences Profile Preview Light](screenshots/preferences-profile-preview-light.png) | ![Preferences Profile Preview Dark](screenshots/preferences-profile-preview-dark.png) | `1360 × 1220` |
| 头像选择器 / 裁剪器（`SelfProfilePreferencesSection` — Avatar） | ![Avatar Picker Cropper Light](screenshots/avatar-picker-cropper-light.png) | ![Avatar Picker Cropper Dark](screenshots/avatar-picker-cropper-dark.png) | `1320 × 376` |
| 受限 Markdown 简介编辑器（`SelfProfilePreferencesSection` — Identity & Bio） | ![Bio Editor Light](screenshots/bio-editor-light.png) | ![Bio Editor Dark](screenshots/bio-editor-dark.png) | `1320 × 740` |

> **合成演示数据说明（零真实用户数据 / 零隐私信息）**：
> - 所有截图均由真实 `MumboUI` 组件通过 AppKit `NSHostingView` + `cacheDisplay` 离屏 2× Retina 渲染，并连接到仅返回内存合成 JSON 的 `URLProtocol`（域名采用 RFC 2606 保留域 `voice.example.test` / `mumbo.example.test`）。
> - 示例角色为合成账号：`@maya_chen`（`Maya Chen`，青蓝渐变几何 `MC` 占位头像）与 `@alex_rivera`（`Alex Rivera`，珊瑚橙渐变几何 `AR` 占位头像，`Priority` 徽标与说话中绿色光环）。
> - **零**真实照片、邮箱、密码、Bearer Token、私有 IP 或本机路径。管理员重置简介弹窗中的 Bearer Token 输入框保持空态占位（`Reset Bio` 按钮按安全规则置灰）。
> - **渲染注记**：离屏非激活窗口中 macOS 开关与按钮呈中性灰态（激活态呈系统强调色）；`preferences-profile-*-dark.png` 顶部标签栏使用同标签原生 Dark Aqua AppKit `NSSegmentedControl` 渲染，以规避 macOS 27 离屏 `cacheDisplay` 对 `NSTabView` 顶栏 bezel 忽略 `darkAqua` 外观的已知渲染差异。

---

## 2. Layout Metrics & Design Tokens

| 组件 / 元素 | 尺寸 / 圆角 / 间距 | 字体 / 字重 | 材质 / 语义色 |
| --- | --- | --- | --- |
| 频道树行内头像 (`MumboAvatarView`) | `20×20pt` 圆形（跟随 `MumboChannelMetrics.contentHeight`） | 占位符 SF Symbol `person.fill`（`max(10, size * 0.52)`） | 未说话：`primary@0.08` 底 + `0.75pt primary@0.10` 描边；说话中：`green@0.22` 底 + `1.75pt .green` 描边 + `radius=4` 柔光 |
| Profile Inspector Popover (`UserProfileInspectorPopover`) | 宽 `300pt`，内边距 `16pt`，区块间距 `12pt` | 昵称 `.headline`（单行截断），`@identity` `.caption`（`.secondary`） | 系统原生 Popover 半透明材质（Light/Dark 自适应） |
| Inspector 头像 | `56×56pt` 圆形 | 同上占位符比例 | 与行内说话光环一致 |
| Inspector 状态胶囊 (`You` / `Priority`) | 内边距 `6h / 2v`，`Capsule()` | `.caption2.weight(.semibold)` | `You`: `.cyan`（文字 + `@0.14` 底）；`Priority`: `.yellow`（文字 + `@0.14` 底） |
| Inspector Bio 滚动区 | 最大高 `160pt`，`BIO` 标题间距 `6pt` | 标题 `.caption2.weight(.semibold)`；正文复用 `RestrictedMarkdownView` | 禁止 `WKWebView` 与原始 HTML；允许安全自动链接（`http`/`https`/`mailto`/`mumbo`） |
| Moderator Reset Bio 确认 Sheet | 宽 `380pt`，内边距 `20pt`，间距 `14pt` | 标题 `.headline`；说明 `.caption`（`.secondary`）；Token 提示 `.caption2` | 确认按钮 `.borderedProminent` + `.tint(.red)`；`SecureField` 输入仅驻留内存 |
| Preferences → Profile 头像预览 | `72×72pt` 圆形，与操作区横向间距 `16pt` | `@identity` `.subheadline.weight(.semibold)` | 支持 `Choose Image…`（`.borderedProminent`）、`Remove`（`.destructive`）与 `Center-crop to square` 开关 |
| Bio 编辑器（Edit / Preview 分段） | 最小高 `110pt`（Preview 最大 `180pt`），圆角 `8pt`，分段切换宽 `150pt` | 编辑 `.body`；计数器 `.caption2.monospacedDigit()` | Edit 背景 `systemGray5@0.55` + `1pt primary@0.10` 描边；Preview 背景 `systemGray5@0.45`；超限（`>2048` 字节）计数器与错误文案转 `.red` |

### 动效与过渡
- 行内说话光环过渡：`.easeOut(duration: 0.10)`。
- 头像加载完成后在后台批量解码（`MumboAvatarDecodeBatcher`，并发上限 4，LRU 上限 128）再回传主线程绘制，避免滚动与多用户切换掉帧；解码缓存键采用长度前缀 SHA-256 `(serverKey, identity, userID, versionKey, maxPixelSize)`，并在 `syncScope` / `clearServerScopedState()`（`sessionScopeGeneration` 递增）时清空缓存与取消在途解码任务，防止跨服/跨身份同 `userID` 头像复用泄露。

---

## 3. Interaction & State Logic（交互与安全不变量）

1. **头像上传前客户端离线压缩 (`MumboAvatarCompressor`)**：
   - 使用 Apple 原生 `ImageIO` / `CoreGraphics` 在 `Task.detached` 后台线程完成：EXIF 方向归一化、可选居中正方形裁剪、等比缩放至 `≤512 px`、剥离元数据并渐进压缩为 JPEG（`≤2 MiB`）。
   - 压缩成功后展示 `<W>×<H> · <Size> JPEG` 摘要；格式/尺寸不合规或文件损坏时展示可读错误，不发起上传请求。
2. **ETag 内存 + 磁盘二级缓存 (`MumboAvatarCache`)**：
   - 复用 `MumboAttachmentCache` 提供有界内存 LRU 缓存（默认 16 MiB），辅以有界磁盘缓存（默认 24 MiB，按修改时间近似 LRU 淘汰）。
   - 键名采用**长度前缀 SHA-256 摘要**（`serverKey`、`identity`、`targetUserID`），杜绝分隔符碰撞与路径穿越，磁盘文件名不包含原始用户名、服务器地址或 Bearer JWT。
   - **同服换号 / 切服强隔离**：`MumboSessionStore.clearServerScopedState()` 在切服或同服切换 `identity` 时清空 `userProfilesByID`、`avatarVersionsByID` 与 `avatarCache`（内存 + 磁盘）；所有异步请求返回后二次校验 `(serverKey, identity, activeJoinToken)` 未变再写回缓存，防止并发切换写回串缓存。
   - **条件请求省流**：带缓存 ETag 请求时发送 `If-None-Match`，服务端返回 `304 Not Modified` 直接复用缓存字节；已知 profile ETag 与缓存一致时跳过网络请求。
3. **受限安全 Markdown 简介（零 XSS / 零 `WKWebView`）**：
   - `UserProfileInspectorPopover` 与 `SelfProfilePreferencesSection`（Preview 模式）共用 `RestrictedMarkdownView(markdown:detectAutoLinks: true)`。
   - 客户端保存前与服务端同步校验：UTF-8 `≤2048` 字节（正确计入多字节中文/Emoji）、拒绝原始 HTML 标签及危险协议（`javascript:`、`vbscript:`、`data:text/html`）；即使展示历史数据，非白名单协议也不会渲染为可点击链接。
4. **Moderator Reset User Bio**：
   - 仅针对目标用户 `{id}` 调用 `DELETE /api/v1/admin/users/{id}/bio`，**严禁**回退使用普通 join JWT，**严禁**改动操作者自身简介。
   - 确认弹窗要求显式输入内存态 `Moderator / Admin Bearer Token`（不落盘、不写日志、异常信息自动脱敏为 `[redacted]`），并支持填写审计 `reason`。
5. **状态与容错覆盖**：
   - 未连接/未入频道：Preferences → Profile 显示空态提示，禁止提交。
   - Inspector 覆盖加载中（Spinner）、空简介（`No bio set.`）、加载失败（错误提示 + `Retry` 按钮）以及 `404` 无头像回退占位图。

### Accessibility / VoiceOver 标签
- 头像：`"<displayName> avatar"`。
- 重置简介按钮：`"Reset bio for <displayName>"`。
- 生物信息字节与显示名字符计数使用 `monospacedDigit()`，避免输入时数字抖动。
