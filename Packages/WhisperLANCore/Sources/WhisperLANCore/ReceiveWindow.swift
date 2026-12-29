import Foundation

/// Connection-local receiver. Own this value from one session actor.
/// Accepted PCM remains bounded; consuming means transfer into another bounded buffer.
public struct ReceiveWindow: Sendable {
    public let streamID: UInt32
    public let capacity: UInt64
    public private(set) var acceptedEnd: UInt64 = 0
    public private(set) var consumedEnd: UInt64 = 0
    public private(set) var nextSequence: UInt64 = 0
    public private(set) var receiveLimit: UInt64
    public private(set) var isEnded = false
    private var needsDiscontinuity = false
    private var frames: [PCMFrame] = []
    public var bufferedSamples: Int { frames.reduce(0) { $0 + $1.samples.count } }

    public init(streamID: UInt32, capacity: UInt64 = 32_000) throws {
        guard streamID > 0, capacity > 0, capacity <= 480_000 else { throw ProtocolFailure.invalidFrame }
        self.streamID = streamID; self.capacity = capacity; self.receiveLimit = capacity
    }
    public mutating func accept(_ frame: PCMFrame, authenticated: Bool) throws {
        guard authenticated else { throw ProtocolFailure.unauthenticated }
        guard !isEnded, frame.streamID == streamID else { throw ProtocolFailure.wrongStream }
        guard frame.sequence == nextSequence, frame.startSample == acceptedEnd,
              frame.discontinuity == needsDiscontinuity else { throw ProtocolFailure.invalidSequence }
        guard frame.endSample <= receiveLimit else { throw ProtocolFailure.windowExceeded }
        frames.append(frame); acceptedEnd = frame.endSample; nextSequence += 1; needsDiscontinuity = false
    }
    public mutating func consume() -> PCMFrame? {
        guard !frames.isEmpty else { return nil }
        let frame = frames.removeFirst()
        consumedEnd = frame.endSample
        receiveLimit = consumedEnd > UInt64.max - capacity ? UInt64.max : consumedEnd + capacity
        return frame
    }
    /// The caller must first drain previously accepted frames into its bounded segment buffer.
    public mutating func gap(from: UInt64, to: UInt64, nextSequence: UInt64) throws {
        guard !isEnded, frames.isEmpty, from == acceptedEnd, to > from,
              nextSequence >= self.nextSequence, nextSequence < UInt64.max else { throw ProtocolFailure.invalidGap }
        acceptedEnd = to; consumedEnd = to; self.nextSequence = nextSequence; needsDiscontinuity = true
        receiveLimit = to > UInt64.max - capacity ? UInt64.max : to + capacity
    }
    public mutating func end(lastSequence: UInt64?, lastEnd: UInt64) throws {
        let expected: UInt64? = nextSequence == 0 ? nil : nextSequence - 1
        guard !isEnded, lastSequence == expected, lastEnd == acceptedEnd else { throw ProtocolFailure.invalidSequence }
        isEnded = true
    }
}
