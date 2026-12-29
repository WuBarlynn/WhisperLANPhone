import XCTest
import CryptoKit
@testable import WhisperLANCore

final class ModelTests: XCTestCase {
    private func catalogData() throws -> Data {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return try Data(contentsOf: root.appendingPathComponent("Apps/WhisperLANPhone/Resources/ModelCatalog.json"))
    }
    func testReleaseCatalogIsVerifiedAndContainsThreeEnglishModels() throws {
        let catalog = try ModelCatalog.read(catalogData())
        XCTAssertEqual(catalog.models.map(\.modelId), ["base.en", "small.en", "medium.en"])
        XCTAssertEqual(catalog.models.map(\.files.count), [28, 28, 29])
        for model in catalog.models {
            for file in model.files {
                let url = try model.downloadURL(for: file)
                XCTAssertEqual(url.scheme, "https")
                XCTAssertEqual(url.host, "huggingface.co")
                XCTAssertTrue(url.path.contains("/resolve/"))
                XCTAssertFalse(url.path.contains("/main/"))
            }
        }
    }
    func testUnverifiedCatalogAndPlaceholderRejected() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: catalogData()) as? [String: Any])
        json["verified_file_bytes"] = false
        XCTAssertThrowsError(try ModelCatalog.read(JSONSerialization.data(withJSONObject: json)))
        json["verified_file_bytes"] = true
        var models = try XCTUnwrap(json["models"] as? [[String: Any]])
        models[0]["model_revision"] = "main"
        json["models"] = models
        XCTAssertThrowsError(try ModelCatalog.read(JSONSerialization.data(withJSONObject: json)))
    }
    func testPathTraversalAndMixedTokenizerRejected() throws {
        for path in ["/root", "../weights", "model/../secret", "model//weights", "model/./weights", "model\\weights", "a\nb"] {
            XCTAssertThrowsError(try ModelEntry.validatePath(path), path)
        }
        try ModelEntry.validatePath("model/AudioEncoder.mlmodelc/weights/weight.bin")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: catalogData()) as? [String: Any])
        var models = try XCTUnwrap(json["models"] as? [[String: Any]])
        models[0]["tokenizer_repo"] = "openai/whisper-small.en"
        json["models"] = models
        XCTAssertThrowsError(try ModelCatalog.read(JSONSerialization.data(withJSONObject: json)))
    }
    func testHashDetectsSameSizeCorruptionAndSymlink() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = Data("verified bytes".utf8)
        let file = ModelFile(source: "model", remotePath: "weight.bin", localPath: "model/weight.bin",
            bytes: Int64(contents.count), sha256: SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined())
        let path = root.appendingPathComponent("weight.bin")
        try contents.write(to: path)
        XCTAssertNoThrow(try ModelIntegrity.verify(path, file: file))
        let link = root.appendingPathComponent("link.bin")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: path)
        XCTAssertThrowsError(try ModelIntegrity.verify(link, file: file))
        try Data(repeating: 0, count: contents.count).write(to: path)
        XCTAssertThrowsError(try ModelIntegrity.verify(path, file: file))
        try Data(contents.prefix(3)).write(to: path)
        XCTAssertThrowsError(try ModelIntegrity.verify(path, file: file))
    }
}
