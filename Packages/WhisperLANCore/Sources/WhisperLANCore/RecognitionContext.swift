import Foundation

/// Canonical recognition language identifiers used by the phone decoder,
/// the v5 media streams and the translation request identity.
public enum RecognitionLanguage {
    public static let english = "en"
    public static let chinese = "zh"
    public static let simplifiedChinese = "zh-Hans"
    public static func target(for asr: String) -> String? {
        switch asr {
        case english: return simplifiedChinese
        case chinese: return english
        default: return nil
        }
    }
    public static func isValidASR(_ value: String) -> Bool {
        value == english || value == chinese
    }
    public static func isValidTarget(_ value: String) -> Bool {
        value == english || value == simplifiedChinese
    }
}

/// Immutable identity attached to every decode. A cached preview may only be
/// reused when the full context and audio endpoint match.
public struct RecognitionContext: Sendable, Equatable {
    public let sessionID: UUID
    public let streamID: UInt32
    public let source: AudioSource
    public let language: String
    public let segmentID: UUID
    public init(sessionID: UUID, streamID: UInt32, source: AudioSource, language: String, segmentID: UUID) {
        self.sessionID = sessionID; self.streamID = streamID; self.source = source
        self.language = language; self.segmentID = segmentID
    }
    public var targetLanguage: String? { RecognitionLanguage.target(for: language) }
}
