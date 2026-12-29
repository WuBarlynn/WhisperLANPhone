import XCTest
@testable import WhisperLANCore

final class MediaTests: XCTestCase {
    let streams = [MediaStream(source: .system, id: 7), MediaStream(source: .microphone, id: 8)]
    func testOneHourDualSourceTimelineRemainsBoundedAndComplete() throws {
        // Accelerated synthetic audio, not an hour-long runtime or a Whisper benchmark.
        var buffer = try DualAudioBuffer(streams: streams, livePreview: true)
        var finalEnds: [UInt32: UInt64] = [7: 0, 8: 0]
        var progress: [UInt32: MediaCaptionProgress] = [7: .init(), 8: .init()]
        var finals = 0, previews = 0, highWater = 0
        let started = Date()
        func drain(_ sentEnd: UInt64) throws {
            while let segment = buffer.next(previewMinimumSamples: 64000) {
                highWater = max(highWater, buffer.bufferedSamples)
                XCTAssertTrue(segment.samples.allSatisfy { $0 == (segment.stream.id == 7 ? 1000 : -2000) })
                try progress[segment.stream.id]!.accept(.init(streamID: segment.stream.id, segmentID: segment.id,
                    start: segment.start, end: segment.end, text: "fixture", revision: segment.revision, isFinal: segment.isFinal), sentEnd: sentEnd)
                if segment.isFinal {
                    XCTAssertEqual(segment.start, finalEnds[segment.stream.id])
                    finalEnds[segment.stream.id] = segment.end; finals += 1
                } else { previews += 1 }
                try buffer.complete(segment.id)
            }
        }
        let frames = 3600 * 5
        for sequence in 0..<frames {
            for stream in streams {
                _ = try buffer.accept(PCMFrame(streamID: stream.id, sequence: UInt64(sequence), startSample: UInt64(sequence * 3200),
                    samples: Array(repeating: stream.id == 7 ? 1000 : -2000, count: 3200)))
            }
            highWater = max(highWater, buffer.bufferedSamples)
            try drain(UInt64((sequence + 1) * 3200))
        }
        for stream in streams { try buffer.end(streamID: stream.id, sequence: UInt64(frames - 1), end: 57_600_000) }
        try drain(57_600_000)
        XCTAssertEqual(finalEnds, [7: 57_600_000, 8: 57_600_000])
        XCTAssertEqual(finals, 900); XCTAssertEqual(previews, 900)
        XCTAssertTrue(buffer.isFinished); XCTAssertEqual(buffer.bufferedSamples, 0)
        XCTAssertLessThanOrEqual(highWater, 640000)
        XCTAssertTrue(progress.values.allSatisfy { !$0.awaitingFinal })
        print("AUDIT synthetic_audio_seconds_per_source=3600 sources=2 finals=\(finals) previews=\(previews) high_water_samples=\(highWater) wall_seconds=\(Date().timeIntervalSince(started))")
    }
    func testTypedEnvelopeAndSourceValidation() throws {
        let message = MediaMessage(sessionID: UUID(), body: .start(streams: streams))
        let data = try message.encoded()
        XCTAssertTrue(MediaMessage.isMedia(data)); XCTAssertEqual(try MediaMessage.decode(data).sessionID, message.sessionID)
        XCTAssertThrowsError(try MediaMessage(sessionID: UUID(), body: .start(streams: [streams[0], streams[0]])).encoded())
        XCTAssertThrowsError(try MediaMessage(sessionID: UUID(), body: .start(streams: [streams[1]])).encoded())
        XCTAssertThrowsError(try MediaMessage(sessionID: UUID(), body: .ready(model: "base.en", language: "zh", capacity: 32000)).encoded())
    }
    func testSeparateTimelinesAndFairSerialScheduling() throws {
        var buffer = try DualAudioBuffer(streams: streams)
        for seq in 0..<40 {
            for stream in streams {
                _ = try buffer.accept(PCMFrame(streamID: stream.id, sequence: UInt64(seq), startSample: UInt64(seq * 3200),
                    samples: Array(repeating: stream.id == 7 ? 1000 : -2000, count: 3200)))
            }
        }
        let system = try XCTUnwrap(buffer.next()); XCTAssertEqual(system.stream.source, .system)
        XCTAssertTrue(system.samples.allSatisfy { $0 == 1000 }); XCTAssertEqual(system.end, 128000)
        XCTAssertNil(buffer.next(), "The model may only have one active decode")
        try buffer.complete(system.id)
        let mic = try XCTUnwrap(buffer.next()); XCTAssertEqual(mic.stream.source, .microphone)
        XCTAssertTrue(mic.samples.allSatisfy { $0 == -2000 }); XCTAssertEqual(mic.start, 0)
        try buffer.complete(mic.id)
        for stream in streams { try buffer.end(streamID: stream.id, sequence: 39, end: 128000) }
        XCTAssertTrue(buffer.isFinished); XCTAssertEqual(buffer.bufferedSamples, 0)
    }
    func testEndPreservesTailWhileBothSourcesHavePendingFinals() throws {
        var buffer = try DualAudioBuffer(streams: streams)
        for seq in 0..<45 {
            for stream in streams {
                _ = try buffer.accept(PCMFrame(streamID: stream.id, sequence: UInt64(seq), startSample: UInt64(seq * 3200),
                    samples: Array(repeating: stream.id == 7 ? 1000 : -2000, count: 3200)))
            }
        }
        for stream in streams { try buffer.end(streamID: stream.id, sequence: 44, end: 144000) }
        XCTAssertEqual(buffer.bufferedSamples, 288000)
        var ids: [UInt32] = [], sizes: [Int] = [], ends: [UInt64] = []
        while let segment = buffer.next() {
            ids.append(segment.stream.id); sizes.append(segment.samples.count); ends.append(segment.end)
            try buffer.complete(segment.id)
        }
        XCTAssertEqual(ids, [7, 8, 7, 8], "Long pending finals must not starve the other source's tail")
        XCTAssertEqual(sizes, [128000, 128000, 16000, 16000])
        XCTAssertEqual(ends, [128000, 128000, 144000, 144000])
        XCTAssertTrue(buffer.isFinished); XCTAssertEqual(buffer.bufferedSamples, 0)
    }
    func testOverloadIsExplicitAndBounded() throws {
        var buffer = try DualAudioBuffer(streams: streams)
        for seq in 0..<79 {
            _ = try buffer.accept(PCMFrame(streamID: 7, sequence: UInt64(seq), startSample: UInt64(seq * 3200), samples: Array(repeating: 3000, count: 3200)))
        }
        XCTAssertThrowsError(try buffer.accept(PCMFrame(streamID: 7, sequence: 79, startSample: 79 * 3200, samples: Array(repeating: 3000, count: 3200))))
        XCTAssertLessThanOrEqual(buffer.bufferedSamples, 320000)
        XCTAssertThrowsError(try buffer.accept(PCMFrame(streamID: 8, sequence: 1, startSample: 0, samples: [1])))
        XCTAssertThrowsError(try buffer.accept(PCMFrame(streamID: 99, sequence: 0, startSample: 0, samples: [1])))
    }
    func testSilenceAndTailFlush() throws {
        var buffer = try DualAudioBuffer(streams: [streams[0]])
        for seq in 0..<5 {
            _ = try buffer.accept(PCMFrame(streamID: 7, sequence: UInt64(seq), startSample: UInt64(seq * 3200), samples: Array(repeating: 0, count: 3200)))
        }
        XCTAssertNil(buffer.next()); XCTAssertEqual(buffer.bufferedSamples, 0)
        _ = try buffer.accept(PCMFrame(streamID: 7, sequence: 5, startSample: 16000, samples: Array(repeating: 2000, count: 1600)))
        try buffer.end(streamID: 7, sequence: 5, end: 17600)
        let tail = try XCTUnwrap(buffer.next()); XCTAssertEqual(tail.start, 16000); XCTAssertEqual(tail.end, 17600)
        try buffer.complete(tail.id); XCTAssertTrue(buffer.isFinished)
    }
    func testAllSegmentLengthsSplitAcrossFramesWithoutLosingTail() throws {
        for choice in AudioSegmentation.allCases {
            var buffer = try DualAudioBuffer(streams: streams, segmentation: choice)
            let total = choice.maximumSamples + 2000
            var position = 0, sequence: UInt64 = 0
            // 3001 does not divide any supported boundary.
            while position < total {
                let count = min(3001, total - position)
                for stream in streams {
                    _ = try buffer.accept(PCMFrame(streamID: stream.id, sequence: sequence,
                        startSample: UInt64(position), samples: Array(repeating: stream.id == 7 ? 1000 : -2000, count: count)))
                }
                position += count; sequence += 1
            }
            for stream in streams { try buffer.end(streamID: stream.id, sequence: sequence - 1, end: UInt64(total)) }
            var segments: [AudioSegment] = []
            while let segment = buffer.next() { segments.append(segment); try buffer.complete(segment.id) }
            XCTAssertEqual(segments.map(\.stream.id), [7, 8, 7, 8])
            XCTAssertEqual(segments.map(\.samples.count), [choice.maximumSamples, choice.maximumSamples, 2000, 2000])
            XCTAssertEqual(segments.map(\.start), [0, 0, UInt64(choice.maximumSamples), UInt64(choice.maximumSamples)])
            XCTAssertTrue(segments.allSatisfy { segment in segment.samples.allSatisfy { $0 == (segment.stream.id == 7 ? 1000 : -2000) } })
            XCTAssertTrue(buffer.isFinished)
        }
    }
    func testWaitingStatisticsExcludeActiveDecodeButRetainBothSources() throws {
        var buffer = try DualAudioBuffer(streams: streams, segmentation: .seconds4)
        for seq in 0..<21 {
            for stream in streams {
                _ = try buffer.accept(PCMFrame(streamID: stream.id, sequence: UInt64(seq), startSample: UInt64(seq * 3200),
                    samples: Array(repeating: 1000, count: 3200)))
            }
        }
        XCTAssertEqual(buffer.waitingSamples(source: .system), 67200)
        let active = try XCTUnwrap(buffer.next())
        XCTAssertEqual(buffer.waitingSamples(source: .system), 3200)
        XCTAssertEqual(buffer.waitingSamples(source: .microphone), 67200)
        XCTAssertEqual(buffer.bufferedSamples, 134400)
        try buffer.complete(active.id)
        XCTAssertEqual(buffer.bufferedSamples, 70400)
    }
    func testShortProfilesStillRejectPendingOverflow() throws {
        for choice in [AudioSegmentation.seconds4, .seconds6] {
            var buffer = try DualAudioBuffer(streams: [streams[0]], segmentation: choice)
            let frames = choice.maximumSamples * 2 / 3200
            for seq in 0..<(frames - 1) {
                _ = try buffer.accept(PCMFrame(streamID: 7, sequence: UInt64(seq), startSample: UInt64(seq * 3200),
                    samples: Array(repeating: 1000, count: 3200)))
            }
            XCTAssertThrowsError(try buffer.accept(PCMFrame(streamID: 7, sequence: UInt64(frames - 1),
                startSample: UInt64((frames - 1) * 3200), samples: Array(repeating: 1000, count: 3200))))
            XCTAssertLessThanOrEqual(buffer.bufferedSamples, 320000)
        }
    }
    func testLivePreviewsCoalesceAndFinalsHavePriority() throws {
        var buffer = try DualAudioBuffer(streams: streams, segmentation: .seconds4, livePreview: true)
        for seq in 0..<5 {
            for stream in streams {
                _ = try buffer.accept(PCMFrame(streamID: stream.id, sequence: UInt64(seq), startSample: UInt64(seq * 3200), samples: Array(repeating: 1000, count: 3200)))
            }
        }
        let preview = try XCTUnwrap(buffer.next())
        XCTAssertFalse(preview.isFinal); XCTAssertEqual(preview.revision, 1); XCTAssertEqual(preview.samples.count, 16000)
        for seq in 5..<20 {
            _ = try buffer.accept(PCMFrame(streamID: 7, sequence: UInt64(seq), startSample: UInt64(seq * 3200), samples: Array(repeating: 1000, count: 3200)))
        }
        XCTAssertNil(buffer.next(), "Do not run another decode while a preview is active")
        try buffer.complete(preview.id)
        let final = try XCTUnwrap(buffer.next())
        XCTAssertTrue(final.isFinal); XCTAssertEqual(final.id, preview.id); XCTAssertEqual(final.revision, 2)
        XCTAssertEqual(final.samples.count, 64000)
        try buffer.complete(final.id)
        let mic = try XCTUnwrap(buffer.next())
        XCTAssertEqual(mic.stream.source, .microphone); XCTAssertFalse(mic.isFinal)
        try buffer.complete(mic.id)
        XCTAssertNil(buffer.next(), "Unchanged audio must not be repeatedly decoded")
    }
    func testLivePreviewRevisionsAndEndAtSameAudioPosition() throws {
        var buffer = try DualAudioBuffer(streams: [streams[0]], livePreview: true)
        var versions: [AudioSegment] = []
        for second in 0..<2 {
            for seq in (second * 5)..<(second * 5 + 5) {
                _ = try buffer.accept(PCMFrame(streamID: 7, sequence: UInt64(seq), startSample: UInt64(seq * 3200), samples: Array(repeating: 1000, count: 3200)))
            }
            let preview = try XCTUnwrap(buffer.next()); versions.append(preview); try buffer.complete(preview.id)
        }
        try buffer.end(streamID: 7, sequence: 9, end: 32000)
        let final = try XCTUnwrap(buffer.next()); versions.append(final); try buffer.complete(final.id)
        XCTAssertEqual(Set(versions.map(\.id)).count, 1)
        XCTAssertEqual(versions.map(\.revision), [1, 2, 3])
        XCTAssertEqual(versions.map(\.isFinal), [false, false, true])
        XCTAssertEqual(versions.map(\.end), [16000, 32000, 32000]); XCTAssertTrue(buffer.isFinished)
    }
    func testCaptionProgressRejectsReplayOverlapAndRevisionAfterFinal() throws {
        let id = UUID()
        func caption(_ revision: Int, end: UInt64 = 32000, final: Bool = false, segment: UUID? = nil, start: UInt64 = 0) -> MediaCaption {
            .init(streamID: 7, segmentID: segment ?? id, start: start, end: end, text: "fixture", revision: revision, isFinal: final)
        }
        var progress = MediaCaptionProgress()
        try progress.accept(caption(1), sentEnd: 64000)
        XCTAssertTrue(progress.awaitingFinal)
        XCTAssertThrowsError(try progress.accept(caption(1), sentEnd: 64000))
        XCTAssertThrowsError(try progress.accept(caption(2, end: 16000), sentEnd: 64000))
        XCTAssertThrowsError(try progress.accept(caption(2, segment: UUID()), sentEnd: 64000))
        XCTAssertThrowsError(try progress.accept(caption(2, end: 80000), sentEnd: 64000))
        try progress.accept(caption(2, final: true), sentEnd: 64000)
        XCTAssertFalse(progress.awaitingFinal)
        XCTAssertThrowsError(try progress.accept(caption(3), sentEnd: 64000))
        XCTAssertThrowsError(try progress.accept(caption(1, end: 64000, final: true, segment: UUID(), start: 16000), sentEnd: 64000))
        try progress.accept(caption(1, end: 64000, final: true, segment: UUID(), start: 32000), sentEnd: 64000)
        let encoded = try MediaMessage(sessionID: UUID(), body: .caption(caption(1))).encoded()
        let decoded = try MediaMessage.decode(encoded)
        if case .caption(let value) = decoded.body { XCTAssertFalse(value.isFinal); XCTAssertEqual(value.revision, 1) }
        else { XCTFail("Lost caption body") }
        let old = String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: "\"version\":4", with: "\"version\":3")
        XCTAssertThrowsError(try MediaMessage.decode(Data(old.utf8)), "v3 must not silently accept v4 token revisions")
    }

}
