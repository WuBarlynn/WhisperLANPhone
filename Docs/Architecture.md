# 现有架构与优化顺序

本页描述拆分后的源代码。当前版本为 Mac 0.6.1（22）与 iPhone 0.6.1（25），媒体协议 v4/v5。双向字幕已有自动化协议、调度与导出证据，但真机、长会与完整 V2 P0 验收尚未完成。

## 1. 从声音到字幕

```mermaid
flowchart TD
    A["Mac 系统声音"] --> S["系统音频引擎"]
    B["Mac 麦克风"] --> M["麦克风引擎"]
    S --> H["Mac LANHub"]
    M --> H
    H -->|"两路 PCM"| R["iPhone MediaReceiver"]
    R --> Q["分段和公平调度"]
    Q --> W["单个 WhisperKit 模型"]
    W -->|"草稿与定稿"| F["手机时间线"]
    W -->|"字幕回传"| C["Mac CaptionStream"]
    C --> D["Mac 主窗和历史"]
    C --> T["Mac 翻译调度"]
    T -->|"原文与语言对"| P["手机 Apple Translation"]
    P --> F
    P -->|"原文与译文"| D
```

图中跨设备箭头共享同一条认证 WSS 连接。Mac 监听，iPhone 主动连入。计算交给手机后，Mac 仍执行采集、格式转换、文本调度和绘制。权重由手机直接按固定清单获取，局域网不发送模型。关闭 iPhone 模式后回到原 Mac 功能。

| 层 | 源码入口 | 现有责任与边界 |
| --- | --- | --- |
| Mac 服务 | `WhisperCaptionApp.swift`、`RemoteInference/IPhoneSettingsCard.swift` | 启动读持久化开关，监听与设置页面解耦。二维码或文字配对需 Mac 确认。 |
| Mac 采集 | `Capture/SystemCapture.swift`、`MicCapture.swift`、`CaptureAudioBudget.swift` | 保留 Process Tap 与独立麦克风。远程路径各自有界，捕获侧预算为 32,000 个样本。 |
| Mac 适配 | `RemoteInference/RemoteInferenceCoordinator.swift` | 每源一个 RemoteWhisperEngine，复用一条媒体会话。约 1,600 样本拼一帧，结束时冲刷尾音。远端字幕语言当前固定为英语。 |
| 连接 | `LANHub.swift`、`LANClient.swift`、`IdentityStore.swift`、`WebSocketPeer.swift` | 配对信息保存在钥匙串。TLS 证书固定和双向认证后才开始媒体传输。使用 Bonjour 发现，不依赖发现结果建立信任。 |
| 媒体 | `PCMFrame.swift`、`MediaSession.swift`、`MediaTransport.swift` | 各路独立的流 ID、序号、16 kHz 单声道 S16LE 采样坐标和 ACK。每路最多一个在途帧，常规 100 ms、单帧最多 200 ms。 |
| 手机调度 | `DualAudioBuffer`、`PreviewCadence.swift` | 一个正在解码的片段，每路最多一条排队的定稿。定稿优先，同优先级轮转。实时预览根据解码耗时和热状态调整。 |
| 手机模型 | `PhoneModelController.swift`、`InferenceEngine.swift`、`ModelCatalog.swift` | 下载、校验、选择、独占加载与清理。普通、流式和文件识别最终均进入 SerialWhisper。当前只加载三种 .en 模型之一。 |
| Mac 字幕 | `LiveCaption/CaptionStream.swift`、`BubbleSplitter.swift` | 草稿用段 ID 替换，空定稿撤回。定稿交给 Mac 分泡器，可能拆成多泡或合并多个段，产生新的气泡 ID。历史保留在 Mac。 |
| 翻译 | `CaptionTranslator.swift`、`LANHub.translate`、`PhoneTranslator.swift` | Mac 按单个目标语言选择候选。系统声音自动、麦克风手动。手机单任务本地翻译，分句结果先更新手机，再将整条原文及合并译文返回 Mac。 |
| 显示 | `CCHUDController.swift`、`PhoneCaptionFeed.swift`、`PhoneView.swift` | Mac 主窗可呈现两路，CC 条只取系统侧最近两条。手机以音频起点排序，系统左、麦克风右，按句末标点分泡。 |

Mac 应用源码从 `WhisperCaption/WhisperCaption/` 查找，手机从 `Apps/WhisperLANPhone/` 查找。共享源码从 `Packages/<包名>/Sources/<包名>/` 查找。

## 2. 当前协议与故障处理

- 控制消息 `WireMessage` 为 v1，顶层 `session_id` 为空，body 最多 16 个标量字段。除特定到期时间字段外使用字符串，单值上限 4,096 UTF-8 字节。媒体消息 `MediaMessage` 另用 v4，含 `sessionID`。PCM 二进制帧维持 v1。
- `start` 必须有 system，可选 microphone。`ready` 只接受 `base.en/small.en/medium.en`、`language=en` 和容量 32,000。每路 ACK 必须精确确认该帧终点。容量字段不代表已经实现滑动窗口。
- `caption` 带 streamID、segmentID、start、end、revision、isFinal 和 text。单段不超过 128,000 样本，即 8 秒。修订范围 1…4096，文本上限 16,384 字节。定稿不可被草稿回写。单个 4/6/8 秒识别段和手机阅读气泡是不同单位。
- 手机可在约 1 秒新音频后尝试预览，负载高时降到约 2 或 4 秒。收集至少 1 秒且连续静音约 600 ms 可以结束片段。开始处理的时点不等于可见字幕时间。
- Mac 翻译器扫描最近 64 条及显式手动请求，每次一个在途请求。手机将单请求分为最多 32 段，缓存上限 48 个翻译片段。手机 55 秒、Mac 60 秒是异常上限，不是延迟目标。系统 API 取消后可能仍占用解码位置。
- 正常 Stop 应保留尾帧并等待各流完成。断线、后台、严重过载会明确停止。自动重连只恢复控制通道，同一次手动连接最多重试 5 次。没有无缝补音、完整滑动窗口或证书轮换。

## 3. 可直接排期的优化

| 优先级 | 观察到的风险 | 具体动作 | 判断收益的证据 |
| --- | --- | --- | --- |
| P0 | 新检出缺少早期工作区缓存，历史日志容易被误当作当前验证 | 两仓独立锁版本，使用单项目入口，在可取依赖的环境从空目录构建。补齐过时的逗号断句测试预期 | 两个干净检出的构建日志、构建号、哈希、共享清单 |
| P0 | Mac 限定英语且按全局译入语言调度 | 按[双向字幕方案](InterpreterPlan.md)贯通每路语言、翻译资格和结果校验 | 英语和中文同说时方向错误数、来源错配数均为 0 |
| P0 | Mac 定稿气泡 ID 与手机段 ID 不同。同文、长句、截图切分后可能找错译文 | 传递原始段及修订范围。对已撤回、已淘汰、旧连接或同文歧义不做猜测性重绑 | 重放修订、重复短句和跨段淘汰，记录错绑和漏显 |
| P0 | Mac 可能把保留在聊天记录中的旧句再次送给新连接 | 将自动候选限定到活动会话，历史仅允许明确的手动请求。切换聊天或设备时取消旧任务 | 换设备后没有旧会话自动请求，手动行为仍可追溯 |
| P1 | 预览、排队和翻译等待混在一起，无法定位慢点 | 按来源记录采集、ACK、就绪、解码、首字、定稿、翻译及渲染。以计数和时间代替正文日志 | 分路 P50/P95、队列峰值、预览合并数、热状态和降频次数 |
| P1 | Mac 仍按 100 ms 扫描候选，Hub 每 20 ms 轮询回复。相反语言交替时会频繁重建手机会话 | 用有界事件驱动调度和单次完成回调，隔离语言对准备失败。保持实际翻译调用串行 | 空闲无重复唤醒，单路失败时另一方向仍能出译文 |
| P1 | 慢网络下每帧等待 ACK 容易积压 | 先测 RTT 与各路队列斜率。证明确有瓶颈后再单独设计协商式 credit、连续确认、欠账上限和显式缺口 | 受控弱网下不丢帧、不重排、内存有界，过载明确提示 |
| P1 | 麦克风拾取扬声器，误把对方英语当成自己发言 | 耳机为参考基线。外放单列数据，先做输入电平和回声提示，再评估系统回声处理 | 外放误触发数和双讲漏识别率，禁用简单静音对方的方案 |
| P2 | 当前窗口隐藏描述容易让用户误解共享边界 | 标明隐藏仅为尽力处理。后续如做对外输出，独立订阅本人英文定稿，独立授权并能立即清空 | 软件内模式没有新增外发行为。未来另做真实接收端验证 |

Apple 对 [NSWindow.SharingType.none](https://developer.apple.com/documentation/appkit/nswindow/sharingtype-swift.enum/none) 的说明不支持把该值当作可靠的防录屏机制。当前阶段不改变全局窗口设置，也不引入会议平台功能。
