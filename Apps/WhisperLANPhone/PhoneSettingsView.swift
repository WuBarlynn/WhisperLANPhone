import SwiftUI
import UIKit
import UniformTypeIdentifiers
import WhisperLANCore
import WhisperLANTransport

enum PhoneSettingsPage: String, CaseIterable, Identifiable {
    case connection = "连接与配对", models = "语音模型", recognition = "实时识别", translation = "本地翻译", diagnostics = "状态与诊断", about = "关于"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .connection: "laptopcomputer"
        case .models: "square.stack.3d.up"
        case .recognition: "waveform"
        case .translation: "character.bubble"
        case .diagnostics: "chart.bar.xaxis"
        case .about: "info.circle"
        }
    }
    var subtitle: String {
        switch self {
        case .connection: "扫码配对 · 局域网连接"
        case .models: "按需下载 · 加载与管理"
        case .recognition: "实时草稿 · 定稿分段"
        case .translation: "系统语言包 · 翻译状态"
        case .diagnostics: "运行状态 · 音频测试"
        case .about: "版本信息 · 开源许可"
        }
    }
}

struct PhoneSettingsView: View {
    @ObservedObject var controller: PhoneModelController
    @ObservedObject var client: LANClient
    @ObservedObject var translator: PhoneTranslator
    @Binding var segmentSeconds: Int
    @Binding var livePreview: Bool
    @Environment(\.dismiss) private var dismiss
    @State var path: [PhoneSettingsPage] = []
    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    ForEach(PhoneSettingsPage.allCases) { page in
                        NavigationLink(value: page) {
                            Label {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(page.rawValue)
                                    Text(page.subtitle).font(.caption).foregroundStyle(.secondary)
                                }.padding(.vertical, 4)
                            } icon: { Image(systemName: page.icon).foregroundStyle(.tint).frame(width: 28) }
                        }
                    }
                }
                Section {
                    Label("前台运行时保持亮屏", systemImage: "sun.max")
                    Text("切到后台或手动锁屏会暂停工作，返回后可重新连接。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(PhoneBackdrop())
            .navigationTitle("设置")
            .navigationDestination(for: PhoneSettingsPage.self) { page in
                PhoneSettingsDetail(page: page, controller: controller, client: client, translator: translator,
                    segmentSeconds: $segmentSeconds, livePreview: $livePreview)
            }
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        }
    }
}

private struct PhoneSettingsDetail: View {
    let page: PhoneSettingsPage
    @ObservedObject var controller: PhoneModelController
    @ObservedObject var client: LANClient
    @ObservedObject var translator: PhoneTranslator
    @Binding var segmentSeconds: Int
    @Binding var livePreview: Bool
    @State private var importing = false
    @State private var deleting: ModelEntry?
    var body: some View {
        List {
            switch page {
            case .connection: LANPanel(client: client)
            case .models: statusSettings; modelSettings
            case .recognition: recognitionSettings
            case .translation: translationSettings
            case .diagnostics: statusSettings; probeSettings
            case .about: aboutSettings
            }
        }
        .scrollContentBackground(.hidden)
        .background(PhoneBackdrop())
        .navigationTitle(page.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio]) { result in
            switch result {
            case .success(let url): controller.transcribe(url)
            case .failure(let error): controller.status = "导入未完成：\(error.localizedDescription)"
            }
        }
        .confirmationDialog("删除模型及其下载缓存？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            if let model = deleting {
                Button("删除 \(model.id)", role: .destructive) { controller.delete(model); deleting = nil }
            }
        }
    }
    private var translationSettings: some View {
        Section("iPhone 本地翻译") {
            Label(translator.status, systemImage: "character.bubble")
            Text(translator.pairSummary).font(.caption).monospacedDigit()
            Button("重试翻译") { translator.retry() }
            Text("首次使用某种语言时，系统会提示下载语言包。两个方向各自准备：系统声音 en → zh-Hans，麦克风 zh-Hans → en。一个方向不可用时另一方向继续翻译，原文始终保留。")
            Text("自动翻译开关沿用 Mac 设置；关闭总开关后仍可在 Mac 手动补译选中条目。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
    private var statusSettings: some View {
                Section("状态") {
                    Text(controller.status).textSelection(.enabled)
                    if controller.busy {
                        ProgressView()
                        Button("暂停 / 取消当前操作") { client.disconnect(); controller.pause() }
                    }
                    Text("前台运行时自动保持亮屏。手动锁屏或切后台会断开并暂停下载 / 推理，返回后手动继续。")
                        .font(.caption).foregroundStyle(.secondary)
                }
    }
    private var recognitionSettings: some View {
                Section("实时字幕") {
                    Toggle("边听边更新临时字幕", isOn: $livePreview)
                        .disabled(controller.busy || client.mediaActive)
                    Text("默认开启。初始约 1 秒新音频后尝试识别，结果会继续修正，停顿或到达分段上限时定稿。手机处理较慢时会自动增加到 2 / 4 秒音频门槛，恢复后逐步缩短；实际刷新速度取决于模型耗时。")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("定稿分段上限", selection: $segmentSeconds) {
                        ForEach(AudioSegmentation.allCases, id: \.rawValue) { choice in
                            Text(choice == .seconds8 ? "8 秒（默认）" : "\(choice.rawValue) 秒")
                                .tag(choice.rawValue)
                        }
                    }.disabled(controller.busy || client.mediaActive)
                    Text("下次在 Mac 开始时生效。4 / 6 秒会更早提交长句，也会更频繁调用模型，可能增加断句和拥塞；速度与准确率需真机比较。静音处仍会提前断句。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let statistics = client.mediaStatistics {
                        MediaStatisticsView(statistics: statistics, active: client.mediaActive)
                    }
                }
    }
    private func modelTitle(_ model: ModelEntry) -> String {
        switch model.id {
        case "base.en": return "Base 英语"
        case "small.en": return "Small 英语"
        case "medium.en": return "Medium 英语 · 实验"
        case "base": return "Base 多语 · 中英双向"
        case "small": return "Small 多语 · 中英双向"
        default: return model.id
        }
    }
    private var modelSettings: some View {
                Section("按需下载模型") {
                    Toggle("允许蜂窝网络下载", isOn: $controller.allowCellular).disabled(controller.busy)
                    ForEach(controller.models) { model in
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text(modelTitle(model))
                                    .font(.headline)
                                Spacer()
                                if controller.selected == model.id { Text("已加载").foregroundStyle(.green) }
                                else if controller.installed.contains(model.id) { Text("已安装").foregroundStyle(.secondary) }
                            }
                            Text(ByteCountFormatter.string(fromByteCount: model.totalBytes, countStyle: .file))
                            Text("版本 \(model.modelRevision.prefix(10)) · \(model.files.count) 个文件")
                                .font(.caption).foregroundStyle(.secondary)
                            if let capabilities = model.capabilities {
                                Text(capabilities.multilingual
                                     ? "多语识别 \(capabilities.asrLanguages.joined(separator: " / ")) · 翻译 en → zh-Hans、zh-Hans → en"
                                     : "英语识别 · 仅用于原有英语模式")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if controller.operation == model.id, controller.totalBytes == model.totalBytes {
                                ProgressView(value: Double(controller.downloadedBytes), total: Double(controller.totalBytes))
                                Text("\(ByteCountFormatter.string(fromByteCount: controller.downloadedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: controller.totalBytes, countStyle: .file))")
                                    .font(.caption).monospacedDigit()
                            }
                            HStack {
                                Button(controller.installed.contains(model.id) ? "修复下载" : "下载 / 继续") { controller.download(model) }
                                if controller.installed.contains(model.id) {
                                    Button("加载") { controller.load(model) }
                                    Button("校验") { controller.verify(model) }
                                }
                                Button("删除", role: .destructive) { deleting = model }
                            }.buttonStyle(.borderless).font(.callout)
                                .disabled(controller.busy || !controller.foreground)
                            if model.id == "medium.en" {
                                Text("可能占用较多内存；持续实时能力尚未实测。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }.padding(.vertical, 6)
                    }
                    Text("安装包不包含模型权重。下载完成不会自动选择；暂停后保留已验证文件，未完成的单个文件会重新下载。")
                        .font(.caption).foregroundStyle(.secondary)
                }
    }
    private var probeSettings: some View {
                Section("离线转录探针") {
                    Text(controller.selected.map { "当前模型：\($0)" } ?? "请先下载并加载模型")
                    Button("导入 0.1–30 秒英语音频") { importing = true }
                        .disabled(controller.busy || controller.selected == nil || !controller.foreground)
                    if !controller.measurement.isEmpty { Text(controller.measurement).font(.caption).monospacedDigit() }
                    if !controller.transcript.isEmpty { Text(controller.transcript).textSelection(.enabled) }
                    Text("音频仅在内存中转录，不上传、不复制留存。首次模型预热可能较慢。")
                        .font(.caption).foregroundStyle(.secondary)
                }
    }
    private var aboutSettings: some View {
                Section("WhisperLAN Phone") {
                    Text("版本 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")")
                    Text("配套 Mac 需为 0.5.0 或更新版本。")
                    Text("系统：iOS \(UIDevice.current.systemVersion) · 不请求麦克风权限")
                        .font(.caption).foregroundStyle(.secondary)
                    NavigationLink("开源许可") {
                        ScrollView {
                            Text((Bundle.main.url(forResource: "ThirdPartyNotices", withExtension: "txt")
                                .flatMap { try? String(contentsOf: $0, encoding: .utf8) }) ?? "许可文件不可用")
                                .font(.caption).textSelection(.enabled).padding()
                        }.navigationTitle("开源许可")
                    }
                }
    }
}
