# iPhone 构建与发布

## 本地构建（需完整 Xcode iOS 平台）

```sh
python3 -B Tools/generate_project.py
python3 -B Tools/build_unsigned_ipa.py
```

输出为 `dist/WhisperLANPhone-<version>-unsigned.ipa` 与 SHA-256。脚本会检查设备架构、最低 iOS、清单、许可、无权重、无签名材料，并移除 Apple Silicon 链接器可能插入的 ad-hoc 签名。

## 自动发布（GitHub Actions）

`.github/workflows/release.yml` 在推送到 `main`、推送 `v*` 标签或手动触发时运行：

1. 共享清单校验；
2. `WhisperLANCore` 与 `WhisperLANTransport` 包测试；
3. 生成 Xcode 工程并解析 SwiftPM 依赖；
4. 构建 Release 设备包并打包未签名 IPA；
5. 校验 IPA 不含签名材料、模型权重与缺失清单；
6. 上传 IPA + SHA-256 到 GitHub Release（main 为 prerelease，标签为正式版）。

Runner 使用 `macos-26`，需 Xcode 26 与 iOS 26 SDK 才能编译 iOS 26 条件 API。

## 发布前检查

1. 两仓 `Version.json` 展示版本一致（当前 0.6.0），构建号分别递增。
2. IPA 为未签名包，用户需用自己的 Apple ID 通过 AltStore、Sideloadly 或 Xcode 安装；不包含描述文件或证书。
3. 与 Mac 0.6.0 配套；v4 英语路径保留，v5 双向字幕需多语 base/small 模型。
4. 自动化构建与包测试通过不代表真机与 V2 P0 验收通过。
