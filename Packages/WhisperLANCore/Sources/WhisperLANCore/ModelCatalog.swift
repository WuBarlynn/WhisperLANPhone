import Foundation
import CryptoKit

public enum ModelFileError: Error, LocalizedError, Sendable {
    case invalidCatalog, unsafePath, missingFile, corruptFile(String), busy, insufficientSpace, downloadFailed(Int)
    case unsupportedLanguage(String), tokenizerMismatch(String)
    public var errorDescription: String? {
        switch self {
        case .invalidCatalog: "模型清单无效，不能下载或加载。"
        case .unsafePath: "拒绝不安全的模型文件路径。"
        case .missingFile: "模型文件缺失，请重新下载。"
        case .corruptFile(let name): "文件校验失败：\(name)"
        case .busy: "另一个模型操作尚未结束。"
        case .insufficientSpace: "空间不足，请清理存储后重试。"
        case .downloadFailed(let code): "下载失败（HTTP \(code)），可重试。"
        case .unsupportedLanguage(let reason): "当前模型不支持所需语言：\(reason)"
        case .tokenizerMismatch(let reason): "分词器与模型不匹配：\(reason)"
        }
    }
}

/// Declared model behaviour. The catalog, load-time tokenizer probe and ready
/// message all read this value; the directory name alone never enables Chinese.
public struct ModelCapabilities: Codable, Sendable, Equatable {
    public let multilingual: Bool
    public let asrLanguages: [String]
    public let translationPairs: [String]
    public init(multilingual: Bool, asrLanguages: [String], translationPairs: [String]) {
        self.multilingual = multilingual; self.asrLanguages = asrLanguages; self.translationPairs = translationPairs
    }
    public func canTranscribe(_ language: String) -> Bool { asrLanguages.contains(language) }
}

public struct ModelCatalog: Codable, Sendable {
    public static let englishModels = ["base.en", "small.en", "medium.en"]
    public static let multilingualModels = ["base", "small"]
    public static let allModels = englishModels + multilingualModels
    public let catalogVersion: Int
    public let verifiedFileBytes: Bool
    public let models: [ModelEntry]
    public static func read(_ data: Data) throws -> Self {
        guard data.count <= 2_000_000 else { throw ModelFileError.invalidCatalog }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let result = try decoder.decode(Self.self, from: data)
        guard result.verifiedFileBytes, [1, 2].contains(result.catalogVersion) else { throw ModelFileError.invalidCatalog }
        let ids = Set(result.models.map(\.modelId))
        switch result.catalogVersion {
        case 1:
            guard result.models.count == englishModels.count, ids == Set(englishModels) else { throw ModelFileError.invalidCatalog }
        default:
            guard result.models.count == allModels.count, ids == Set(allModels) else { throw ModelFileError.invalidCatalog }
        }
        for model in result.models { try model.validate() }
        return result
    }
}

public struct ModelEntry: Codable, Sendable, Identifiable {
    public let modelId: String
    public let modelRepo: String
    public let modelRevision: String
    public let modelSubdirectory: String
    public let tokenizerRepo: String
    public let tokenizerRevision: String
    public let whisperkitRevision: String
    public var capabilities: ModelCapabilities? = nil
    public let totalBytes: Int64
    public let files: [ModelFile]
    public var id: String { modelId }
    public var installationKey: String { modelRevision + "_" + tokenizerRevision }
    public var isMultilingual: Bool { capabilities?.multilingual ?? !modelId.hasSuffix(".en") }
    public func canTranscribe(_ language: String) -> Bool {
        if let capabilities { return capabilities.canTranscribe(language) }
        return language == "en"
    }
    /// v1 English receipts freeze the pre-upgrade encoding so an existing
    /// installation is never re-downloaded just because the catalog grew.
    private struct ReceiptV1: Encodable {
        let modelId: String, modelRepo: String, modelRevision: String, modelSubdirectory: String
        let tokenizerRepo: String, tokenizerRevision: String, whisperkitRevision: String
        let totalBytes: Int64, files: [ModelFile]
        init(_ model: ModelEntry) {
            modelId = model.modelId; modelRepo = model.modelRepo; modelRevision = model.modelRevision
            modelSubdirectory = model.modelSubdirectory; tokenizerRepo = model.tokenizerRepo
            tokenizerRevision = model.tokenizerRevision; whisperkitRevision = model.whisperkitRevision
            totalBytes = model.totalBytes; files = model.files
        }
    }
    public var receipt: String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let value: Data
        if ModelCatalog.englishModels.contains(modelId) {
            value = (try? encoder.encode(ReceiptV1(self))) ?? Data()
        } else {
            value = (try? encoder.encode(self)) ?? Data()
        }
        return SHA256.hash(data: value).map { String(format: "%02x", $0) }.joined()
    }
    public func validate() throws {
        let multilingual = ModelCatalog.multilingualModels.contains(modelId)
        guard ModelCatalog.allModels.contains(modelId),
              modelRepo == "argmaxinc/whisperkit-coreml", modelSubdirectory == "openai_whisper-" + modelId,
              tokenizerRepo == "openai/whisper-" + modelId,
              Self.isHex(modelRevision, length: 40), Self.isHex(tokenizerRevision, length: 40),
              whisperkitRevision == "e2adabbe7d98dc4d0ab9a5b75424ecc42a9cdbef",
              (1...512).contains(files.count), totalBytes > 0, totalBytes < 4_000_000_000 else {
            throw ModelFileError.invalidCatalog
        }
        if let capabilities {
            guard capabilities.multilingual == multilingual else { throw ModelFileError.invalidCatalog }
            if multilingual {
                guard Set(capabilities.asrLanguages) == ["en", "zh"],
                      Set(capabilities.translationPairs) == ["en>zh-Hans", "zh-Hans>en"] else { throw ModelFileError.invalidCatalog }
            } else {
                guard capabilities.asrLanguages == ["en"], capabilities.translationPairs.isEmpty else { throw ModelFileError.invalidCatalog }
            }
        }
        var paths = Set<String>(); var sum: Int64 = 0
        let tokenizerNames: Set<String> = ["tokenizer.json", "tokenizer_config.json", "config.json", "generation_config.json",
            "special_tokens_map.json", "added_tokens.json", "vocab.json", "merges.txt", "normalizer.json"]
        for file in files {
            try Self.validatePath(file.localPath); try Self.validatePath(file.remotePath)
            guard file.bytes > 0, file.bytes < 3_000_000_000, Self.isHex(file.sha256, length: 64),
                  paths.insert(file.localPath).inserted else { throw ModelFileError.invalidCatalog }
            switch file.source {
            case "model":
                guard file.remotePath.hasPrefix(modelSubdirectory + "/"),
                      file.localPath == "model/" + file.remotePath.dropFirst(modelSubdirectory.count + 1) else {
                    throw ModelFileError.invalidCatalog
                }
            case "tokenizer":
                guard tokenizerNames.contains(file.remotePath), file.localPath == "tokenizer/" + file.remotePath else {
                    throw ModelFileError.invalidCatalog
                }
            default: throw ModelFileError.invalidCatalog
            }
            sum += file.bytes
        }
        let required: Set<String> = ["model/config.json", "model/generation_config.json", "tokenizer/config.json",
                                    "tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json"]
        guard sum == totalBytes, required.isSubset(of: paths),
              ["AudioEncoder", "MelSpectrogram", "TextDecoder"].allSatisfy({ component in
                  paths.contains { $0.hasPrefix("model/\(component).mlmodelc/") }
              }) else { throw ModelFileError.invalidCatalog }
    }
    public func downloadURL(for file: ModelFile) throws -> URL {
        try Self.validatePath(file.remotePath)
        let repo = file.source == "model" ? modelRepo : tokenizerRepo
        let revision = file.source == "model" ? modelRevision : tokenizerRevision
        var url = URL(string: "https://huggingface.co")!
        for part in (repo + "/resolve/" + revision + "/" + file.remotePath).split(separator: "/") {
            url.appendPathComponent(String(part))
        }
        return url
    }
    public static func validatePath(_ path: String) throws {
        guard !path.isEmpty, path.utf8.count < 1024, !path.contains("\\"), !path.contains(":"),
              path.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }),
              path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ModelFileError.unsafePath
        }
    }
    private static func isHex(_ text: String, length: Int) -> Bool {
        text.utf8.count == length && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public struct ModelFile: Codable, Sendable {
    public let source: String
    public let remotePath: String
    public let localPath: String
    public let bytes: Int64
    public let sha256: String
}

public enum ModelIntegrity {
    public static func verify(_ url: URL, file: ModelFile) throws {
        let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink != true,
              Int64(attributes.fileSize ?? -1) == file.bytes else { throw ModelFileError.corruptFile(file.localPath) }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var digest = SHA256()
        while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
            try Task.checkCancellation(); digest.update(data: chunk)
        }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == file.sha256 else {
            throw ModelFileError.corruptFile(file.localPath)
        }
        if file.localPath.hasSuffix(".json") {
            _ = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        }
    }
}
