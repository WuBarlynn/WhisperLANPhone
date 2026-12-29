import XCTest
import Foundation
import WhisperKit

final class LocalTokenizerTests: XCTestCase {
    func testMissingTokenizerFailsLocally() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            _ = try await ModelUtilities.loadTokenizer(for: .baseEn, tokenizerFolder: folder)
            XCTFail("Missing local tokenizer must fail")
        } catch { XCTAssertEqual((error as NSError).domain, NSCocoaErrorDomain) }
    }
    func testCorruptConfigFailsWithoutHubFallback() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("broken json".utf8).write(to: folder.appendingPathComponent("tokenizer_config.json"))
        do {
            _ = try await ModelUtilities.loadTokenizer(for: .baseEn, tokenizerFolder: folder)
            XCTFail("Corrupt local tokenizer must fail")
        } catch { XCTAssertFalse(error is URLError, "Error must originate from local parsing, not a network fallback") }
    }
    func testRealEnglishTokenizersFromVerifiedLocalFiles() async throws {
        guard let path = ProcessInfo.processInfo.environment["WHISPERLAN_MODEL_CACHE"] else {
            throw XCTSkip("Provide verified model cache to exercise real tokenization")
        }
        let entries: [(ModelVariant, String, String)] = [
            (.baseEn, "base.en", "911407f4214e0e1d82085af863093ec0b66f9cd6"),
            (.smallEn, "small.en", "e8727524f962ee844a7319d92be39ac1bd25655a"),
            (.mediumEn, "medium.en", "2e98eb6279edf5095af0c8dedb36bdec0acd172b")
        ]
        for (variant, name, revision) in entries {
            let folder = URL(fileURLWithPath: path).appendingPathComponent(name)
                .appendingPathComponent(revision).appendingPathComponent("tokenizer")
            let tokenizer = try await ModelUtilities.loadTokenizer(for: variant, tokenizerFolder: folder)
            XCTAssertEqual(tokenizer.decode(tokens: tokenizer.encode(text: "Hello world")),
                           "<|startoftranscript|><|notimestamps|>Hello world<|endoftext|>", name)
        }
    }
}
