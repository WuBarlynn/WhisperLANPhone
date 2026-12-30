# WhisperLANPhone · iOS

**这是 [WhisperCaption for macOS](https://github.com/WuBarlynn/WhisperCaption) 的配套 iPhone 客户端。** 在 Mac 启用 iPhone 识别后端，手机通过局域网接收 Mac 系统声音和可选的 Mac 麦克风两路音频，在本机执行 WhisperKit 语音识别与 Apple Translation，并将原文和译文返回 Mac。手机也显示双方字幕。

iPhone 从 App 内下载并校验模型。Mac 只传音频和必要的控制与翻译文本，不传模型权重、视频或截图。手机端不使用手机麦克风。两端源码可分别检出和构建，实时会议模式需要配套 Mac。

| 项目 | 当前状态 |
| --- | --- |
| 开发源码 | 0.6.1（25），iPhone，最低 iOS 18。未签名 IPA 由 GitHub Actions 生成。真机与 V2 验收仍未完成。 |
| 兼容范围 | Mac 0.6.1（22），控制与 PCM v1，媒体 v4/v5。 |
| 语音识别 | 英语：`base.en`、`small.en`、`medium.en`；双向：多语 `base`、`small`。一次加载一个模型。 |
| 翻译 | 双向模式下系统声音 en → zh-Hans、麦克风 zh → en；英语模式沿用 Mac 的单向调度与手动补译。 |
| 显示 | 同一时间线，系统靠左，麦克风靠右。原文先出现，译文就地补齐。当前不向会议参会者发布字幕。 |

## 首次使用

1. 将 iPhone 和 Mac 放在可互通的局域网内。在 [Mac 项目](https://github.com/WuBarlynn/WhisperCaption) 的 Speech Recognition 设置开启 **Use iPhone for speech recognition**，点击 **Pair iPhone**。
2. 允许手机访问局域网。用连接面板扫描 Mac 二维码或粘贴配对文字，回到 Mac 核准。相机权限仅用于扫码。
3. 打开模型面板，先从 `base.en` 开始，完成下载和加载。可以选择以后自动加载已下载模型。首次翻译可能要同意系统下载语言包。
4. 保持 App 在前台，在 Mac 点击 **Start**。切到后台或锁屏会中止会话。网络重连只恢复连接，开始新的录音仍需在 Mac 操作。

## 独立构建

建议使用 Xcode 26.3、Swift 6.2、Python 3.10 或更新版本及可用的 GitHub 网络。在仓库根目录执行以下命令。

```sh
python3 -B Tools/check_shared.py
python3 -B Tools/generate_project.py
python3 -B Tools/build_unsigned_ipa.py
```

工程为 `WhisperLANPhone.xcodeproj`，scheme 为 `WhisperLANPhone`。仓库已保留生成的工程和依赖锁。新增顶层 Swift 文件、修改资源或版本后重新生成工程。构建成功后，`dist/` 中会出现未签名 IPA 和 SHA-256 文件。安装前须自行签名，IPA 不含模型权重。

## 文档与依赖

- [手机操作、模型及排障](Docs/PhoneGuide.md) 和 [开发交接](Docs/AI_HANDOFF.md)
- [双端架构与现有功能优化](Docs/Architecture.md)、[共享代码维护](Docs/Shared.md)
- [双向字幕实施方案](Docs/InterpreterPlan.md) 和 [测试验收用例](Docs/Acceptance.md)
- [项目许可及原作署名](LICENSE)、[第三方声明](Apps/WhisperLANPhone/Resources/ThirdPartyNotices.txt)、[WhisperKit 修改与上游版本](VendorPatches/WhisperKitLocalOnly/README.md)

`Vendor/WhisperKit` 仅保留编译与离线分词器验证所需源码、测试、包文件和许可证。模型与分词器按 [ModelCatalog.json](Apps/WhisperLANPhone/Resources/ModelCatalog.json) 指定版本获取。
