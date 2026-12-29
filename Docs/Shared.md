# 两个仓库如何保持一致

[WhisperCaption](https://github.com/WuBarlynn/WhisperCaption) 保存 macOS 产品、HUD、采集及 Mac 构建配置。[WhisperLANPhone](https://github.com/WuBarlynn/WhisperLANPhone) 保存 iPhone 产品、模型目录、本地 WhisperKit 及补丁。每一端都能在单独检出的目录中解析本地依赖。任意一端构建时均不读取另一端目录。

## 共享边界

- 两端各含一份 `Packages/WhisperLANCore` 和 `Packages/WhisperLANTransport`。前者实现 PCM、分段、时间坐标、字幕修订等，后者实现认证连接、双端媒体、翻译消息和手机显示状态。传输包中同时提供客户端和服务端，便于维护双端行为和回环用例。
- 手机单独维护 Core 下的 `ModelCatalog`、`ModelFiles`、`ModelStartupPolicy` 及三个配套测试文件。它们使用手机 App 的模型资源，Mac 无此依赖。
- 协议源文件、相关用例、两个 Package.swift 和传输依赖锁的散列保存在 `Packages/SharedFiles.sha256`。App 总依赖锁各自维护，Mac 的上游 SDK 与手机本地 SDK 依赖版本可能不同。

## 提交流程

1. 在单仓执行 `python3 -B Tools/check_shared.py`，比对本地清单。两个仓库都在时，在 Mac 仓库执行 `python3 -B Tools/check_shared.py --peer ../WhisperLANPhone`。两个命令只读取文件，不跑产品测试。
2. 修改共享代码时，先在一个仓库完成，审阅差异后把改动同步到另一端相同路径。保留手机专用文件，不要镜像删除整个 Packages 目录。
3. 两端分别运行 `python3 -B Tools/check_shared.py --write --peer ../另一仓库名`，用实际目录名替换占位文字。带 `--peer` 时只有双方文件一致才更新本端清单。然后再次运行步骤 1。若新增手机独有文件，在两个检查脚本里同时添加精确例外。
4. 协议变更同时更新两份 `Docs/Architecture.md`、`Docs/InterpreterPlan.md`、`Docs/Acceptance.md`，记录两端 commit、协议组合、构建和实际验收范围。内容一致只证明源文件一致，跨版本互通要另行验收。
5. 历史日志、早期实验记录和本机路径留在各自的 `Docs/Local/`，不进入公开提交。历史版本的目录、构建成功记录和截图不能代表当前版本。
