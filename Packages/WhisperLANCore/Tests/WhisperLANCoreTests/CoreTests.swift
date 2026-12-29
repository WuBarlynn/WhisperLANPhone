import XCTest
import AVFoundation
@testable import WhisperLANCore

final class CoreTests: XCTestCase {
    func frame(seq: UInt64 = 0, start: UInt64 = 0, count: Int = 1600, gap: Bool = false) throws -> PCMFrame {
        try PCMFrame(streamID: 1, sequence: seq, startSample: start, discontinuity: gap,
                     samples: Array(repeating: -1234, count: count))
    }
    func testPCMGoldenLayoutAndExtremes() throws {
        let original = try PCMFrame(streamID: 0x01020304, sequence: 0x102030405060708,
            startSample: 123, captureMonotonicUS: 987, discontinuity: true, samples: [.min, -1, 0, 1, .max])
        let bytes = original.encoded()
        XCTAssertEqual(Array(bytes.prefix(16)), [87, 76, 67, 80, 1, 1, 1, 0, 48, 0, 0, 0, 4, 3, 2, 1])
        XCTAssertEqual(Array(bytes.suffix(10)), [0, 128, 255, 255, 0, 0, 1, 0, 255, 127])
        XCTAssertEqual(try PCMFrame(decoding: bytes), original)
        XCTAssertEqual(PCMFrame.quantize(.nan), 0)
        XCTAssertEqual(PCMFrame.quantize(.infinity), 0)
        XCTAssertEqual(PCMFrame.quantize(-1), .min)
        XCTAssertEqual(PCMFrame.quantize(1), .max)
        XCTAssertEqual(PCMFrame.quantize(0.5), 16384)
    }
    func testRejectMalformedAndTruncatedFrames() throws {
        let valid = try frame(count: 8).encoded()
        for length in 0..<valid.count { XCTAssertThrowsError(try PCMFrame(decoding: Data(valid.prefix(length)))) }
        for offset in [0, 4, 5, 6, 8, 10, 32, 36] {
            var bad = valid; bad[offset] = 255; XCTAssertThrowsError(try PCMFrame(decoding: bad))
        }
        XCTAssertThrowsError(try frame(start: UInt64.max))
        XCTAssertThrowsError(try frame(count: 0))
        XCTAssertThrowsError(try frame(count: 3201))
        // Nonzero Data base index must not cause unsafe loads or indexing traps.
        let prefixed = Data([0, 0]) + valid
        XCTAssertEqual(try PCMFrame(decoding: prefixed.dropFirst(2)), try frame(count: 8))
    }
    func testUInt64WirePrecision() throws {
        let value = SamplePosition(UInt64.max)
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "\"18446744073709551615\"")
        XCTAssertEqual(try JSONDecoder().decode(SamplePosition.self, from: data), value)
        for bad in ["16000", "\"01\"", "\"-1\"", "\"18446744073709551616\""] {
            XCTAssertThrowsError(try JSONDecoder().decode(SamplePosition.self, from: Data(bad.utf8)))
        }
    }
    func testAuthenticationAndBoundedFlow() throws {
        var receiver = try ReceiveWindow(streamID: 1, capacity: 3200)
        XCTAssertThrowsError(try receiver.accept(frame(), authenticated: false))
        try receiver.accept(frame(), authenticated: true)
        XCTAssertThrowsError(try receiver.accept(frame(), authenticated: true))
        try receiver.accept(frame(seq: 1, start: 1600), authenticated: true)
        XCTAssertThrowsError(try receiver.accept(frame(seq: 2, start: 3200), authenticated: true))
        XCTAssertEqual(receiver.bufferedSamples, 3200)
        _ = receiver.consume()
        try receiver.accept(frame(seq: 2, start: 3200), authenticated: true)
        XCTAssertEqual(receiver.bufferedSamples, 3200)
        _ = receiver.consume(); _ = receiver.consume()
        try receiver.gap(from: 4800, to: 8000, nextSequence: 5)
        XCTAssertThrowsError(try receiver.accept(frame(seq: 5, start: 8000), authenticated: true))
        try receiver.accept(frame(seq: 5, start: 8000, gap: true), authenticated: true)
        try receiver.end(lastSequence: 5, lastEnd: 9600)
        XCTAssertThrowsError(try receiver.accept(frame(seq: 6, start: 9600), authenticated: true))
    }
    func testEmptyStreamAndGapValidation() throws {
        var receiver = try ReceiveWindow(streamID: 1)
        XCTAssertThrowsError(try receiver.gap(from: 1, to: 2, nextSequence: 0))
        try receiver.end(lastSequence: nil, lastEnd: 0)
        XCTAssertThrowsError(try receiver.gap(from: 0, to: 10, nextSequence: 1))
    }
    func testCaptionRevisionsAndTranslationRaces() throws {
        let identity = StreamIdentity(sessionID: UUID(), streamID: 1, modelEpoch: 1)
        let segment = UUID()
        func caption(_ revision: UInt32, _ final: Bool = false) throws -> Caption {
            try Caption(identity: identity, segmentID: segment, revision: revision, text: "Please restart",
                        startSample: 0, endSample: 16000, isFinal: final)
        }
        var store = CaptionStore(); store.activate(identity)
        XCTAssertTrue(store.merge(try caption(1)))
        XCTAssertTrue(store.merge(try caption(3, true)))
        XCTAssertFalse(store.merge(try caption(2)))
        XCTAssertFalse(store.merge(try caption(3, true)))
        XCTAssertFalse(store.merge(try caption(4)))
        XCTAssertFalse(store.acceptsTranslation(for: try caption(1)))
        XCTAssertTrue(store.acceptsTranslation(for: try caption(3, true)))
        store.activate(.init(sessionID: UUID(), streamID: 1, modelEpoch: 2))
        XCTAssertFalse(store.merge(try caption(5)))
        XCTAssertFalse(store.acceptsTranslation(for: try caption(3, true)))
        XCTAssertEqual(store.captions.count, 1)
    }
    func testRetractionBlocksLatePartial() throws {
        let identity = StreamIdentity(sessionID: UUID(), streamID: 1, modelEpoch: 1)
        let segment = UUID()
        var store = CaptionStore(); store.activate(identity)
        XCTAssertTrue(store.retract(identity: identity, segmentID: segment, revision: 4))
        XCTAssertFalse(store.merge(try Caption(identity: identity, segmentID: segment, revision: 3,
            text: "yes", startSample: 0, endSample: 100, isFinal: false)))
    }
    func testHMACRoleAndPurposeSeparation() throws {
        let id = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let key = Data(repeating: 7, count: 32)
        func transcript(_ purpose: AuthProof.Purpose = .media, _ role: AuthProof.Role = .server) throws -> Data {
            try AuthProof.transcript(purpose: purpose, pairID: id, initiator: id, responder: id,
                challengeID: id, clientNonce: Data(repeating: 1, count: 32), serverNonce: Data(repeating: 2, count: 32), role: role)
        }
        let body = try transcript()
        XCTAssertEqual(Array(body.prefix(22)), Array("wlcap-auth-v1".utf8) + [0, 0, 0, 5] + Array("media".utf8))
        let proof = try AuthProof.sign(body, key: key)
        XCTAssertTrue(AuthProof.verify(proof, transcript: body, key: key))
        XCTAssertFalse(AuthProof.verify(proof, transcript: try transcript(.invite), key: key))
        XCTAssertFalse(AuthProof.verify(proof, transcript: try transcript(.media, .client), key: key))
        XCTAssertFalse(AuthProof.verify(proof, transcript: body, key: Data(repeating: 8, count: 32)))
    }
    func testContinuousResamplingAcrossIrregularBlocks() throws {
        for rate in [16000.0, 44100.0, 48000.0] {
            for channels: AVAudioChannelCount in [1, 2] {
                let converter = PCMConverter()
                let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: false)!
                var inputPosition = 0; var output: [Int16] = []
                let total = Int(rate * 2)
                let blocks = [137, 511, 997, 1024, 313]
                var block = 0
                while inputPosition < total {
                    let count = min(blocks[block % blocks.count], total - inputPosition)
                    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
                    buffer.frameLength = AVAudioFrameCount(count)
                    for channel in 0..<Int(channels) {
                        for i in 0..<count { buffer.floatChannelData![channel][i] = Float(sin(2 * .pi * 440 * Double(inputPosition + i) / rate)) * 0.25 }
                    }
                    output += try converter.convert(buffer)
                    inputPosition += count; block += 1
                }
                output += try converter.finish()
                XCTAssertLessThanOrEqual(abs(output.count - 32000), 32, "\(rate) Hz / \(channels) channels: \(output.count)")
                XCTAssertGreaterThan(output.map { abs(Int($0)) }.max() ?? 0, 4000)
                let interior = output.dropFirst(1000).dropLast(1000)
                let crossings = zip(interior, interior.dropFirst()).filter { $0 < 0 && $1 >= 0 }.count
                XCTAssertEqual(Double(crossings) / (Double(interior.count) / 16000), 440, accuracy: 2)
            }
        }
    }
}
