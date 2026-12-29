# WhisperKit 严格本地加载补丁

基线：Argmax 0.18.0，revision `e2adabbe7d98dc4d0ab9a5b75424ecc42a9cdbef`。下载归档 SHA-256 见 `UPSTREAM.json`，原始 MIT 许可保留在 `Vendor/WhisperKit/LICENSE` 并随 iOS App 打包。

修改范围：

1. `ModelUtilities.loadTokenizer` 只读取调用者明确给出的 `tokenizerFolder/tokenizer_config.json` 和 `tokenizer.json`，直接构造 `PreTrainedTokenizer`。缺文件、坏 JSON 或初始化错误直接抛出；没有 Hub 目录搜索、自动推荐和联网 fallback。
2. 使用 swift-transformers 1.1.6 的 `HubApi.configuration(fileURL:)`，已检查该方法仅执行本地 Data/JSON 读取。没有调用 `configuration(from:in:)`、`snapshot` 或 `AutoTokenizer.from(pretrained:)`。
3. Package 只保留 ArgmaxCore/WhisperKit 产品，固定 transformers 1.1.6；不链接 TTS、SpeakerKit、CLI 或服务器依赖。未使用的上游源码目录已移除。
4. 新增三项离线回归测试，验证缺文件、坏配置、三个 `.en` 的真实 tokenizer 编解码。

可审查差异：`local-only.patch`、`package.patch`；上游原 Package 保留在 `Package.upstream.swift`。

App 适配器始终提供已校验的本地模型目录，设置 `download: false`、`verbose: false`、`task: .transcribe`、`language: "en"`，不持有第二个活动模型。`SerialWhisper` 由 `InferenceEngine` 的显式 in-flight gate 串行管理；它的 `@unchecked Sendable` 表示此所有权约定，不声称上游 SDK 自身线程安全。

这些测试不等于已经证明 iPhone Core ML 推理全链路离线。手机实测仍需阻断外网、加载模型并转录，再检查坏 tokenizer 行为、热状态和内存。
