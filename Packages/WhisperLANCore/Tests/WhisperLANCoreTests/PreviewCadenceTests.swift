import XCTest
@testable import WhisperLANCore

final class PreviewCadenceTests: XCTestCase {
    func testSlowDecodeBacksOffAndFastDecodesRecoverWithHysteresis() {
        var cadence = PreviewCadence(sourceCount: 1)
        XCTAssertEqual(cadence.intervalSeconds, 1)
        cadence.record(decodeSeconds: 3)
        XCTAssertEqual(cadence.intervalSeconds, 4)
        cadence.record(decodeSeconds: 0.05)
        XCTAssertEqual(cadence.intervalSeconds, 4, "A single faster call must not oscillate the cadence")
        for _ in 0..<12 { cadence.record(decodeSeconds: 0.05) }
        XCTAssertEqual(cadence.intervalSeconds, 1)
        cadence.record(decodeSeconds: 100)
        XCTAssertEqual(cadence.minimumSamples, 64000)
        XCTAssertEqual(PreviewCadence(sourceCount: 1).intervalSeconds, 1, "New sessions start independently")
    }

    func testTwoSourcesReserveMoreComputeAndInvalidTimingCannotPoisonRecovery() {
        var single = PreviewCadence(sourceCount: 1), dual = PreviewCadence(sourceCount: 2)
        single.record(decodeSeconds: 0.4); dual.record(decodeSeconds: 0.4)
        XCTAssertEqual(single.intervalSeconds, 1); XCTAssertEqual(dual.intervalSeconds, 2)
        for value in [Double.nan, .infinity, -.infinity, -1] { dual.record(decodeSeconds: value) }
        XCTAssertEqual(dual.intervalSeconds, 2)
        for _ in 0..<6 { dual.record(decodeSeconds: 0) }
        XCTAssertEqual(dual.intervalSeconds, 1)
    }

    func testReducedPreviewCadenceNeverDelaysFinalOrDropsTail() throws {
        let stream = MediaStream(source: .system, id: 7)
        var buffer = try DualAudioBuffer(streams: [stream], segmentation: .seconds4, livePreview: true)
        for seq in 0..<5 {
            _ = try buffer.accept(PCMFrame(streamID: 7, sequence: UInt64(seq), startSample: UInt64(seq * 3200), samples: Array(repeating: 1000, count: 3200)))
        }
        XCTAssertNil(buffer.next(previewMinimumSamples: 64000))
        let draft = try XCTUnwrap(buffer.next())
        XCTAssertFalse(buffer.previewWasSuperseded(draft))
        for seq in 5..<21 {
            _ = try buffer.accept(PCMFrame(streamID: 7, sequence: UInt64(seq), startSample: UInt64(seq * 3200), samples: Array(repeating: 1000, count: 3200)))
        }
        XCTAssertTrue(buffer.previewWasSuperseded(draft))
        try buffer.end(streamID: 7, sequence: 20, end: 67200)
        try buffer.complete(draft.id)
        let final = try XCTUnwrap(buffer.next(previewMinimumSamples: 64000))
        XCTAssertTrue(final.isFinal); XCTAssertEqual(final.id, draft.id); XCTAssertEqual(final.revision, 2)
        XCTAssertEqual(final.samples.count, 64000)
        try buffer.complete(final.id)
        let tail = try XCTUnwrap(buffer.next(previewMinimumSamples: 64000))
        XCTAssertTrue(tail.isFinal); XCTAssertEqual(tail.start, 64000); XCTAssertEqual(tail.samples.count, 3200)
        try buffer.complete(tail.id)
        XCTAssertTrue(buffer.isFinished); XCTAssertEqual(buffer.bufferedSamples, 0)
    }
}
