import XCTest
import CryptoKit
@testable import WhisperLANCore

final class ModelTests: XCTestCase {
    private func catalogData() throws -> Data {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return try Data(contentsOf: root.appendingPathComponent("Apps/WhisperLANPhone/Resources/ModelCatalog.json"))
    }
    func testReleaseCatalogKeepsEnglishV1AndAddsTwoMultilingualModels() throws {
        let catalog = try ModelCatalog.read(catalogData())
        XCTAssertEqual(catalog.catalogVersion, 2)
        XCTAssertEqual(catalog.models.map(\.modelId), ["base.en", "small.en", "medium.en", "base", "small"])
        XCTAssertEqual(catalog.models.map(\.files.count), [28, 28, 29, 28, 28])
        XCTAssertEqual(catalog.models.map(\.isMultilingual), [false, false, false, true, true])
        for model in catalog.models {
            if model.isMultilingual {
                XCTAssertTrue(model.canTranscribe("en")); XCTAssertTrue(model.canTranscribe("zh")); XCTAssertFalse(model.canTranscribe("ja"))
                XCTAssertEqual(Set(model.capabilities?.translationPairs ?? []), ["en>zh-Hans", "zh-Hans>en"])
            } else {
                XCTAssertTrue(model.canTranscribe("en")); XCTAssertFalse(model.canTranscribe("zh"))
            }
            for file in model.files {
                let url = try model.downloadURL(for: file)
                XCTAssertEqual(url.scheme, "https")
                XCTAssertEqual(url.host, "huggingface.co")
                XCTAssertTrue(url.path.contains("/resolve/"))
                XCTAssertFalse(url.path.contains("/main/"))
            }
        }
    }
    func testEnglishReceiptIgnoresNewCapabilityFieldsAndMultilingualReceiptDoesNot() throws {
        let catalog = try ModelCatalog.read(catalogData())
        let english = try XCTUnwrap(catalog.models.first { $0.modelId == "base.en" })
        let before = english.receipt
        var changed = english
        changed.capabilities = .init(multilingual: false, asrLanguages: ["en", "zh"], translationPairs: [])
        XCTAssertEqual(changed.receipt, before, "A v1 English installation must not re-download after upgrade")
        let multilingual = try XCTUnwrap(catalog.models.first { $0.modelId == "base" })
        var changedMulti = multilingual
        changedMulti.capabilities = .init(multilingual: true, asrLanguages: ["en"], translationPairs: [])
        XCTAssertNotEqual(changedMulti.receipt, multilingual.receipt)
    }
    func testVersionOneCatalogWithThreeEnglishModelsStillReads() throws {
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: catalogData()) as? [String: Any])
        json["catalog_version"] = 1
        let models = try XCTUnwrap(json["models"] as? [[String: Any]])
        json["models"] = Array(models.prefix(3))
        let catalog = try ModelCatalog.read(JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(catalog.models.count, 3)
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
