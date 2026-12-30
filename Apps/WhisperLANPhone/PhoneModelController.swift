import SwiftUI
import WhisperLANCore
import WhisperLANTransport

@MainActor final class PhoneModelController: ObservableObject {
    @Published var models: [ModelEntry] = []
    @Published var installed = Set<String>()
    @Published var selected: String?
    @Published var operation: String?
    @Published var status = "选择模型并下载，模型不会预置在安装包中。"
    @Published var downloadedBytes: Int64 = 0
    @Published var totalBytes: Int64 = 1
    @Published var transcript = ""
    @Published var measurement = ""
    @Published var allowCellular = false
    @Published var foreground = true
    @Published private(set) var automaticModelID: String?
    @Published private(set) var automaticLoadStatus = ""
    private let preferences: UserDefaults
    private static let automaticModelKey = "phone.automaticModel.v1"
    private var startup = ModelStartupPolicy()
    private var inventoryReady = false
    private var files: ModelFiles?
    private let engine = InferenceEngine()
    private var task: Task<Void, Never>?
    private var generation = UUID()
    @Published private(set) var remoteActive = false
    var busy: Bool { task != nil || remoteActive }
    func bind(_ client: LANClient) {
        client.reserveModel = { [weak self] in
            guard let self, self.foreground, !self.busy, let selected = self.selected,
                  ProcessInfo.processInfo.thermalState != .critical else { throw ModelFileError.busy }
            self.remoteActive = true; self.status = "正在转录 Mac 的系统声音和已启用的麦克风（英语）"
            return selected
        }
        client.modelLanguages = { [weak self] id in
            guard let model = self?.models.first(where: { $0.id == id }) else { return ["en"] }
            return Set(model.capabilities?.asrLanguages ?? ["en"])
        }
        client.translationState = { [weak self] source, target in
            guard let self, let id = self.selected, let model = self.models.first(where: { $0.id == id }) else { return "unknown" }
            let pair = source + ">" + target
            return model.capabilities?.translationPairs.contains(pair) == true ? "downloadable" : "unsupported"
        }
        client.transcribeAudio = { [weak self] context, samples in
            guard let self, self.foreground, self.remoteActive else { throw CancellationError() }
            return try await self.engine.transcribe(samples: samples, language: context.language)
        }
        client.transcribeStreamingAudio = { [weak self] context, samples, progress in
            guard let self, self.foreground, self.remoteActive else { throw CancellationError() }
            return try await self.engine.transcribe(samples: samples, language: context.language, progress: progress)
        }
        client.releaseModel = { [weak self] in
            guard let self else { return }
            self.remoteActive = false
            if !self.foreground { self.background() }
            else { self.status = "Mac 音频会话已结束，可重新开始或更换模型。" }
        }
    }

    init(preferences: UserDefaults = .standard) {
        self.preferences = preferences
        do {
            guard let url = Bundle.main.url(forResource: "ModelCatalog", withExtension: "json") else { throw ModelFileError.invalidCatalog }
            models = try ModelCatalog.read(Data(contentsOf: url)).models
            let saved = preferences.string(forKey: Self.automaticModelKey)
            automaticModelID = models.first(where: { $0.id == saved })?.id
            startup.modelID = automaticModelID
            files = try ModelFiles()
            Task { await refresh() }
        } catch { status = error.localizedDescription }
    }
    private func refresh() async {
        guard let files else { return }
        var ids = Set<String>()
        for model in models { if await files.installed(model) { ids.insert(model.id) } }
        installed = ids
        inventoryReady = true
        tryAutomaticLoad()
    }
    func setAutomaticModel(_ id: String?) {
        guard id == nil || models.contains(where: { $0.id == id && installed.contains($0.id) }) else { return }
        automaticModelID = id; startup.modelID = id; startup.userOperation()
        preferences.set(id, forKey: Self.automaticModelKey)
        automaticLoadStatus = id.map { "下次打开或回到 App 前台时自动加载 \($0)。" } ?? "已关闭自动加载。"
    }
    func activate() {
        foreground = true; startup.enterForeground(); tryAutomaticLoad()
    }
    private func tryAutomaticLoad() {
        guard let id = startup.takeCandidate(installed: installed, selected: selected, busy: busy, inventoryReady: inventoryReady),
              let model = models.first(where: { $0.id == id }) else {
            if foreground, inventoryReady, let id = automaticModelID, !installed.contains(id) {
                automaticLoadStatus = "自动加载的 \(id) 未安装，请下载或重新选择。"
            }
            return
        }
        guard ProcessInfo.processInfo.thermalState != .critical else {
            automaticLoadStatus = "设备过热，本次跳过自动加载；冷却后可手动加载。"; return
        }
        automaticLoadStatus = "正在自动加载 \(id)…"
        load(model, automatic: true)
    }
    func download(_ model: ModelEntry) {
        guard !busy, foreground, let files else { return }
        startup.userOperation()
        operation = model.id; status = "等待网络…"; downloadedBytes = 0; totalBytes = model.totalBytes
        let token = UUID(); generation = token
        let cellular = allowCellular
        task = Task {
            do {
                // Avoid large downloads competing with resident inference models.
                try await engine.unload(); selected = nil
                try await files.download(model, cellular: cellular) { [weak self] bytes, phase in
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.task != nil else { return }
                        self.downloadedBytes = bytes; self.status = phase
                    }
                }
                if generation == token {
                    generation = UUID() // Invalidate any progress notifications still queued on MainActor.
                    status = "\(model.id) 已下载并验证。请选择加载，不会自动切换。"
                }
            } catch {
                if generation == token {
                    generation = UUID()
                    status = Task.isCancelled ? "下载已暂停；已验证文件保留，未完成文件下次重试。" : error.localizedDescription
                }
            }
            await refresh(); finish(token)
        }
    }
    func load(_ model: ModelEntry, automatic: Bool = false) {
        guard !busy, foreground, let files, installed.contains(model.id) else { return }
        if !automatic { startup.userOperation() }
        guard ProcessInfo.processInfo.thermalState != .critical else { status = "请等待设备冷却后再加载模型。"; return }
        operation = model.id; status = "校验并加载 \(model.id)…"; transcript = ""; measurement = ""; selected = nil
        let token = UUID(); generation = token
        task = Task {
            do {
                let folder = try await files.verify(model)
                try Task.checkCancellation()
                let languages = model.isMultilingual ? ["en", "zh"] : ["en"]
                let seconds = try await engine.load(folder: folder, requiredLanguages: languages)
                if generation == token, foreground {
                    selected = model.id; measurement = String(format: "加载 / 预热 %.2f 秒", seconds)
                    status = "模型已加载；连接 Mac 后在 WhisperCaption 点击 Start。"
                    if automatic { automaticLoadStatus = "已自动加载 \(model.id)。" }
                }
            } catch { if generation == token {
                status = Task.isCancelled ? "加载已取消。" : error.localizedDescription
                if automatic { automaticLoadStatus = "自动加载未完成：\(status) 可手动重试。" }
            } }
            if !foreground || Task.isCancelled { try? await engine.unload(); selected = nil }
            await refresh(); finish(token)
        }
    }
    func verify(_ model: ModelEntry) {
        guard !busy, foreground, let files else { return }
        startup.userOperation()
        operation = model.id; status = "逐文件校验中…"
        let token = UUID(); generation = token
        task = Task {
            do { _ = try await files.verify(model); if generation == token { status = "\(model.id) 的所有文件校验通过。" } }
            catch { if generation == token { status = error.localizedDescription }; if selected == model.id { try? await engine.unload(); selected = nil } }
            if !foreground { try? await engine.unload(); selected = nil }
            await refresh(); finish(token)
        }
    }
    func delete(_ model: ModelEntry) {
        guard !busy, let files else { return }
        startup.userOperation()
        operation = model.id; status = "删除模型和下载缓存…"
        let token = UUID(); generation = token
        task = Task {
            do {
                if selected == model.id { try await engine.unload(); selected = nil; transcript = ""; measurement = "" }
                try await files.delete(model)
                if automaticModelID == model.id { setAutomaticModel(nil) }
                if generation == token { status = "\(model.id) 已删除。" }
            } catch { if generation == token { status = error.localizedDescription } }
            await refresh(); finish(token)
        }
    }
    func transcribe(_ url: URL) {
        guard !busy, foreground, selected != nil else { return }
        guard ProcessInfo.processInfo.thermalState != .critical else { status = "请等待设备冷却后再转录。"; return }
        operation = "transcribe"; status = "本机转录中…"; transcript = ""
        let token = UUID(); generation = token
        task = Task {
            do {
                let result = try await engine.transcribe(url: url)
                if generation == token, foreground {
                    transcript = result.text.isEmpty ? "（没有识别到英文）" : result.text
                    measurement = String(format: "音频 %.2f 秒 · 解码 %.2f 秒 · RTF %.2f", result.audioSeconds,
                                         result.decodeSeconds, result.decodeSeconds / result.audioSeconds)
                    status = "转录完成；结果只保留在本页内存中。"
                }
            } catch { if generation == token { status = Task.isCancelled ? "转录已取消。" : error.localizedDescription } }
            if !foreground || Task.isCancelled { try? await engine.unload(); selected = nil }
            finish(token)
        }
    }
    func pause() { startup.userOperation(); task?.cancel(); status = "正在结束当前操作…" }
    func background() {
        startup.leaveForeground()
        foreground = false; transcript = ""; generation = UUID()
        task?.cancel(); status = automaticModelID == nil ? "已离开前台，操作暂停；回到前台后手动继续。" : "已离开前台，操作暂停；回到前台后尝试自动加载模型。"
        if task == nil, !remoteActive {
            operation = "unload"
            task = Task { try? await engine.unload(); selected = nil; task = nil; operation = nil; tryAutomaticLoad() }
        }
    }
    private func finish(_ token: UUID) {
        // Only one task exists at a time. Cancellation must finish before new work is enabled.
        task = nil; operation = nil
        tryAutomaticLoad()
    }
}
