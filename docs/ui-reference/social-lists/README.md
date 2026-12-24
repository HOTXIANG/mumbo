# Local Social Lists & User Notes UI Reference（Apple 基准规范）

> **来源基线**：`clients/apple/`（macOS 14+ / iOS 17+，SwiftUI + Liquid Glass / Material 分层）。  
> **关联 Issue**：`#297`（Part of `#26`，决策 `#26-D1=A`、`#26-D2=B`）。  
> **跨端规范**：Android / Windows / Linux / Web 须严格遵循 [`docs/UI_DESIGN_RULES.md`](../../UI_DESIGN_RULES.md) 与 [`docs/ui-reference/neomumble/design-tokens.md`](../neomumble/design-tokens.md)，使用各自原生 UI SDK 忠实复刻以下视觉效果、布局比例、语义色彩与交互逻辑（禁止套壳 WebView/Electron/Flutter）。

---

## 1. Screenshots（浅/深色合成数据截图）

> [!NOTE]
> **Pending macOS Runner Capture**：本 PR 在 Linux 主机环境中编写，缺少 macOS 14+ / Xcode / SwiftUI `ImageRenderer` 离屏截图工具链。待在 macOS 环境运行截图归档后，将按以下清单补充纯合成演示数据的浅/深色 PNG 截图至 `docs/ui-reference/social-lists/screenshots/`：

| 状态 | Light Mode | Dark Mode |
| --- | :---: | :---: |
| Channel Tree — Friend Highlight + Custom Note + Ignored Row | *Pending macOS capture* (`screenshots/channel-tree-social-light.png`) | *Pending macOS capture* (`screenshots/channel-tree-social-dark.png`) |
| Channel Tree — User Context Menu（Add Friend / Edit Note / Ignore / Unmute Override） | *Pending macOS capture* (`screenshots/user-context-menu-light.png`) | *Pending macOS capture* (`screenshots/user-context-menu-dark.png`) |
| Channel Tree — Edit Note Popover（`UserNoteEditorPopover`） | *Pending macOS capture* (`screenshots/user-note-popover-light.png`) | *Pending macOS capture* (`screenshots/user-note-popover-dark.png`) |
| Messages View — Friend Highlight + Note Badge（Ignored Sender Suppressed） | *Pending macOS capture* (`screenshots/messages-social-light.png`) | *Pending macOS capture* (`screenshots/messages-social-dark.png`) |

---

## 2. Layout Metrics & Design Tokens

| 组件 / 元素 | 尺寸 / 圆角 / 间距 | 字体 / 字重 | 材质 / 语义色 |
| --- | --- | --- | --- |
| 频道树好友行高亮 (`UserRowView`) | 圆角 `6pt`，内边距 `2v / rowPaddingHorizontal`，描边 `1pt` | `MumboChannelMetrics.fontSize`（`.medium`；说话时 `.semibold`） | 说话态优先沿用 `.green@0.11` / 边框 `.green@0.28`；非说话好友行填充 `.pink@0.08`，边框 `.pink@0.24`，用户名 `.pink` |
| 好友徽章图标（频道树 / 消息） | 频道树 `10pt`；消息头 `9pt` | SF Symbol `heart.fill` | `.pink`（与 `.yellow` Priority Speaker `star.fill`、`.cyan` 自己、`.green` 说话态严格区分） |
| 自定义备注展示（频道树） | 与用户名同行拼接 `"\(displayName) (\(note))"`，后附 `9pt` `note.text` 图标 | 同行 `lineLimit(1)` + `.truncationMode(.tail)` | 图标 `.secondary`，悬浮提示 `"Note: <note>"`；清空备注后回退为纯服务器显示名 `displayName` |
| 自定义备注胶囊（`MessagesView`） | 胶囊内边距 `5h / 1v`，图标 `8pt` `note.text` + 文本间距 `3pt` | `.caption2`，`lineLimit(1)` | 前景 `.secondary`，背景 `.primary@0.08` (`Capsule`) |
| 消息好友气泡 (`MessagesView`) | 圆角 `14pt`，内边距 `12h / 8v`，描边 `1pt` | 发送者名 `.caption.weight(.semibold)`，正文 `.body` | 好友消息背景 `.pink@0.12`，边框 `.pink@0.28`，发送者名 `.pink` + 左侧 `heart.fill` |
| 被屏蔽用户行 (`UserRowView`) | 行整体透明度 `0.62`，右侧状态图标区 `11pt` `eye.slash.fill` | 用户名 `.secondary` | 状态图标 `.secondary`，若已手动解除语音静音则 tooltip 提示 `"Ignored (chat hidden; voice manually unmuted)"` |
| 备注编辑弹窗 (`UserNoteEditorPopover`) | 宽 `280pt`，内边距 `16pt`，元素间距 `12pt` | 标题 `.headline`，字符计数与说明 `.caption2.monospacedDigit()` | `.roundedBorder` 输入框，上限 `200` 字符；按钮含 `Clear Note`（`.destructive`）、`Cancel`、`Save`（`.borderedProminent`） |
| 音频与社交弹窗 (`UserAudioSettingsPopover`) | 宽 `280pt`，内边距 `16pt`，分组间距 `12pt` | 开关标准样式，说明 `.caption2` | 顶部含 `Friend` 粉色胶囊；包含 `Local Friend`、`Ignore User` 开关与内联 `User Note` 输入/保存/清空；当被屏蔽但手动解除静音时显示橙色提示 |

---

## 3. Interaction & State Logic（交互与数据不变量）

1. **严格规范主键 (`(canonicalServerKey, userIdentity)`)**：
   - 所有本地好友、屏蔽条目（含语音解除静音覆盖标记）与用户备注均按 `(canonicalServerKey, userIdentity)` 持久化至 `MumboPreferencesStore`（存储键 `mumbo.prefs.participantSocial.v1`）。
   - `canonicalServerKey` 优先使用 `server-id:<server_id>`，缺省回退至 `MumboServerURLNormalizer.canonicalKey(baseURLString)`；**严禁**使用 X.509 `userHash` 或瞬态 LiveKit `participant.sid`。
   - 默认条目（`!isFriend && !isIgnored && !ignoreVoiceUnmuteOverride && note == nil`）与空服务器桶自动裁剪；遇到损坏 JSON 或旧版扁平结构时安全降级、禁止跨服泄漏。
2. **屏蔽与本地语音静音联动 + 独立手动解除静音覆盖 (`#26-D2=B`)**：
   - 屏蔽用户（`Ignore User`）立即隐藏其频道消息、私聊（PM）消息及实时 Text Stream，并默认开启该用户的本地语音静音（`ignoreVoiceUnmuteOverride = false`）。
   - 用户可在右键菜单（`Unmute Locally (Override)`）或音频弹窗中对该被屏蔽用户手动解除语音静音：此时持久化 `ignoreVoiceUnmuteOverride = true`，语音恢复播放，但**聊天/私聊屏蔽保持生效**，且重连或重启后均保持该独立覆盖状态。
   - 取消屏蔽（`Unignore User`）后恢复聊天可见性，并将语音静音状态回退至屏蔽前的非屏蔽本地静音偏好。
   - 无法屏蔽或将自己加为好友，且自己的消息永不被本地屏蔽过滤。
3. **自定义备注与清空回退**：
   - 保存备注时自动去除首尾空白并截断至 `200` 字符；传入空字符串或纯空白等效于清空（`nil`）。
   - 清空备注后，频道树与相关展示标签立即回退至用户的服务器原始 `displayName`。
4. **单 Popover 互斥**：
   - `ChannelTreeView` 使用统一的 `UserPopoverTarget(participantID, kind: .audio | .note)` 状态驱动 `.popover(item:)`，避免 macOS/iOS 上同视图挂载双 `.popover` 导致的状态冲突。

### Accessibility / VoiceOver 标签
- 好友图标：`"Friend"`。
- 备注图标 / 胶囊：`"Custom note: <note>"` / `"Note: <note>"`。
- 屏蔽状态图标：`"Ignored user"`，tooltip 区分默认静音与手动解除静音覆盖。
- 右键菜单项：`"Add Friend"` / `"Remove Friend"`、`"Add Note…"` / `"Edit Note…"`、`"Clear Note"`、`"Ignore User"` / `"Unignore User"`、`"Unmute Locally (Override)"`。
