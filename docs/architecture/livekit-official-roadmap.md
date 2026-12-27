# LiveKit Official Examples & Docs Technical Roadmap (Post-`#205`)

> Master Tracking Issue: [`#234`](https://github.com/mumbo-org/mumbo/issues/234) (Part of `#18`; Related to `#201`, `#206`–`#219`)

本路线图基于 **LiveKit 官方文档（`docs.livekit.io`）与官方示例/伴生服务仓库**，整理 Mumbo 在 `#205`（`88df1e9`）之后的工程实现方法论与分阶段（P0 / P1 / P2）落地顺序，作为 `docs/ARCHITECTURE.md` 与后续 ADR 的基准参考。

---

## 1. Background & Verified Baseline

已同步主干基线：
- `#203`（`f7a0797`）关闭 `#200`（Apple PTT hotkey、麦克风权限 UX、mute 回滚）。
- `#220`（`1239b95`）合入 `#206`（周期性 LiveKit Room → Presence 对账与幽灵用户清理）。
- `#230`（`f33e2da`）加固 Apple DAW 音频机架（无锁 DSP、4 轨与 Safe Mode）。
- `#221`（`30643be`）原子 `PATCH /api/v1/channels/{id}` 与哈希频道口令校验。
- `#223`（`9747ffd`）Apple Priority Speaker ducking 与基于 identity 的音频配置持久化。

经代码核查确认，Mumbo 服务端与 Apple 传输层已落地大量核心能力（Webhook + SSE、Twirp 管理 API、E2EE / 屏幕共享 / Streams 传输层、AUv3 插件机架、AI-Native MCP 与 5-Gate 真机 QA），但跨端仍存在若干真实断层：
- Linux 桌面适配器仍包裹 `MockVoiceTransport`
- `mumbo-voice` 的 E2EE / QoS / AudioProfile / 入站 RPC 尚未接线
- Android 与 Web 客户端存在 SDK / 能力缺口
- Apple `MumboUI` 尚未调用部分已就绪的传输层 API
- 自托管伴生服务（Agents / Egress / Ingress）与 HA 部署模板尚缺

本批 6 个零重复执行子 Issue 覆盖上述断层：

| Issue | Scope |
| --- | --- |
| `#226` | Linux `LiveKitVoiceAdapter` 接线与 SSE 同步 |
| `#227` | `mumbo-voice` E2EE / AudioProfile / RTCStats / 入站 RPC 与 C ABI |
| `#228` | Android E2EE / `MediaProjection` / `AudioSwitchHandler` / `AudioProcessor` / `RTCStats` / SSE |
| `#229` | Web `livekit-client` SDK / E2EE Worker / WebAudio 单用户混音 / SSE（严守 `mcp.ts` 零依赖） |
| `#231` | Apple `MumboUI` 接线（E2EE / 屏幕共享 / Streams / Ping / DeepLink / `isRecording`） |
| `#232` | 自托管 Agents Compose Profile、录制同意 / Ingress 契约与 `livekit-helm` HA 部署指南 |

---

## 2. Official LiveKit References & Patterns

- **Official Docs Roots**
  - `https://docs.livekit.io/home/client/data/` — Text/Byte Streams, Data Tracks, RPC, Participant Attributes
  - `https://docs.livekit.io/home/server/managing-participants` — RoomService / Twirp, permissions, `token_revocation`, Webhooks
  - `https://docs.livekit.io/home/self-hosting` — Firewall ports, TURN/TLS, Redis HA, Helm, Prometheus/Grafana, `regionaware`
  - `https://docs.livekit.io/agents/` — Agents, `lk.transcription`, `lk.chat`, `lk.agent.state`, `RoomAgentDispatch`, recording consent, OTel
- **Official SDK Repositories**
  - `https://github.com/livekit/client-sdk-swift` (`AudioManager.swift`, `Token/`, `Docs/ios-screen-sharing.md`)
  - `https://github.com/livekit/client-sdk-android` (`io.livekit.android.audio`, `io.livekit.android.e2ee`, `io.livekit.android.token`)
  - `https://github.com/livekit/rust-sdks` (`livekit`, `libwebrtc`, `webrtc-sys`, `rust-dev-client`)
- **Official Example Repositories**
  - `https://github.com/livekit-examples/meet`, `https://github.com/livekit-examples/livestream`, `https://github.com/livekit-examples/spatial-audio`
  - `https://github.com/livekit-examples/swift-example`, `https://github.com/livekit-examples/swift-example-collection`, `https://github.com/livekit-examples/swift-components-meet`
  - `https://github.com/livekit-examples/android-components-meet`, `https://github.com/livekit-examples/android-livestream`
  - `https://github.com/livekit-examples/agent-starter-python`, `https://github.com/livekit-examples/agent-starter-react`, `https://github.com/livekit-examples/agent-starter-swift`, `https://github.com/livekit-examples/agent-starter-android`
  - `https://github.com/livekit-examples/vision-demo`, `https://github.com/livekit-examples/realtime-vision-agent`
- **Official Companion Services & Deployment**
  - `https://github.com/livekit/agents`, `https://github.com/livekit/agents-js`
  - `https://github.com/livekit/egress`, `https://github.com/livekit/ingress`, `https://github.com/livekit/sip`
  - `https://github.com/livekit/livekit-helm` (`https://helm.livekit.io`)

---

## 3. Ten Business Domains & OSS `v1.14.1` Constraints

| 业务域 | 对应 Issue | 官方推荐模式与 API | 关键陷阱与 OSS `v1.14.1` 约束 |
| --- | --- | --- | --- |
| **1. 在场同步、Webhook 与幽灵清理** | `#206`、`#226`、`#228`、`#229` | Signed JWT Webhook（校验原始 raw body SHA-256）+ UUID / `createdAt` 幂等 + `ListRooms` / `ListParticipants` 定期对账 + `GET /api/v1/events` SSE | 重试保序但仍须幂等；重启/丢包后靠对账清理幽灵用户 |
| **2. 频道树 CRUD、口令与 ACL/RBAC** | `#207`、`#209`、`#210` | `RoomService` Twirp `UpdateParticipant`（动态 metadata / attributes / `VideoGrant`，同 `livestream` 升麦模式）、`MutePublishedTrack`（远程解除静音需 `enable_remote_unmute: true` + `roomAdmin`）、`UpdateSubscriptions` / `SubscriptionPermission` | `Participant.attributes` 仅适用于低频状态（≤1 次/数秒；Cloud 限 64 KiB 应用属性） |
| **3. 身份认证、Token 刷新与冲突处理** | `#208`、`#211`、`#219` | `TokenSource`（`literal` / `custom` / `endpoint`）+ 短时 JWT（≤10m）+ `RemoveParticipant` 搭配 `revoke_token_ts` 吊销旧凭证；`singlePeerConnection: true` | **`TokenSource` 仅在首次建连或完全断开重连时调用**，会话中由信令推送刷新 JWT（观察 `onTokenRefreshed`）；`DUPLICATE_IDENTITY` 须区分双端抢占与断网自重连，禁止无限重连风暴 |
| **4. 音频引擎、热门控 PTT/VAD 与路由** | `#200`（已由 `#203` 合入）、`#212`、`#213`、`#226`、`#228` | Swift：`AudioManager.shared.setRecordingAlwaysPreparedMode(true)` + `set(microphoneMuteMode: .inputMixer)` + `LocalAudioTrack.mute()/unmute()`；Android：`AudioSwitchHandler`（`forceHandleAudioRouting`）；Rust：`NativeAudioSource` + `NativeAudioStream` + 应用层混音（如 `cpal`） | Swift 默认 `.voiceProcessing` / `.restart` 会切首音节；Rust `NativeAudioSource` 须 10–20 ms 定节奏推送防止 `RtcError::InvalidState`；Android 小端序 `ByteBuffer` |
| **5. DAW 插件机架与自定义 DSP** | `#214`、`#215`、`#228`、`#229` | Swift 变音/DSP 用 `AudioCustomProcessingDelegate`（`capturePostProcessingDelegate` / `renderPreProcessingDelegate`）；观测单轨 PCM 用 `AudioRenderer`（**只读**，须强引用）；Android 用 `AudioProcessorOptions`；Web 用 `webAudioMix` + `track.setWebAudioPlugins`（退出显式 `.disconnect()`） | Krisp 增强降噪（`@livekit/krisp-noise-filter`）为 **Cloud-only**，OSS 依赖 WebRTC AEC/NS/AGC 或端侧处理器（RNNoise / DeepFilterNet / AUv3） |
| **6. 多频道收听、频道链接与耳语** | `#217`、`#227`、`#228` | 自托管优先单 `Room` 订阅/权限控制；若必须多 `Room`，Swift 设 `isAutomaticConfigurationEnabled = false`，Android 副房用 `NoAudioHandler`，仅允许一个 `Room` 持有麦克风 | **OSS `v1.14.1` 无 `MoveParticipant` 与 `ForwardParticipant`**（Twirp 返回 `"not implemented"`）；跨频道转移走 `PerformRpc("mumbo.channel.switch")` + 短时 JWT |
| **7. 实时消息、文件流、数据轨与持久化聊天** | `#216`、`#229`、`#231` | 混合架构：后端 DB 作为历史/离线/跨房 PM/已读游标真源，房间内实时消息与预览走 `TextStreams`（`sendText`），临时文件走 `ByteStreams`（`sendFile`），连续高频有损遥测走 `DataTracks`（`publishDataTrack` / `tryPush`），请求响应走 `RPC`（~7s 超时 + 自定义 `RpcError`） | 以消息 ID / 客户端幂等键去重；普通异常在 RPC 中会折叠成错误码 `1500`；客户端 E2EE 开启时服务端不可读密文 |
| **8. SFrame E2EE、屏幕共享与可选视频** | `#227`、`#228`、`#229`、`#231` | Swift：`BaseKeyProvider(isSharedKey: true)` + iOS 17+ `SCContentSharingPicker` / macOS `MacOSScreenCapturer`；Android：`BaseKeyProvider` + 严格三步 `MediaProjection`（`FOREGROUND_SERVICE_MEDIA_PROJECTION`）；Web：`ExternalE2EEKeyProvider` + `livekit-client/e2ee-worker`；Rust：`E2eeManager` / `KeyProvider` / `DesktopCapturer` | **跨 SDK 互通致命陷阱**：字符串口令走 **PBKDF2**，原始字节走 **HKDF**；全端必须一致（含 `ratchetSalt` / `ratchetWindowSize` / `keyRingSize` / `keySize`），否则静默解密失败 |
| **9. QoS 统计、探测与监控** | `#218`、`#227`、`#228`、`#229`、`#231` | 客户端：`ConnectionQuality`（捕获 `Lost`）+ `RTCStats`（JS 仅 per-track `track.getRTCStatsReport()`；Rust `room.get_stats()` / `track.get_stats()`；Android `track.getRTCStats()`；Swift `track.getStats()`）；服务端：LiveKit Core `:6789/metrics`、`livekit_egress_available`、`livekit_ingress_available` | Apple 既有 `MumboServerPingTracker` / `MumboDeepLink` 需完成 UI 接线；禁止将 IP / JWT 暴露进诊断事件环 |
| **10. AI Agents、Egress/Ingress 与生产 HA** | `#232` | `RoomAgentDispatch` + `lk.chat` / `lk.transcription` / `lk.agent.state` + OTel；Egress 4 模式（`RoomComposite` / `Participant` / `TrackComposite` / `Track`）+ `room.isRecording`；Ingress（RTMP 转码 / WHIP `bypass_transcoding`）；`livekit-helm`（`hostNetwork: true`、Redis Sentinel/Cluster、`regionaware`） | **`7881/tcp` ICE-TCP 严禁置于 L7 TLS 终结器后**；E2EE 与服务端录制/转写互斥（`409 e2ee_incompatible_grant` / `e2ee_agent_forbidden` / `e2ee_recording_forbidden`）；SIP 敏感输入 RPC 在 OSS `v1.14.1` 返回 `ErrUnimplemented` |

---

## 4. Phased Execution Order (P0 → P1 → P2)

```mermaid
flowchart LR
  P0["P0: Stability & Contracts<br/>#206 (merged via #220), #208, #234"]
  P1A["P1a: Core Features<br/>#207, #209, #210, #211, #212,<br/>#214, #215, #216, #219"]
  P1B["P1b: Cross-Platform Parity<br/>#226 Linux, #227 mumbo-voice,<br/>#228 Android, #231 Apple UI"]
  P2["P2: Extensions & HA<br/>#213, #217, #218,<br/>#229 Web SDK, #232 Agents/HA"]

  P0 --> P1A --> P1B --> P2
```

- **P0（稳定性与基础契约）**：`#206`（已由 `#220` 合入）、`#208`（重复身份与 JWT 刷新）、`#234`（本总纲发布）。
- **P1（核心跨端对齐与主路径闭环）**：`#207`、`#209`、`#210`、`#211`、`#212`、`#214`、`#215`、`#216`、`#219` → `#226`（Linux 真实 adapter）、`#227`（`mumbo-voice` parity，依赖 `#219`）、`#228`（Android parity）、`#231`（Apple `MumboUI` 接线）。
- **P2（扩展平台、多房架构与生产伴生服务）**：`#213`、`#217`、`#218`、`#229`（Web SDK 绑定）、`#232`（Agents / Egress / Ingress 与 HA 指南）。

---

## 5. Verified Code Entrypoints

以下路径已在仓库中核查存在：

- **Server (`server/`)**
  - `server/internal/livekit/` (`rooms.go`, `rooms_acl.go`, `token.go`, `grants.go`, `moderation.go`, `rpc.go`, `data.go`, `agents.go`, `egress.go`, `ingress.go`)
  - `server/internal/api/events_stream.go`
  - `server/internal/channel/audio_profile.go`
- **Shared Rust Core (`core/`)**
  - `core/crates/mumbo-voice/src/` (`lib.rs`, `livekit_adapter.rs`, `ffi.rs`)
  - `core/crates/mumbo-voice/include/mumbo_voice.h`
- **Clients (`clients/`)**
  - `clients/apple/Sources/MumboLiveKit/LiveKitVoiceTransport.swift`
  - `clients/apple/Sources/MumboCore/ServerURLAndDeepLink.swift`
  - `clients/apple/Sources/MumboUI/`
  - `clients/android/core-voice/src/main/kotlin/com/mumbo/core/voice/LiveKitVoiceTransport.kt`
  - `clients/android/core-mcp/src/main/kotlin/com/mumbo/core/mcp/ClientMcpBridge.kt`
  - `clients/linux/src/voice.rs`, `clients/linux/src/api.rs`
  - `clients/web/src/session.ts`, `clients/web/src/mcp.ts`
- **Deployment (`deploy/`)**
  - `deploy/docker-compose.dev.yml`, `deploy/livekit.prod.example.yaml`, `deploy/README.md`
- **Architecture (`docs/`)**
  - [`../ARCHITECTURE.md`](../ARCHITECTURE.md)

---

## 6. Design Constraints & Non-Goals

- **Clean Upstream Fork Boundary**: 产品逻辑（频道树、ACL、JWT 签发、Webhook 对账）全部留在 `server/`，`mumbo-org/livekit` 保持 clean upstream `v1.14.1`。
- **No Cloud-Only Hard Dependencies**: 不把 LiveKit Cloud-only 能力（`MoveParticipant`、`ForwardParticipant`、Krisp NC、Agent Insights）作为自托管硬依赖。
- **Native-First**: 不引入 Electron、Flutter、React Native 或 WebView 替代各平台原生 UI / SDK 栈；UI 与媒体传输保持接口解耦。
- **Zero-Dependency MCP & Redaction**: 服务端与各客户端 MCP 桥接不新增第三方依赖，严禁泄露 `LIVEKIT_API_SECRET`、JWT、S3 凭证或 Ingress stream key。
- **Cross-Platform Contract Sync**: 新增或变更 API 与 MCP 契约必须同步 `protocol/openapi.yaml`、`protocol/mcp.yaml`、`server/`、`core/` 与各客户端。
- **No Duplicate Execution**: 不重复拆分已存在的 `#206`–`#219` 或已由 `#203` 关闭的 `#200`。
