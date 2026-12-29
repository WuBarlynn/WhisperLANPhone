import Foundation

public enum ProtocolFailure: Error, Equatable, Sendable {
    case invalidFrame, unsupportedVersion, invalidSequence, invalidGap
    case unauthenticated, wrongStream, windowExceeded, invalidCaption, invalidTransition
}

/// One complete WebSocket binary message. Byte parsing never assumes alignment.
public struct PCMFrame: Equatable, Sendable {
    public static let headerBytes = 48
    public static let maximumSamples = 3_200
    public let streamID: UInt32
    public let sequence: UInt64
    public let startSample: UInt64
    public let captureMonotonicUS: UInt64
    public let discontinuity: Bool
    public let samples: [Int16]
    public var endSample: UInt64 { startSample + UInt64(samples.count) }

    public init(streamID: UInt32, sequence: UInt64, startSample: UInt64,
                captureMonotonicUS: UInt64 = 0, discontinuity: Bool = false, samples: [Int16]) throws {
        guard streamID != 0, (1...Self.maximumSamples).contains(samples.count),
              startSample <= UInt64.max - UInt64(samples.count), sequence < UInt64.max else {
            throw ProtocolFailure.invalidFrame
        }
        self.streamID = streamID; self.sequence = sequence; self.startSample = startSample
        self.captureMonotonicUS = captureMonotonicUS; self.discontinuity = discontinuity; self.samples = samples
    }

    public init(decoding data: Data) throws {
        guard (49...6_448).contains(data.count) else { throw ProtocolFailure.invalidFrame }
        let b = Array(data)
        func value(_ offset: Int, _ count: Int) -> UInt64 {
            (0..<count).reduce(0) { $0 | UInt64(b[offset + $1]) << ($1 * 8) }
        }
        guard Array(b[0..<4]) == [0x57, 0x4c, 0x43, 0x50] else { throw ProtocolFailure.invalidFrame }
        guard b[4] == 1 else { throw ProtocolFailure.unsupportedVersion }
        guard b[5] == 1, value(6, 2) <= 1, value(8, 2) == 48, value(10, 2) == 0 else {
            throw ProtocolFailure.invalidFrame
        }
        let count = value(32, 4)
        guard count > 0, count <= 3_200, value(36, 4) == count * 2,
              data.count == 48 + Int(count) * 2 else { throw ProtocolFailure.invalidFrame }
        let samples = (0..<Int(count)).map { Int16(bitPattern: UInt16(value(48 + $0 * 2, 2))) }
        try self.init(streamID: UInt32(value(12, 4)), sequence: value(16, 8), startSample: value(24, 8),
                      captureMonotonicUS: value(40, 8), discontinuity: b[6] == 1, samples: samples)
    }

    public func encoded() -> Data {
        var data = Data([0x57, 0x4c, 0x43, 0x50, 1, 1])
        func append(_ value: UInt64, bytes: Int) {
            for shift in 0..<bytes { data.append(UInt8(truncatingIfNeeded: value >> (shift * 8))) }
        }
        append(discontinuity ? 1 : 0, bytes: 2); append(48, bytes: 2); append(0, bytes: 2)
        append(UInt64(streamID), bytes: 4); append(sequence, bytes: 8); append(startSample, bytes: 8)
        append(UInt64(samples.count), bytes: 4); append(UInt64(samples.count * 2), bytes: 4)
        append(captureMonotonicUS, bytes: 8)
        for sample in samples { append(UInt64(UInt16(bitPattern: sample)), bytes: 2) }
        return data
    }

    public static func quantize(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        return Int16(max(-32768, min(32767, (max(-1, min(1, value)) * 32768).rounded())))
    }
    public var floatSamples: [Float] { samples.map { Float($0) / 32768 } }
}

/// JSON UInt64 values must remain decimal strings, including values beyond 2^53.
public struct SamplePosition: Codable, Equatable, Sendable {
    public let value: UInt64
    public init(_ value: UInt64) { self.value = value }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        let text = try c.decode(String.self)
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
              let value = UInt64(text), String(value) == text else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "Expected canonical UInt64 decimal string")
        }
        self.value = value
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer(); try c.encode(String(value))
    }
}
