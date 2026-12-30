import Foundation
import AVFoundation
import CoreML
import WhisperKit
import WhisperLANCore

/// The SDK object never leaves this owner. InferenceEngine's in-flight gate serializes every call,
/// including across awaits; Sendable here expresses that ownership, not SDK thread safety.
private final class SerialWhisper: @unchecked Sendable {
    private let kit: WhisperKit
    private init(_ kit: WhisperKit) { self.kit = kit }
    static func load(folder: URL) async throws -> SerialWhisper {
        let config = WhisperKitConfig(
            modelFolder: folder.appendingPathComponent("model").path,
            tokenizerFolder: folder.appendingPathComponent("tokenizer"),
            computeOptions: .init(melCompute: .cpuAndGPU, audioEncoderCompute: .cpuAndNeuralEngine,
                                  textDecoderCompute: .cpuAndNeuralEngine, prefillCompute: .cpuOnly),
            verbose: false, prewarm: true, load: true, download: false)
        return try await SerialWhisper(WhisperKit(config))
    }
    func transcribe(_ audio: [Float], language: String, progress: (@Sendable (String) -> Void)? = nil) async throws -> String {
        let options = DecodingOptions(verbose: false, task: .transcribe, language: language,
            temperatureFallbackCount: 0, detectLanguage: false, skipSpecialTokens: true,
            withoutTimestamps: true, wordTimestamps: false, concurrentWorkerCount: 1)
        let result = try await kit.transcribe(audioArray: audio, decodeOptions: options, callback: { update in
                let text = update.text.replacingOccurrences(of: "<\\|[^>]*\\|>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let normalized = ChineseTextNormalizer.normalized(text, language: language)
                progress?(WhisperHallucinationFilter.clean(normalized, language: language) ?? "")
                return nil
            })
            .map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = ChineseTextNormalizer.normalized(result, language: language)
        return WhisperHallucinationFilter.clean(normalized, language: language) ?? ""
    }
    /// Proves the loaded tokenizer really carries each requested prompt token.
    /// A directory name or a catalog flag cannot substitute for this check.
    @discardableResult
    func validate(languages: [String]) throws -> [String: Int] {
        guard let tokenizer = kit.tokenizer else { throw ModelFileError.tokenizerMismatch("分词器未加载") }
        var ids: [String: Int] = [:]
        for language in languages {
            guard let id = tokenizer.convertTokenToId("<|\(language)|>") else {
                throw ModelFileError.tokenizerMismatch("缺少 <|\(language)|> 提示令牌")
            }
            ids[language] = id
        }
        if let english = ids["en"], let chinese = ids["zh"], english == chinese {
            throw ModelFileError.tokenizerMismatch("中英语言令牌相同")
        }
        guard tokenizer.convertTokenToId("<|transcribe|>") != nil else {
            throw ModelFileError.tokenizerMismatch("缺少 <|transcribe|> 任务令牌")
        }
        return ids
    }
    func unload() async { await kit.unloadModels() }
}

struct ProbeTranscription: Sendable {
    let text: String
    let audioSeconds: Double
    let decodeSeconds: Double
}

actor InferenceEngine {
    private var model: SerialWhisper?
    private var inFlight = false
    func load(folder: URL, requiredLanguages: [String] = ["en"]) async throws -> Double {
        guard !inFlight else { throw ModelFileError.busy }
        inFlight = true; defer { inFlight = false }
        if let model { await model.unload() }
        model = nil
        try Task.checkCancellation()
        let start = ContinuousClock.now
        let loaded = try await SerialWhisper.load(folder: folder)
        do { try loaded.validate(languages: requiredLanguages) }
        catch { await loaded.unload(); throw error }
        if Task.isCancelled { await loaded.unload(); throw CancellationError() }
        model = loaded
        return Self.seconds(start.duration(to: .now))
    }
    func unload() async throws {
        guard !inFlight else { throw ModelFileError.busy }
        inFlight = true; defer { inFlight = false }
        if let model { await model.unload() }
        model = nil
    }
    func transcribe(url: URL) async throws -> ProbeTranscription {
        guard !inFlight else { throw ModelFileError.busy }
        guard let model else { throw ModelFileError.missingFile }
        inFlight = true; defer { inFlight = false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard format.sampleRate > 0, Double(file.length) / format.sampleRate <= 30,
              file.length > 0, format.channelCount <= 8 else {
            throw NSError(domain: "WhisperLAN", code: 1, userInfo: [NSLocalizedDescriptionKey: "请选择不超过 30 秒的音频文件。"])
        }
        let converter = PCMConverter()
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)!
        var pcm: [Int16] = []
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer, frameCount: 4096)
            guard buffer.frameLength > 0 else { break }
            pcm += try converter.convert(buffer)
            guard pcm.count <= 480_512 else { throw ModelFileError.invalidCatalog }
        }
        pcm += try converter.finish()
        guard pcm.count >= 1600, pcm.count <= 480_512 else {
            throw NSError(domain: "WhisperLAN", code: 2, userInfo: [NSLocalizedDescriptionKey: "音频时长须为 0.1–30 秒。"])
        }
        try Task.checkCancellation()
        let start = ContinuousClock.now
        let text = try await model.transcribe(pcm.map { Float($0) / 32768 }, language: RecognitionLanguage.english)
        try Task.checkCancellation()
        return ProbeTranscription(text: text, audioSeconds: Double(pcm.count) / 16000,
                                  decodeSeconds: Self.seconds(start.duration(to: .now)))
    }
    func transcribe(samples: [Float], language: String = RecognitionLanguage.english,
                    progress: (@Sendable (String) -> Void)? = nil) async throws -> String {
        guard !inFlight else { throw ModelFileError.busy }
        guard let model else { throw ModelFileError.missingFile }
        guard RecognitionLanguage.isValidASR(language) else { throw ModelFileError.unsupportedLanguage(language) }
        guard (1600...128000).contains(samples.count), samples.allSatisfy({ $0.isFinite }) else { throw ModelFileError.invalidCatalog }
        inFlight = true; defer { inFlight = false }
        try Task.checkCancellation()
        let text = try await model.transcribe(samples, language: language, progress: progress)
        try Task.checkCancellation()
        return text
    }
    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }
}
