import Foundation

public struct StreamIdentity: Hashable, Sendable {
    public let sessionID: UUID
    public let streamID: UInt32
    public let modelEpoch: UInt32
    public init(sessionID: UUID, streamID: UInt32, modelEpoch: UInt32) {
        self.sessionID = sessionID; self.streamID = streamID; self.modelEpoch = modelEpoch
    }
}

public struct Caption: Equatable, Sendable {
    public let identity: StreamIdentity
    public let segmentID: UUID
    public let revision: UInt32
    public let text: String
    public let startSample: UInt64
    public let endSample: UInt64
    public let isFinal: Bool
    public init(identity: StreamIdentity, segmentID: UUID, revision: UInt32, text: String,
                startSample: UInt64, endSample: UInt64, isFinal: Bool) throws {
        guard revision > 0, !text.isEmpty, text.utf8.count <= 4096, startSample < endSample,
              identity.streamID > 0, identity.modelEpoch > 0 else { throw ProtocolFailure.invalidCaption }
        self.identity = identity; self.segmentID = segmentID; self.revision = revision; self.text = text
        self.startSample = startSample; self.endSample = endSample; self.isFinal = isFinal
    }
}

/// Final history and deduplication metadata both have hard limits.
public struct CaptionStore: Sendable {
    public private(set) var active: StreamIdentity?
    public private(set) var captions: [Caption] = []
    private var retractions: [UUID: UInt32] = [:]
    private var retractionOrder: [UUID] = []
    public let limit: Int
    public init(limit: Int = 256) { self.limit = max(1, min(limit, 1024)) }
    public mutating func activate(_ identity: StreamIdentity) {
        invalidate(); active = identity
    }
    public mutating func invalidate() {
        active = nil; captions.removeAll { !$0.isFinal }; retractions.removeAll(); retractionOrder.removeAll()
    }
    @discardableResult public mutating func merge(_ caption: Caption) -> Bool {
        guard caption.identity == active, caption.revision > (retractions[caption.segmentID] ?? 0) else { return false }
        if let i = captions.firstIndex(where: { $0.identity == caption.identity && $0.segmentID == caption.segmentID }) {
            guard !captions[i].isFinal, caption.revision > captions[i].revision else { return false }
            captions[i] = caption
        } else {
            captions.append(caption)
            if captions.count > limit { captions.removeFirst(captions.count - limit) }
        }
        return true
    }
    @discardableResult public mutating func retract(identity: StreamIdentity, segmentID: UUID, revision: UInt32) -> Bool {
        guard identity == active, revision > (retractions[segmentID] ?? 0) else { return false }
        if let item = captions.first(where: { $0.identity == identity && $0.segmentID == segmentID }) {
            guard !item.isFinal, revision > item.revision else { return false }
        }
        captions.removeAll { $0.identity == identity && $0.segmentID == segmentID }
        if retractions[segmentID] == nil { retractionOrder.append(segmentID) }
        retractions[segmentID] = revision
        if retractionOrder.count > limit { retractions.removeValue(forKey: retractionOrder.removeFirst()) }
        return true
    }
    public func acceptsTranslation(for caption: Caption) -> Bool {
        caption.identity == active && captions.contains(caption)
    }
}
