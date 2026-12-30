import Foundation

public enum AudioSource: String, Codable, Sendable, CaseIterable { case system, microphone }
public struct MediaStream: Codable, Equatable, Sendable {
    public let source: AudioSource
    public let id: UInt32
    /// v5 only. v4 streams omit both fields and decode as English.
    public let asr: String?
    public let target: String?
    public init(source: AudioSource, id: UInt32, asr: String? = nil, target: String? = nil) {
        self.source = source; self.id = id; self.asr = asr; self.target = target
    }
    public var recognitionLanguage: String { asr ?? RecognitionLanguage.english }
    public var translationTarget: String { target ?? RecognitionLanguage.simplifiedChinese }
}
public struct MediaCaption: Codable, Equatable, Sendable {
    public let streamID: UInt32
    public let segmentID: UUID
    public let start: SamplePosition
    public let end: SamplePosition
    public let text: String
    public let revision: Int
    public let isFinal: Bool
    /// v5 only: first voiced sample inside [start, end). Ordering across streams
    /// uses the stream origin plus this absolute sample position.
    public let voiceStartSample: UInt64?
    public init(streamID: UInt32, segmentID: UUID, start: UInt64, end: UInt64, text: String, revision: Int = 1,
                isFinal: Bool = true, voiceStartSample: UInt64? = nil) {
        self.streamID = streamID; self.segmentID = segmentID
        self.start = .init(start); self.end = .init(end); self.text = text
        self.revision = revision; self.isFinal = isFinal; self.voiceStartSample = voiceStartSample
    }
}
/// Separate typed envelope; connection/auth messages retain their original v1 encoding.
/// v4 supports token progress, then exactly one final per segment (up to 4096 revisions).
public struct MediaMessage: Codable, Sendable {
    public enum Body: Codable, Sendable {
        case start(streams: [MediaStream])
        case ready(model: String, language: String, capacity: Int)
        case ack(streamID: UInt32, end: SamplePosition)
        case end(streamID: UInt32, sequence: SamplePosition?, end: SamplePosition)
        case caption(MediaCaption)
        case stop(reason: String)
        case finished
        case stopped
    }
    public let version: Int
    public let type: String
    public let sessionID: UUID
    public let body: Body
    public init(sessionID: UUID, body: Body) { version = 4; type = "media"; self.sessionID = sessionID; self.body = body }
    public func encoded() throws -> Data { try validate(); return try JSONEncoder().encode(self) }
    public static func isMedia(_ data: Data) -> Bool {
        guard data.count <= 65536, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["type"] as? String == "media"
    }
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 65536 else { throw ProtocolFailure.invalidFrame }
        let value = try JSONDecoder().decode(Self.self, from: data); try value.validate(); return value
    }
    private func validate() throws {
        guard version == 4, type == "media" else { throw ProtocolFailure.unsupportedVersion }
        switch body {
        case .start(let streams):
            guard (1...2).contains(streams.count), streams.contains(where: { $0.source == .system }),
                  Set(streams.map(\.id)).count == streams.count, Set(streams.map(\.source)).count == streams.count,
                  streams.allSatisfy({ $0.id > 0 }) else { throw ProtocolFailure.wrongStream }
        case .ready(let model, let language, let capacity):
            guard ["base.en", "small.en", "medium.en"].contains(model), language == "en", capacity == 32000 else { throw ProtocolFailure.invalidTransition }
        case .ack(let id, _), .end(let id, _, _): guard id > 0 else { throw ProtocolFailure.wrongStream }
        case .caption(let caption):
            guard caption.streamID > 0, caption.end.value > caption.start.value,
                  caption.end.value - caption.start.value <= 128000, (1...4096).contains(caption.revision), caption.text.utf8.count <= 16384 else { throw ProtocolFailure.invalidCaption }
        case .stop(let reason): guard !reason.isEmpty, reason.utf8.count <= 512 else { throw ProtocolFailure.invalidTransition }
        case .finished, .stopped: break
        }
    }
}

public struct AudioSegment: Sendable {
    public let stream: MediaStream
    public let id: UUID
    public let start: UInt64
    public let samples: [Int16]
    public var revision: Int = 1
    public var isFinal: Bool = true
    public var end: UInt64 { start + UInt64(samples.count) }
}

/// Local phone preference; all choices fit the existing v2 eight-second caption limit.
public enum AudioSegmentation: Int, CaseIterable, Codable, Sendable {
    case seconds4 = 4, seconds6 = 6, seconds8 = 8
    public var maximumSamples: Int { rawValue * 16000 }
}

/// Constant-size validation state per source. Finals cannot be revised or overlapped.
public struct MediaCaptionProgress: Sendable {
    private var finalizedEnd: UInt64 = 0
    private var finalizedID: UUID?
    private var interim: MediaCaption?
    public var awaitingFinal: Bool { interim != nil }
    public init() {}
    public mutating func accept(_ caption: MediaCaption, sentEnd: UInt64) throws {
        guard caption.start.value >= finalizedEnd, caption.end.value <= sentEnd,
              caption.end.value > caption.start.value, caption.end.value - caption.start.value <= 128000,
              (1...4096).contains(caption.revision), caption.text.utf8.count <= 16384,
              caption.segmentID != finalizedID else { throw ProtocolFailure.invalidCaption }
        if let previous = interim {
            guard caption.segmentID == previous.segmentID, caption.start == previous.start,
                  caption.end.value >= previous.end.value, caption.revision > previous.revision else {
                throw ProtocolFailure.invalidCaption
            }
        }
        if caption.isFinal {
            finalizedEnd = caption.end.value; finalizedID = caption.segmentID; interim = nil
        } else { interim = caption }
    }
}

/// Own from a single actor. Includes building, queued and in-flight PCM in the budget.
/// At most one pending final per source; overload is explicit, never silently re-numbered.
public struct DualAudioBuffer: Sendable {
    private struct Lane: Sendable {
        let stream: MediaStream
        var window: ReceiveWindow
        var building: [Int16] = []
        var start: UInt64 = 0
        var hasVoice = false
        var silence = 0
        var pending: AudioSegment?
        var segmentID = UUID()
        var revision = 0
        var previewSamples = 0
    }
    private var lanes: [UInt32: Lane] = [:]
    private var order: [UInt32] = []
    private var active: AudioSegment?
    private var last: UInt32?
    private let segmentation: AudioSegmentation
    private let livePreview: Bool
    public var isFinished: Bool { lanes.values.allSatisfy { $0.window.isEnded && $0.pending == nil && $0.building.isEmpty } && active == nil }
    public var bufferedSamples: Int { lanes.values.reduce(active?.samples.count ?? 0) { $0 + $1.building.count + ($1.pending?.samples.count ?? 0) } }
    /// Building + pending audio. Excludes the decoder's snapshot, but a preview's
    /// underlying building audio remains here until it becomes a final.
    public func waitingSamples(source: AudioSource) -> Int {
        lanes.values.filter { $0.stream.source == source }.reduce(0) { $0 + $1.building.count + ($1.pending?.samples.count ?? 0) }
    }
    public init(streams: [MediaStream], segmentation: AudioSegmentation = .seconds8, livePreview: Bool = false) throws {
        self.segmentation = segmentation; self.livePreview = livePreview
        _ = try MediaMessage(sessionID: UUID(), body: .start(streams: streams)).encoded()
        for stream in streams { lanes[stream.id] = Lane(stream: stream, window: try ReceiveWindow(streamID: stream.id)); order.append(stream.id) }
    }
    /// Only finalized audio awaiting a decode, excluding the phrase still being collected.
    public func queuedFinalSamples(source: AudioSource) -> Int {
        lanes.values.first(where: { $0.stream.source == source })?.pending?.samples.count ?? 0
    }
    public mutating func accept(_ frame: PCMFrame) throws -> UInt64 {
        guard var lane = lanes[frame.streamID] else { throw ProtocolFailure.wrongStream }
        let retained = lane.building.count + (lane.pending?.samples.count ?? 0) + (active?.stream.id == frame.streamID ? active!.samples.count : 0)
        guard retained + frame.samples.count <= 320000 else { throw ProtocolFailure.windowExceeded }
        try lane.window.accept(frame, authenticated: true)
        guard let accepted = lane.window.consume() else { throw ProtocolFailure.invalidTransition }
        var offset = 0
        while offset < accepted.samples.count {
            let count = min(segmentation.maximumSamples - lane.building.count, accepted.samples.count - offset)
            let block = accepted.samples[offset..<(offset + count)]
            if lane.building.isEmpty { lane.start = accepted.startSample + UInt64(offset) }
            lane.building.append(contentsOf: block)
            let energy = block.reduce(0.0) { $0 + pow(Double($1) / 32768, 2) } / Double(count)
            if energy >= 0.0001 { lane.hasVoice = true; lane.silence = 0 } else { lane.silence += count }
            offset += count
            if lane.building.count == segmentation.maximumSamples || (lane.building.count >= 16000 && lane.silence >= 9600) { try flush(&lane) }
        }
        lanes[frame.streamID] = lane
        return lane.window.consumedEnd
    }
    public mutating func end(streamID: UInt32, sequence: UInt64?, end: UInt64) throws {
        guard var lane = lanes[streamID] else { throw ProtocolFailure.wrongStream }
        try lane.window.end(lastSequence: sequence, lastEnd: end)
        // An end marker must not discard already-accepted PCM just because one final is queued.
        // Keep its bounded tail in building until next() frees the pending slot.
        if lane.pending == nil { try flush(&lane) }
        lanes[streamID] = lane
    }
    private func flush(_ lane: inout Lane) throws {
        if lane.hasVoice && lane.building.count >= 1600 {
            guard lane.pending == nil else { throw ProtocolFailure.windowExceeded }
            lane.pending = AudioSegment(stream: lane.stream, id: lane.segmentID, start: lane.start, samples: lane.building, revision: lane.revision + 1)
        }
        lane.building.removeAll(keepingCapacity: false); lane.hasVoice = false; lane.silence = 0
        lane.segmentID = UUID(); lane.revision = 0; lane.previewSamples = 0
    }
    public mutating func next(previewMinimumSamples: Int = 16000) -> AudioSegment? {
        guard active == nil else { return nil }
        let candidates = order.filter { $0 != last } + order.filter { $0 == last }
        for id in candidates {
            guard var lane = lanes[id] else { continue }
            if let next = lane.pending {
                lane.pending = nil
                if lane.window.isEnded {
                    // flush cannot overflow: the single pending slot was just freed.
                    if lane.hasVoice && lane.building.count >= 1600 {
                        lane.pending = AudioSegment(stream: lane.stream, id: lane.segmentID, start: lane.start, samples: lane.building, revision: lane.revision + 1)
                    }
                    lane.building.removeAll(); lane.hasVoice = false; lane.silence = 0
                }
                lanes[id] = lane; active = next; last = id; return next
            }
        }
        // Finals have priority. At most one snapshot is decoded, never a queue of old previews.
        // A lane with an earlier pending final cannot preview its next utterance.
        if livePreview {
            for id in candidates {
                guard var lane = lanes[id], lane.pending == nil, !lane.window.isEnded, lane.hasVoice,
                      lane.building.count - lane.previewSamples >= min(64000, max(16000, previewMinimumSamples)) else { continue }
                lane.previewSamples = lane.building.count; lane.revision += 1
                let preview = AudioSegment(stream: lane.stream, id: lane.segmentID, start: lane.start,
                    samples: lane.building, revision: lane.revision, isFinal: false)
                lanes[id] = lane; active = preview; last = id; return preview
            }
        }
        return nil
    }
    /// An in-flight preview may finish after silence/end/maximum length closed its segment.
    /// Its final still retains all audio and the next revision; only obsolete draft text is skipped.
    public func previewWasSuperseded(_ segment: AudioSegment) -> Bool {
        guard !segment.isFinal, let lane = lanes[segment.stream.id] else { return false }
        return lane.window.isEnded || lane.segmentID != segment.id
    }
    public mutating func complete(_ id: UUID) throws {
        guard active?.id == id else { throw ProtocolFailure.invalidTransition }
        active = nil
    }
}
