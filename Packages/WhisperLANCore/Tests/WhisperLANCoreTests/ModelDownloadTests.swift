import XCTest
import CryptoKit
@testable import WhisperLANCore

private final class DownloadFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String: Data] = [:]
    private var calls: [String: Int] = [:]
    func reset(_ bodies: [String: Data]) { lock.withLock { self.bodies = bodies; calls = [:] } }
    func response(_ path: String) -> Data? { lock.withLock { calls[path, default: 0] += 1; return bodies[path] } }
    var count: Int { lock.withLock { calls.values.reduce(0, +) } }
}

private final class ModelURLProtocol: URLProtocol, @unchecked Sendable {
    static let fixture = DownloadFixture()
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "huggingface.co" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, let data = Self.fixture.response(url.path) else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist)); return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": String(data.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class ModelDownloadTests: XCTestCase {
    func testInstallationDirectoryLinksNeverTouchOutsideReceipt() async throws {
        for level in ["root", "model", "installation"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = try ModelFiles(storageRoot: root) { .ephemeral }
            let model = try fixtureModel()
            let base = await store.folder(model)
            let linked = level == "root" ? root.appendingPathComponent("Models") :
                (level == "model" ? base.deletingLastPathComponent() : base)
            let outside = root.appendingPathComponent("outside")
            try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: linked.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: linked.path) { try FileManager.default.removeItem(at: linked) }
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: outside)
            // Put a valid receipt at the exact location a traversal would reach.
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            let receipt = base.appendingPathComponent("installed.receipt")
            try model.receipt.write(to: receipt, atomically: true, encoding: .utf8)
            let installed = await store.installed(model)
            XCTAssertFalse(installed, level)
            do { _ = try await store.verify(model); XCTFail("Must reject linked \(level)") }
            catch { guard case ModelFileError.unsafePath = error else { return XCTFail("Unexpected error: \(error)") } }
            XCTAssertEqual(try? String(contentsOf: receipt, encoding: .utf8), model.receipt,
                "A failed verification must not remove an outside receipt")
            do { try await store.delete(model); XCTFail("Must reject linked \(level)") }
            catch { guard case ModelFileError.unsafePath = error else { return XCTFail("Unexpected error: \(error)") } }
            XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.path))
        }
    }
    func testLinkedStagingDirectoryRejectedBeforeDownloading() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ModelFiles(storageRoot: root) { .ephemeral }
        let model = try fixtureModel()
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let stage = root.appendingPathComponent("ModelStaging/" + model.modelId + "_" + model.installationKey)
        try FileManager.default.createSymbolicLink(at: stage, withDestinationURL: outside)
        do { try await store.download(model, cellular: false) { _, _ in }; XCTFail("Must reject linked staging") }
        catch { guard case ModelFileError.unsafePath = error else { return XCTFail("Unexpected error: \(error)") } }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path), [])
    }
    func testInvalidModelCannotDeleteOutsideDirectory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ModelFiles(storageRoot: root) { .ephemeral }
        let valid = try fixtureModel()
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        json["modelId"] = "../outside"
        let invalid = try JSONDecoder().decode(ModelEntry.self, from: JSONSerialization.data(withJSONObject: json))
        let sentinel = root.appendingPathComponent("outside/" + invalid.installationKey)
        try FileManager.default.createDirectory(at: sentinel, withIntermediateDirectories: true)
        do { try await store.delete(invalid); XCTFail("Invalid models must never reach filesystem mutations") }
        catch { guard case ModelFileError.invalidCatalog = error else { return XCTFail("Unexpected error: \(error)") } }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sentinel.path))
    }
    func testDownloadVerifyRepairAndDelete() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ModelFiles(storageRoot: root) {
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ModelURLProtocol.self]; return config
        }
        let model = try fixtureModel()
        var data: [String: Data] = [:]
        for file in model.files { data[try model.downloadURL(for: file).path] = payload(for: file.localPath) }
        ModelURLProtocol.fixture.reset(data)
        try await store.download(model, cellular: false) { _, _ in }
        let installed = await store.installed(model)
        XCTAssertTrue(installed)
        let folder = try await store.verify(model)
        XCTAssertEqual(ModelURLProtocol.fixture.count, model.files.count)

        let damaged = model.files.first!
        try Data(repeating: 0, count: Int(damaged.bytes)).write(to: folder.appendingPathComponent(damaged.localPath))
        do { _ = try await store.verify(model); XCTFail("Corruption must invalidate installation") } catch {}
        let corruptInstalled = await store.installed(model)
        XCTAssertFalse(corruptInstalled)
        ModelURLProtocol.fixture.reset(data)
        try await store.download(model, cellular: false) { _, _ in }
        _ = try await store.verify(model)
        XCTAssertEqual(ModelURLProtocol.fixture.count, 1, "Only the corrupt file should be fetched again")
        try await store.delete(model)
        let deletedInstalled = await store.installed(model)
        XCTAssertFalse(deletedInstalled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }
    func testBadDownloadedHashNeverBecomesInstalled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ModelFiles(storageRoot: root) {
            let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ModelURLProtocol.self]; return config
        }
        let model = try fixtureModel()
        var data: [String: Data] = [:]
        for file in model.files { data[try model.downloadURL(for: file).path] = Data(repeating: 0, count: Int(file.bytes)) }
        ModelURLProtocol.fixture.reset(data)
        do { try await store.download(model, cellular: false) { _, _ in }; XCTFail("Wrong hash must fail") } catch {}
        let installed = await store.installed(model)
        XCTAssertFalse(installed)
    }
    func testInterruptedDownloadResumesVerifiedFilesAfterStoreRecreation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func store() throws -> ModelFiles {
            try ModelFiles(storageRoot: root) {
                let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ModelURLProtocol.self]; return config
            }
        }
        let model = try fixtureModel()
        var data: [String: Data] = [:]
        for file in model.files { data[try model.downloadURL(for: file).path] = payload(for: file.localPath) }
        let first = try store()
        ModelURLProtocol.fixture.reset([try model.downloadURL(for: model.files[0]).path: payload(for: model.files[0].localPath)])
        do { try await first.download(model, cellular: false) { _, _ in }; XCTFail("Interrupted download must fail") } catch {}
        let installed = await first.installed(model)
        XCTAssertFalse(installed)
        let restarted = try store()
        ModelURLProtocol.fixture.reset(data)
        try await restarted.download(model, cellular: false) { _, _ in }
        XCTAssertEqual(ModelURLProtocol.fixture.count, model.files.count - 1)
        _ = try await restarted.verify(model)
    }
    private func payload(for path: String) -> Data { Data((path.hasSuffix(".json") ? "{}" : "model-test-bytes").utf8) }
    private func fixtureModel() throws -> ModelEntry {
        let paths = ["model/config.json", "model/generation_config.json", "model/AudioEncoder.mlmodelc/weights.bin",
                     "model/MelSpectrogram.mlmodelc/weights.bin", "model/TextDecoder.mlmodelc/weights.bin",
                     "tokenizer/config.json", "tokenizer/tokenizer_config.json", "tokenizer/tokenizer.json"]
        let files = paths.map { path -> ModelFile in
            let source = path.hasPrefix("model/") ? "model" : "tokenizer"
            let name = path.dropFirst(source.count + 1)
            let bytes = payload(for: path)
            return ModelFile(source: source, remotePath: source == "model" ? "openai_whisper-base.en/" + name : String(name),
                localPath: path, bytes: Int64(bytes.count), sha256: SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        }
        let model = ModelEntry(modelId: "base.en", modelRepo: "argmaxinc/whisperkit-coreml", modelRevision: String(repeating: "a", count: 40),
            modelSubdirectory: "openai_whisper-base.en", tokenizerRepo: "openai/whisper-base.en", tokenizerRevision: String(repeating: "b", count: 40),
            whisperkitRevision: "e2adabbe7d98dc4d0ab9a5b75424ecc42a9cdbef", totalBytes: files.reduce(0) { $0 + $1.bytes }, files: files)
        try model.validate(); return model
    }
}
