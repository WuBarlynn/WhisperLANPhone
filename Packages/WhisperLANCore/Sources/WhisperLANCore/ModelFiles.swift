import Foundation

// Each download has one delegate. Progress is throttled so UI tasks cannot accumulate per packet.
private final class DownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var lastUpdate = Date.distantPast
    private let maximumBytes: Int64
    let report: @Sendable (Int64) -> Void
    init(maximumBytes: Int64, report: @escaping @Sendable (Int64) -> Void) {
        self.maximumBytes = maximumBytes; self.report = report
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesWritten <= maximumBytes else { downloadTask.cancel(); return }
        let emit = lock.withLock {
            guard Date.now.timeIntervalSince(lastUpdate) >= 0.25 else { return false }
            lastUpdate = .now; return true
        }
        if emit { report(totalBytesWritten) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(request.url?.scheme == "https" ? request : nil)
    }
}

public actor ModelFiles {
    private let root: URL
    private let staging: URL
    private var busy = false
    private let configuration: @Sendable () -> URLSessionConfiguration
    public init() throws {
        configuration = { URLSessionConfiguration.ephemeral }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
        root = support.appendingPathComponent("Models", isDirectory: true)
        staging = support.appendingPathComponent("ModelStaging", isDirectory: true)
        for var url in [root, staging] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            var values = URLResourceValues(); values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        }
    }
    // Internal injection seam for deterministic file/download tests; the app uses the default initializer.
    init(storageRoot: URL, configuration: @escaping @Sendable () -> URLSessionConfiguration) throws {
        root = storageRoot.appendingPathComponent("Models")
        staging = storageRoot.appendingPathComponent("ModelStaging")
        self.configuration = configuration
        for path in [root, staging] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
    }
    func folder(_ model: ModelEntry) -> URL {
        root.appendingPathComponent(model.modelId).appendingPathComponent(model.installationKey)
    }
    public func installed(_ model: ModelEntry) -> Bool {
        guard (try? model.validate()) != nil,
              let receipt = try? safeManagedURL(folder(model).appendingPathComponent("installed.receipt")) else { return false }
        return (try? String(contentsOf: receipt, encoding: .utf8)) == model.receipt
    }
    // Check from our owned root, including the root itself. Checking only paths below
    // an installation misses a linked model/revision directory and can escape storage.
    private func safeManagedURL(_ url: URL) throws -> URL {
        let target = url.standardizedFileURL
        guard let owner = [root, staging].map(\.standardizedFileURL).first(where: {
            target.path == $0.path || target.path.hasPrefix($0.path + "/")
        }) else { throw ModelFileError.unsafePath }
        var path = owner
        let components = target.path.dropFirst(owner.path.count).split(separator: "/")
        for component in [""] + components.map(String.init) {
            if !component.isEmpty { path.appendPathComponent(component) }
            if (try? path.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw ModelFileError.unsafePath
            }
        }
        return target
    }
    private func safeFile(_ file: ModelFile, inside base: URL) throws -> URL {
        try ModelEntry.validatePath(file.localPath)
        return try safeManagedURL(base.appendingPathComponent(file.localPath))
    }
    public func verify(_ model: ModelEntry) throws -> URL {
        guard !busy else { throw ModelFileError.busy }
        try model.validate()
        let base = try safeManagedURL(folder(model))
        let receipt = try safeManagedURL(base.appendingPathComponent("installed.receipt"))
        do {
            for file in model.files { try ModelIntegrity.verify(safeFile(file, inside: base), file: file) }
        } catch {
            if !(error is CancellationError) {
                if let safeReceipt = try? safeManagedURL(receipt) {
                    try? FileManager.default.removeItem(at: safeReceipt)
                }
            }
            throw error
        }
        try model.receipt.write(to: safeManagedURL(receipt), atomically: true, encoding: .utf8)
        return base
    }
    public func download(_ model: ModelEntry, cellular: Bool, report: @escaping @Sendable (Int64, String) -> Void) async throws {
        guard !busy else { throw ModelFileError.busy }
        busy = true; defer { busy = false }
        try model.validate()
        let stage = try safeManagedURL(staging.appendingPathComponent(model.modelId + "_" + model.installationKey))
        _ = try safeManagedURL(folder(model))
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let available = try root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? 0
        // Conservative bound includes a full staging copy, Core ML cache and system reserve.
        guard available > model.totalBytes * 2 + 1_000_000_000 else { throw ModelFileError.insufficientSpace }
        let config = configuration()
        config.allowsCellularAccess = cellular; config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 60; config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        var completed: Int64 = 0
        for file in model.files {
            try Task.checkCancellation()
            let destination = try safeFile(file, inside: stage)
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Completed files survive pause/relaunch. Repair only the invalid/missing file.
            if (try? ModelIntegrity.verify(destination, file: file)) == nil {
                let installedFile = try safeFile(file, inside: folder(model))
                if (try? ModelIntegrity.verify(installedFile, file: file)) != nil {
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.copyItem(at: installedFile, to: destination)
                } else {
                    let prior = completed
                    let delegate = DownloadProgress(maximumBytes: file.bytes) { bytes in report(prior + min(bytes, file.bytes), "下载中") }
                    let (temporary, response) = try await session.download(for: URLRequest(url: model.downloadURL(for: file)), delegate: delegate)
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https" else {
                        throw ModelFileError.downloadFailed((response as? HTTPURLResponse)?.statusCode ?? -1)
                    }
                    report(completed, "校验文件")
                    try ModelIntegrity.verify(temporary, file: file)
                    try Task.checkCancellation()
                    // Network awaits permit external filesystem changes; check again before moving.
                    _ = try safeManagedURL(destination)
                    try? FileManager.default.removeItem(at: destination)
                    try FileManager.default.moveItem(at: temporary, to: destination)
                }
            }
            completed += file.bytes; report(completed, "下载中")
        }
        try Task.checkCancellation()
        report(completed, "安装中")
        try model.receipt.write(to: safeManagedURL(stage.appendingPathComponent("installed.receipt")), atomically: true, encoding: .utf8)
        let destination = try safeManagedURL(folder(model))
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: stage)
        } else { try FileManager.default.moveItem(at: stage, to: destination) }
    }
    public func delete(_ model: ModelEntry) throws {
        guard !busy else { throw ModelFileError.busy }
        try model.validate()
        let paths = try [folder(model), staging.appendingPathComponent(model.modelId + "_" + model.installationKey)].map(safeManagedURL)
        for path in paths {
            if FileManager.default.fileExists(atPath: path.path) { try FileManager.default.removeItem(at: path) }
        }
    }
}
