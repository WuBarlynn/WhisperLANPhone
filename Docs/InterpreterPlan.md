# 中英双向实时字幕 · 开发规格

**状态为待开发。首期只在 WhisperCaption 主窗口和已配对的 WhisperLANPhone 时间线内显示。** 不新增会议平台接入、共享窗口、网页、虚拟摄像头、语音播报、自动发消息或远端观众。参会者不会因为开启此功能而自动看到字幕。后续另选交付方式。

## 一、用户体验与默认值

| 来源 | 谁在说 | 识别 | 自动翻译 | 展示 |
| --- | --- | --- | --- | --- |
| Mac 系统播放 | 对方 | 英语 `en` | 英语 → 简体中文 `zh-Hans` | 系统气泡中先英文、后中文 |
| Mac 麦克风 | 我 | 普通话 `zh` | 中文 → 英语 `en` | 麦克风气泡中先中文、后英文 |

例子：对方说 “Could we move the meeting to Friday?”，本地看到英文和“我们可以把会议改到周五吗？”；我回答“可以，但请改到下午三点。”，本地看到中文和 “Yes, but please move it to 3 p.m.”。译文允许等义表达。

1. 在 Mac 的 iPhone 识别设置新增“中英双向字幕”，默认关闭。保留原翻译总开关、麦克风开关与手动翻译。向用户展示两条方向，明确采集的是 Mac 麦克风。切换模式或识别语言需先 Stop 再 Start。
2. 双向模式下，翻译总开关开启才自动翻译。默认同时启用两路自动翻译，可单独取消某路。总开关关闭时两路仍转写，手动翻译沿用原入口且按该路目标执行。关闭自动翻译时取消待处理的自动任务，已完成历史保留。关闭麦克风时不采集、不发送该路，不以静音帧替代。
3. 不覆盖用户原来的目标语言偏好。离开双向模式恢复原设置。模式关闭、旧协议、Mac 本机/云引擎的行为保持不变。首期不尝试自动判别每句话的语种，不承诺任意中英混说。
4. 主窗与手机同一气泡内原文优先出现，翻译完成后原位补齐。预览用轻量样式，终稿去掉预览标记。允许空定稿撤回。中文句间不强插空格，逗号与分号不切泡。保留 Mac 的分泡设置。CC 字幕条仍只显示系统来源，禁止把两路混在同一条 CC 中。
5. 手机提示“多语模型已加载 / 需要下载 / 语言包未就绪 / 单路翻译暂停”。若翻译包不可用，原文继续，另一方向独立工作。模型本身不满足识别要求则开始采集前明确拒绝。提供用户主动切回英语模式的操作。

## 二、现有实现为什么无法直接打开中文

| 位置 | 当前限制 | 修改要求 |
| --- | --- | --- |
| 手机 `Tools/model_catalog.py`、`ModelCatalog.swift` | 固定三个英语模型，读取时要求正好 3 个条目 | 支持带明确能力的多语模型，保留旧清单兼容及逐文件校验 |
| 共享 `MediaSession.swift` 与 `LANClient.swift` | v4 ready 固定英语和 .en 名单，流描述没有语种 | 新增可协商的 v5 描述，保留原 v4 校验 |
| `MediaTransport.swift` 的 `StreamingTranscriber` 和普通回调 | 只交付样本和可选进度回调，丢失源信息 | 普通、流式、尾段、复用缓存都要带来源及语言上下文 |
| 手机 `PhoneModelController.bind`、`InferenceEngine.swift` | 所有请求进入同一 `language: "en"` 解码 | 单个多语模型，按任务传入 en 或 zh，识别任务固定为 transcribe |
| Mac `RemoteInferenceCoordinator.swift` | 支持列表仅 .en，生成 Caption 时强制 .en | 根据实际协商结果构造 .en/.zh。禁止仅扩展静态列表却仍把字幕标成英语 |
| Mac `CaptionTranslator.translateNextRemote` | 自动候选只取 system，目标为全局单值，草稿少于 4 字跳过 | 分路策略、中文短语阈值、双向公平调度、按修订丢弃过期回复 |
| 手机 `PhoneTranslator.swift` | 单个可替换的会话配置、单个失败语言对 | 分语言对维护就绪/失败状态，减少方向切换时的会话重建。保留实际计算串行 |
| Mac `BubbleSplitter` 与手机 `PhoneCaptionFeed` | Mac 气泡 ID 与 ASR 段 ID 不总相同 | 用来源、段、修订和覆盖范围确定归属。v4 保留已有保守匹配 |

## 三、技术方案

### 3.1 模型与语言包

- 首个候选为多语版 `openai_whisper-base`，同时评估 `openai_whisper-small`。用同一台目标手机的准确度、P95 延迟和热降频决定默认项。只常驻一个模型。避免中英文轮流装卸，也不同时运行两套模型。
- 用 WhisperKit 的 `.transcribe` 提供两路原文。手机 Apple Translation 负责两个方向。直接使用 Whisper 的 translate 任务无法同时满足保留中文原文和英语转中文的要求。
- 建议手机清单 v2 显式声明 `modelId`、`asrLanguages`、模型与 tokenizer 仓库及固定 revision、文件大小及 SHA-256。旧 v1 继续按英语白名单读取。不要通过删除 `.en` 后缀复用旧文件或分词器。新条目需校验实际文件及多语 token，绑定专属安装目录和 receipt。保留原模型、自动加载键和无网络回退的分词器补丁。
- 用 `LanguageAvailability.status(from:to:)` 分别预检 `en→zh-Hans`、`zh-Hans→en`。installed 可以准备会话，supported 进入用户确认下载流程，unsupported 提示该方向不可用。说明识别模型与系统翻译语言包需要分别准备。首次下载不计入暖机延迟。
- Whisper 的识别码用 `zh`，Apple 的简体中文用 `zh-Hans`，Mac 展示和既有历史使用 `Language.zh`。若识别返回繁体中文，保留原始文本；按实际脚本选择已支持的输入语言标记或先在翻译副本中规范化，保留原始内容用于结果匹配。不要全局重写现有 `Language.bcp47` 映射。

### 3.2 协议升级与兼容

v4 的 ready、语言和模型校验严格，直接修改字段会导致旧端中止。新增 v5 独立的消息类型和解码分支，控制与 PCM 继续维持 v1。不要向旧端发送未知的控制消息类型。

1. 新手机在已有 `auth.hello.body` 增加可选字符串 `media_versions="4,5"`。新 Mac 在完成现有认证后通过 `auth.ok.body` 返回双方支持的版本。只有认证成功且双方明确支持 5 才能选 v5。缺字段按只支持 4 处理。保留现有身份校验与证书固定。能力只用于选择格式，不授予权限。
2. 用户选双向、两端支持且模型具备能力时，Mac 在打开音频采集前发送 v5 start，手机返回逐流 ready。每路语言绑定在会话内不可变。来源、ID、模型、采样坐标和总容量都需校验。新旧组合只允许按 v4 英语路径工作。双向已选但能力不足时停止并提示升级，不自动改用英语、Mac 计算或云端。
3. v5 start 的建议结构如下。ID 为示例，不能写死。`target` 代表该路的译入语言，自动翻译开关只控制是否发送文本请求。

```json
{
  "version": 5,
  "type": "media",
  "sessionID": "6BD177D7-1638-48BA-A7B6-D656945334B8",
  "body": {
    "start": {
      "streams": [
        {"id": 17, "source": "system", "asr": "en", "target": "zh-Hans"},
        {"id": 18, "source": "microphone", "asr": "zh", "target": "en"}
      ]
    }
  }
}
```

4. v5 ready 回显绑定的流、实际模型、容量和每方向翻译状态。流 ID 非零、来源唯一且必须有 system。关闭麦克风只发一条流。`MediaCaption` 延续 segmentID、revision、isFinal 和起止坐标，按 streamID 查语言。若回包另带语言则必须与绑定一致。
5. 两份 `DualAudioBuffer` 当前复用了 v4 start 校验，提取纯流结构检查供两个版本共用。新结构在 `MediaSender`、`MediaReceiver`、`LANHub.startMedia`、`LANClient.receive` 全链路传递。保留原 ACK、限额、状态机和主动停止逻辑，首期不同时改音频流控。

### 3.3 识别、翻译与消息归属

**识别顺序**。建议引入只读 `RecognitionContext(sessionID, streamID, source, language, segmentID)`。每次调度用片段自己的 stream 构造，传到底层解码和回调。禁止先改全局当前语言再异步执行。普通、预览、流式进度和最终复用都使用同一上下文。复用条件至少包含会话、流、段、音频终点、模型和语言。换会话、模型或流时清理。

**调度顺序**。Mac 把自动任务限定到当前采集会话生成的气泡。每路至多保留一个最新草稿，定稿以有界 FIFO 管理，建议初值每路 8 条。手动请求优先但限制连续抢占；两路均有定稿时轮转，等待超过 1.5 秒的另一条活跃来源获得下一次机会。禁止无限积压或静默丢弃定稿，翻译队列满时该路显式降级为只显示原文并允许手动补译。识别及 ACK 不等待翻译。

**预览策略**。中文有 2 个有效汉字或英文有 4 个有效字符时可触发，稳定约 300 ms 后合并发送，定稿不设最小字数。“好”“不”“对”必须可译。连续改写只保留最新草稿。已在途的旧草稿可等待返回，但回包不得覆盖后来修订。展示只允许一块译文，完整覆盖优先于重叠短译文。

**翻译会话**。为两种方向各维护至多一个 SwiftUI 会话配置及独立 generation，按需准备。手机仍有一个全局的翻译执行位置，与 ASR 的单独计算位置分开。一次只允许一个在途翻译请求。准备任务遇到未安装语言包应快速返回该方向未就绪，避免整条通道等待下载。保留 55/60 秒异常兜底。若系统调用不响应取消，不并行启动新计算，显示“正在等待系统释放翻译”，原文继续。某一路语言包失败不能把另一方向加入失败名单。

**结果校验**。保持原 `translate.request/result/error` 和 `reply_to`。v5 在字符串 body 内增加 `media_session_id`、`stream_id`、`bubble_revision` 和 `spans`。`spans` 是序列化的紧凑 JSON 字符串，每项包含段 ID、原段 revision、段内 UTF-8 起止偏移和气泡原文 UTF-8 起止偏移，区间左闭右开。不要改 v1 顶层空 session_id。继续发送 `caption_id`、`audio_source`、`source`、`target`、`original`，返回时回显对应字段。遵守 16 字段、单值 4,096 字节和消息 65,536 字节上限。

- 在 `CaptionStream` 与 `BubbleSplitter` 保留从段到气泡的覆盖表。切泡时按原文偏移切分，合泡时追加。人工空格不强行归入某个识别段。跨段、emoji、组合字符的区间必须落在字符边界，验证片段文本相等。超限按句或字符边界分批，所有原文均保留。一个分批失败只影响对应范围。
- Mac 回填前校验活动连接、媒体会话、聊天 ID、来源、气泡 ID、修订、原文和当前语言方向。自动任务还应校验开关及策略代次。手动历史请求单独标记为用户操作，可回填所选历史条目，不写入新手机时间线。
- 手机用 `PhoneCaptionFeed.generation` 和覆盖表校验，撤回、淘汰、失效时不新建双语气泡。相同文字可复用译文计算缓存，归属必须按请求位置独立确定。清空、截图、切聊天和切设备后旧请求不得越界。v4 不具备覆盖表，继续使用保守归属规则。
- 延迟测量使用各自单调时钟。Mac 记录首个有声样本、终音、首个非空原文、首个译文、最终译文和绘制时刻。手机记录入队、解码、翻译计算及热状态。用不含正文的会话内短 ID 对齐，不直接相减两台设备的时钟。

## 四、分批提交与完成条件

| 批次 | 改动范围 | 交付与验收 |
| --- | --- | --- |
| 0 基线 | 分别干净检出两仓，恢复锁定依赖，记录现有性能与错误 | 通过 B 组，修订仅针对旧逗号规则的断言，保留英语路径 |
| 1 能力与模型 | 先做多语清单、tokenizer、离线单句解码与语言包预检 | M 组。模型不能胜任双路时提供测量结果再选型 |
| 2 媒体 | v5 握手与流描述、普通和流式识别、Mac 正确的语言及修订 | P、R 组。先不依赖翻译，能看到双路正确原文 |
| 3 翻译 | 分路策略、事件调度、覆盖表、单任务执行和异常恢复 | T、F 组，确认取消、重复和同文不串线 |
| 4 展示 | 主窗和手机双语气泡、状态、历史与导出 | U 组，不引入第三方字幕接收端 |
| 5 真机 | 新旧兼容、长会、弱网、外放、热量与电量 | Q 组。附证据，标注未测设备与限制 |

每一批修改两端共享代码后按 [Shared.md](Shared.md) 对齐。具体步骤、阈值、样例和报告格式见 [Acceptance.md](Acceptance.md)。回滚优先关闭双向开关并在下一次 Start 选择旧英语模型，保留旧配对、英语模型与历史，不回退数据格式或重建用户配置。

## 五、技术依据

- [OpenAI Whisper 模型表](https://github.com/openai/whisper#available-models-and-languages) 区分英语专用版与多语版。
- [Argmax Core ML 模型目录](https://huggingface.co/argmaxinc/whisperkit-coreml/tree/main) 可查多语 base 和 small。落地时固定实际 revision，不能把 main 当作校验版本。
- [Apple LanguageAvailability](https://developer.apple.com/documentation/translation/languageavailability) 与 [Translation 示例](https://developer.apple.com/documentation/translation/translating-text-within-your-app) 用于语言对状态、准备及真机验证。
