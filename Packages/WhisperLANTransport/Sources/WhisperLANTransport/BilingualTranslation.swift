import Foundation
import WhisperLANCore

/// One sentence slot inside a Mac bubble. All ranges are UTF-8, left-closed,
/// right-open, and never split a grapheme cluster.
public struct TranslationSpan: Codable, Equatable, Sendable {
    public let segmentID: UUID
    public let segmentRevision: Int
    public let pieceStart: Int
    public let pieceEnd: Int
    public let bubbleStart: Int
    public let bubbleEnd: Int
    public init(segmentID: UUID, segmentRevision: Int, pieceStart: Int, pieceEnd: Int, bubbleStart: Int, bubbleEnd: Int) {
        self.segmentID = segmentID; self.segmentRevision = segmentRevision
        self.pieceStart = pieceStart; self.pieceEnd = pieceEnd
        self.bubbleStart = bubbleStart; self.bubbleEnd = bubbleEnd
    }
    enum CodingKeys: String, CodingKey {
        case segmentID = "segment_id", segmentRevision = "segment_revision"
        case pieceStart = "piece_start", pieceEnd = "piece_end"
        case bubbleStart = "bubble_start", bubbleEnd = "bubble_end"
    }
    public func validate() throws {
        guard segmentRevision >= 1, segmentRevision <= 4096,
              pieceStart >= 0, pieceEnd > pieceStart, bubbleStart >= 0, bubbleEnd > bubbleStart else {
            throw TransportError.invalidMessage
        }
    }
    public static func encodeList(_ spans: [TranslationSpan]) throws -> String {
        guard !spans.isEmpty, spans.count <= 32 else { throw TransportError.invalidMessage }
        for span in spans { try span.validate() }
        let encoder = JSONEncoder(); encoder.outputFormatting = []
        let data = try encoder.encode(spans)
        guard data.count <= 4096, let text = String(data: data, encoding: .utf8) else { throw TransportError.invalidMessage }
        return text
    }
    public static func decodeList(_ text: String) throws -> [TranslationSpan] {
        guard !text.isEmpty, text.utf8.count <= 4096, let data = text.data(using: .utf8) else { throw TransportError.invalidMessage }
        let spans = try JSONDecoder().decode([TranslationSpan].self, from: data)
        guard !spans.isEmpty, spans.count <= 32 else { throw TransportError.invalidMessage }
        for span in spans { try span.validate() }
        return spans
    }
}

public enum TranslationScope: String, Sendable { case live, history }

/// Everything that must still be true before a translation may reach the phone.
public struct BilingualTranslationRequest: Sendable, Equatable {
    public let text: String
    public let source: String
    public let target: String
    public let audioSource: AudioSource
    public let captionID: UUID
    public let mediaSessionID: UUID?
    public let streamID: UInt32
    public let bubbleRevision: Int
    public let policyEpoch: UInt64
    public let spans: [TranslationSpan]
    public let batchID: String
    public let scope: TranslationScope
    public init(text: String, source: String, target: String, audioSource: AudioSource, captionID: UUID,
                mediaSessionID: UUID?, streamID: UInt32, bubbleRevision: Int, policyEpoch: UInt64,
                spans: [TranslationSpan], batchID: String, scope: TranslationScope) {
        self.text = text; self.source = source; self.target = target; self.audioSource = audioSource
        self.captionID = captionID; self.mediaSessionID = mediaSessionID; self.streamID = streamID
        self.bubbleRevision = bubbleRevision; self.policyEpoch = policyEpoch; self.spans = spans
        self.batchID = batchID; self.scope = scope
    }
    public func validate() throws {
        try PhoneTranslation.validate(text: text, source: source, target: target)
        guard RecognitionLanguage.isValidTarget(target), audioSource == .system || audioSource == .microphone,
              (1...4096).contains(bubbleRevision), !batchID.isEmpty, batchID.utf8.count <= 128 else {
            throw TransportError.invalidMessage
        }
        switch scope {
        case .live:
            guard mediaSessionID != nil, streamID > 0, !spans.isEmpty else { throw TransportError.invalidMessage }
        case .history:
            guard spans.isEmpty else { throw TransportError.invalidMessage }
        }
        if !spans.isEmpty { _ = try TranslationSpan.encodeList(spans) }
    }
    func encodedBody() throws -> [String: String] {
        try validate()
        var result = [
            "original": text, "source": source, "target": target,
            "audio_source": audioSource.rawValue, "caption_id": captionID.uuidString,
            "media_session_id": mediaSessionID?.uuidString ?? "",
            "stream_id": String(streamID), "bubble_revision": String(bubbleRevision),
            "policy_epoch": String(policyEpoch), "batch_id": batchID, "scope": scope.rawValue
        ]
        result["spans"] = spans.isEmpty ? "" : try TranslationSpan.encodeList(spans)
        return result
    }
}

public struct BilingualTranslationReceipt: Sendable {
    public let translation: PhoneTranslation
    public let requestID: UUID
    public let request: BilingualTranslationRequest
    public init(translation: PhoneTranslation, requestID: UUID, request: BilingualTranslationRequest) {
        self.translation = translation; self.requestID = requestID; self.request = request
    }
}

public enum BilingualTranslationError: Error, Equatable, Sendable {
    case rejected(String)
    case superseded
}
