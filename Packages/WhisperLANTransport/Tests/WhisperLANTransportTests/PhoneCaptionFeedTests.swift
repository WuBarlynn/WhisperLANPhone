import XCTest
import Combine
import WhisperLANCore
@testable import WhisperLANTransport

final class PhoneCaptionFeedTests: XCTestCase {
    @MainActor func testCorrectionDoesNotResurrectMatchedMacTranslationAsStandalone() {
        let feed = PhoneCaptionFeed(), asr = UUID(), mac = UUID()
        feed.record(.init(streamID: 1, segmentID: asr, start: 0, end: 100, text: "Possible wrong words", isFinal: false), source: .system)
        let translation = PhoneTranslation(original: "Possible wrong words", translated: "错误草稿", source: "en", target: "zh-Hans")
        feed.record(translation, generation: feed.generation, audioSource: .system, captionID: mac)
        XCTAssertEqual(feed.timeline().count, 1)
        feed.record(.init(streamID: 1, segmentID: asr, start: 0, end: 100, text: "Correct words.", revision: 2), source: .system)
        XCTAssertEqual(feed.timeline().map(\.original), ["Correct words."])
        XCTAssertTrue(feed.timeline()[0].translations.isEmpty)
        feed.record(translation, generation: feed.generation, audioSource: .system, captionID: mac)
        XCTAssertEqual(feed.timeline().map(\.original), ["Correct words."])
        XCTAssertTrue(feed.timeline()[0].translations.isEmpty)
    }

    @MainActor func testFullTranslationReplacesOverlappingPartialFromDifferentMacIDs() {
        let feed = PhoneCaptionFeed(), id = UUID()
        feed.record(.init(streamID: 1, segmentID: id, start: 0, end: 100, text: "We can finish this sentence."), source: .system)
        feed.record(.init(original: "We can", translated: "我们可以", source: "en", target: "zh-Hans"), generation: feed.generation, audioSource: .system, captionID: UUID())
        feed.record(.init(original: "We can finish this sentence.", translated: "我们可以说完这句话。", source: "en", target: "zh-Hans"), generation: feed.generation, audioSource: .system, captionID: UUID())
        // A late incomplete snapshot must not add a second translation or win.
        feed.record(.init(original: "We can finish", translated: "我们可以完成", source: "en", target: "zh-Hans"), generation: feed.generation, audioSource: .system, captionID: UUID())
        XCTAssertEqual(feed.timeline().count, 1)
        XCTAssertEqual(feed.timeline()[0].translations.map(\.translated), ["我们可以说完这句话。"])
    }
    @MainActor func testUnpunctuatedAudioChunksMergeAndPunctuationSplitsStableBubbles() {
        let feed = PhoneCaptionFeed(), first = UUID(), second = UUID()
        feed.record(.init(streamID: 1, segmentID: first, start: 0, end: 100, text: "We can"), source: .system)
        feed.record(.init(streamID: 1, segmentID: second, start: 100, end: 200, text: "continue, then finish.", isFinal: false), source: .system)
        XCTAssertEqual(feed.timeline().map(\.original), ["We can continue,", "then finish."])
        XCTAssertEqual(feed.timeline().first?.id, first)
        let ids = feed.timeline().map(\.id)
        feed.record(.init(streamID: 1, segmentID: second, start: 100, end: 200, text: "continue, then finish.", revision: 2), source: .system)
        XCTAssertEqual(feed.timeline().map(\.id), ids)
        let request = UUID()
        feed.record([.init(original: "We can continue,", translated: "我们可以继续，", source: "en", target: "zh-Hans"),
                     .init(original: "then finish.", translated: "然后结束。", source: "en", target: "zh-Hans")], generation: feed.generation, audioSource: .system, captionID: request)
        XCTAssertEqual(feed.timeline().map { $0.translations.first?.translated }, ["我们可以继续，", "然后结束。"])
        feed.record([.init(original: "We can continue,", translated: "我们能继续，", source: "en", target: "zh-Hans"),
                     .init(original: "then finish.", translated: "随后结束。", source: "en", target: "zh-Hans")], generation: feed.generation, audioSource: .system, captionID: request)
        XCTAssertEqual(feed.translations.count, 2)
        XCTAssertTrue(feed.timeline().allSatisfy { $0.translations.count == 1 })
    }
    @MainActor func testDisjointTranslationFragmentsAreOneOrderedResult() {
        let feed = PhoneCaptionFeed()
        feed.record(.init(streamID: 1, segmentID: UUID(), start: 0, end: 100, text: "One complete sentence."), source: .system)
        feed.record(.init(original: "sentence.", translated: "句子。", source: "en", target: "zh-Hans"), generation: feed.generation, audioSource: .system, captionID: UUID())
        feed.record(.init(original: "One complete", translated: "一个完整的", source: "en", target: "zh-Hans"), generation: feed.generation, audioSource: .system, captionID: UUID())
        XCTAssertEqual(feed.timeline()[0].translations.map(\.translated), ["一个完整的句子。"])
    }

    @MainActor func testRepeatedRevisionsPublishOnlyVisibleChanges() {
        let feed = PhoneCaptionFeed(), id = UUID()
        var publications = 0
        let subscription = feed.$timelineRows.dropFirst().sink { _ in publications += 1 }
        for revision in 1...1000 {
            feed.record(.init(streamID: 1, segmentID: id, start: 0, end: UInt64(revision), text: "Stable words", revision: revision, isFinal: false), source: .system)
            XCTAssertEqual(feed.timeline().count, 1)
        }
        XCTAssertEqual(publications, 1, "Metadata-only decoder updates must not invalidate or scroll the UI")
        feed.record(.init(streamID: 1, segmentID: id, start: 0, end: 2000, text: "Final words", revision: 1001), source: .system)
        XCTAssertEqual(publications, 2)
        XCTAssertEqual(feed.timeline().first?.original, "Final words")
        feed.reset()
        XCTAssertTrue(feed.timeline().isEmpty)
        XCTAssertEqual(publications, 3)
        withExtendedLifetime(subscription) {}
    }

    @MainActor func testEmptyFinalRemovesBubbleAndItsTranslationButRetainsTombstone() {
        let feed = PhoneCaptionFeed(), id = UUID()
        feed.record(.init(streamID: 1, segmentID: id, start: 0, end: 100, text: "Possible speech", isFinal: false), source: .system)
        feed.record(.init(original: "Possible speech", translated: "可能的语音", source: "en", target: "zh-Hans"), generation: feed.generation, audioSource: .system, captionID: id)
        XCTAssertEqual(feed.timeline().count, 1)
        feed.record(.init(streamID: 1, segmentID: id, start: 0, end: 100, text: "  \n", revision: 2), source: .system)
        XCTAssertTrue(feed.timeline().isEmpty)
        XCTAssertEqual(feed.captions.count, 1, "Keep revision state to reject late drafts")
        feed.record(.init(streamID: 1, segmentID: id, start: 0, end: 100, text: "Late draft", revision: 3, isFinal: false), source: .system)
        XCTAssertTrue(feed.timeline().isEmpty)
    }

    @MainActor func testDraftReplacementFinalAndDualSourceIsolation() {
        let feed = PhoneCaptionFeed(), id = UUID(), mic = UUID()
        func value(_ text: String, _ revision: Int, _ final: Bool = false) -> MediaCaption {
            .init(streamID: 1, segmentID: id, start: 0, end: 16000, text: text, revision: revision, isFinal: final)
        }
        feed.record(value("First", 1), source: .system)
        feed.record(.init(streamID: 2, segmentID: mic, start: 0, end: 100, text: "Microphone"), source: .microphone)
        feed.record(value("Corrected", 2), source: .system)
        feed.record(value("Old draft", 1), source: .system)
        XCTAssertEqual(feed.captions.count, 2)
        XCTAssertEqual(feed.latest(.system)?.value.text, "Corrected")
        XCTAssertEqual(feed.latest(.microphone)?.value.text, "Microphone")
        feed.record(value("Final", 3, true), source: .system)
        feed.record(value("Late draft", 4), source: .system)
        XCTAssertEqual(feed.latest(.system)?.value.text, "Final")
        let retracted = PhoneCaptionFeed()
        retracted.record(value("Possible speech", 1), source: .system)
        retracted.record(value("", 2, true), source: .system)
        retracted.record(value("Late tokens", 3), source: .system)
        XCTAssertEqual(retracted.latest(.system)?.value.text, "", "An empty final must retract the draft")
        XCTAssertEqual(retracted.latest(.system)?.value.isFinal, true)
    }
    @MainActor func testExactTranslationPairsBoundsAndGenerationIsolation() {
        let feed = PhoneCaptionFeed(), generation = feed.generation
        for index in 0..<100 {
            feed.record(.init(streamID: 1, segmentID: UUID(), start: UInt64(index), end: UInt64(index + 1), text: "Long segment \(index)"), source: .system)
            feed.record(.init(original: "Split bubble \(index)", translated: "译文 \(index)", source: "en", target: "zh-Hans"), generation: generation)
        }
        XCTAssertEqual(feed.captions.count, 40); XCTAssertEqual(feed.translations.count, 24)
        XCTAssertEqual(feed.translations.last?.value.original, "Split bubble 99")
        feed.record(.init(original: "Split bubble 99", translated: "修订译文", source: "en", target: "zh-Hans"), generation: generation)
        XCTAssertEqual(feed.translations.count, 24)
        XCTAssertEqual(feed.translations.last?.value.translated, "修订译文")
        feed.reset()
        feed.record(.init(original: "Old session", translated: "迟到结果", source: "en", target: "zh-Hans"), generation: generation)
        XCTAssertTrue(feed.captions.isEmpty); XCTAssertTrue(feed.translations.isEmpty)
        feed.record(.init(original: "New session", translated: "新结果", source: "en", target: "zh-Hans"), generation: feed.generation)
        XCTAssertEqual(feed.translations.count, 1)
    }
    @MainActor func testConversationKeepsOrderAndRoutesIdenticalTextsBySource() {
        let feed = PhoneCaptionFeed(), system = UUID(), mic = UUID(), later = UUID()
        feed.record(.init(streamID: 1, segmentID: system, start: 0, end: 100, text: "Same words.", isFinal: false), source: .system)
        feed.record(.init(streamID: 2, segmentID: mic, start: 0, end: 100, text: "Same words."), source: .microphone)
        feed.record(.init(streamID: 1, segmentID: later, start: 100, end: 200, text: "Next turn."), source: .system)
        feed.record(.init(streamID: 1, segmentID: system, start: 0, end: 100, text: "Same words.", revision: 2), source: .system)
        feed.record(.init(original: "Same words.", translated: "系统译文", source: "en", target: "zh-Hans"), generation: feed.generation, audioSource: .system, captionID: system)
        feed.record(.init(original: "Same words.", translated: "麦克风译文", source: "en", target: "zh-Hans"), generation: feed.generation, audioSource: .microphone, captionID: mic)
        XCTAssertEqual(feed.conversation(for: .system).map(\.id), [system, later])
        XCTAssertEqual(feed.conversation(for: .system).first?.translations.first?.translated, "系统译文")
        XCTAssertEqual(feed.conversation(for: .microphone).first?.translations.first?.translated, "麦克风译文")
        XCTAssertEqual(feed.translations.count, 2)
    }
    @MainActor func testSplitTranslationAndAmbiguousLegacyReplyNeverCrossColumns() {
        let feed = PhoneCaptionFeed(), system = UUID()
        feed.record(.init(streamID: 1, segmentID: system, start: 0, end: 100, text: "First sentence. Second sentence."), source: .system)
        feed.record(.init(original: "Second sentence.", translated: "第二句", source: "en", target: "zh-Hans"), generation: feed.generation, audioSource: .system, captionID: UUID())
        XCTAssertEqual(feed.conversation(for: .system).count, 2)
        XCTAssertEqual(feed.conversation(for: .system)[1].translations[0].translated, "第二句")
        feed.record(.init(streamID: 2, segmentID: UUID(), start: 0, end: 100, text: "Second sentence."), source: .microphone)
        feed.record(.init(original: "Second sentence.", translated: "无来源的旧版结果", source: "en", target: "zh-Hans"), generation: feed.generation)
        XCTAssertTrue(feed.conversation(for: .microphone)[0].translations.isEmpty)
        XCTAssertEqual(feed.conversation(for: .system)[1].translations.count, 1)
        // Explicitly attributed merged/split text remains visible even if no ASR segment matches.
        feed.record(.init(original: "Merged microphone bubble", translated: "麦克风合并句", source: "en", target: "zh-Hans"), generation: feed.generation, audioSource: .microphone, captionID: UUID())
        XCTAssertEqual(feed.conversation(for: .microphone).last?.translations.first?.translated, "麦克风合并句")
    }

    @MainActor func testTimelineSortsAudioStartAcrossSourcesAndKeepsRevisionPosition() {
        let feed = PhoneCaptionFeed(), early = UUID(), late = UUID()
        // A later microphone segment finishes first; completion order is not speech order.
        feed.record(.init(streamID: 2, segmentID: late, start: 32000, end: 48000, text: "Later reply."), source: .microphone)
        feed.record(.init(streamID: 1, segmentID: early, start: 0, end: 16000, text: "Early draft.", isFinal: false), source: .system)
        XCTAssertEqual(feed.timeline().map(\.id), [early, late])
        XCTAssertEqual(feed.timeline().map(\.source), [.system, .microphone])
        feed.record(.init(streamID: 1, segmentID: early, start: 0, end: 16000, text: "Early corrected.", revision: 2), source: .system)
        feed.record(.init(original: "Early corrected.", translated: "较早的原文", source: "en", target: "zh-Hans"), generation: feed.generation, audioSource: .system, captionID: early)
        XCTAssertEqual(feed.timeline().map(\.id), [early, late])
        XCTAssertEqual(feed.timeline().first?.translations.first?.translated, "较早的原文")
        XCTAssertEqual(feed.timeline().map(\.startSample), [0, 32000])
        // Equal audio times remain in a deterministic first-seen order.
        let concurrent = UUID()
        feed.record(.init(streamID: 1, segmentID: concurrent, start: 32000, end: 48000, text: "Concurrent sentence."), source: .system)
        XCTAssertEqual(feed.timeline().map(\.id), [early, late, concurrent])
    }

}
