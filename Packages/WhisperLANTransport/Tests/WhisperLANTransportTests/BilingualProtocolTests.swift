import XCTest
import WhisperLANCore
@testable import WhisperLANTransport

final class BilingualProtocolTests: XCTestCase {
    @MainActor private func until(file: StaticString = #filePath, line: UInt = #line, timeout: TimeInterval = 8,
                       _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for condition", file: file, line: line); throw TransportError.timeout
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testV5RoundTripsByStreamIdentityAndKeepsV4Shape() throws {
        let session = UUID()
        let streams = [MediaStream(source: .microphone, id: 18, asr: "zh", target: "en"),
                       MediaStream(source: .system, id: 17, asr: "en", target: "zh-Hans")]
        let start = MediaMessage(sessionID: session, body: .start(streams: streams), version: 5)
        let decodedStart = try MediaMessage.decode(start.encoded())
        XCTAssertEqual(decodedStart.version, 5)
        guard case .start(let echoed) = decodedStart.body else { return XCTFail("start missing") }
        XCTAssertEqual(echoed, streams, "Routing must follow source/id, not array order")

        let ready = MediaMessage(sessionID: session, body: .readyStreams(model: "base", capacity: 32000, streams: [
            ReadyStream(id: 18, source: .microphone, asr: "zh", target: "en", translation: "downloadable"),
            ReadyStream(id: 17, source: .system, asr: "en", target: "zh-Hans", translation: "ready")
        ]), version: 5)
        let decodedReady = try MediaMessage.decode(ready.encoded())
        guard case .readyStreams(let model, let capacity, let readyStreams) = decodedReady.body else { return XCTFail("ready missing") }
        XCTAssertEqual(model, "base"); XCTAssertEqual(capacity, 32000); XCTAssertEqual(readyStreams.count, 2)

        let origin = MediaMessage(sessionID: session, body: .origin(streamID: 18, offsetMicros: .init(350_000)), version: 5)
        let decodedOrigin = try MediaMessage.decode(origin.encoded())
        guard case .origin(let stream, let offset) = decodedOrigin.body else { return XCTFail("origin missing") }
        XCTAssertEqual(stream, 18); XCTAssertEqual(offset.value, 350_000)

        let caption = MediaMessage(sessionID: session, body: .caption(MediaCaption(
            streamID: 18, segmentID: UUID(), start: 1600, end: 5280, text: "不", voiceStartSample: 1680)), version: 5)
        let decodedCaption = try MediaMessage.decode(caption.encoded())
        guard case .caption(let value) = decodedCaption.body else { return XCTFail("caption missing") }
        XCTAssertEqual(value.voiceStartSample, 1680)

        // A literal v4 payload still decodes with the original keys.
        let legacy = """
        {"version":4,"type":"media","sessionID":"\(session.uuidString)","body":{"start":{"streams":[{"source":"system","id":17}]}}}
        """
        let legacyMessage = try MediaMessage.decode(Data(legacy.utf8))
        guard case .start(let legacyStreams) = legacyMessage.body else { return XCTFail("legacy start missing") }
        XCTAssertEqual(legacyStreams.map(\.id), [17]); XCTAssertNil(legacyStreams[0].asr)
    }

    func testV5RejectsMalformedStreamsAndMixedVersionShapes() throws {
        let session = UUID()
        let bad: [(String, MediaMessage)] = [
            ("missing system", MediaMessage(sessionID: session, body: .start(streams: [
                MediaStream(source: .microphone, id: 2, asr: "zh", target: "en")]), version: 5)),
            ("duplicate id", MediaMessage(sessionID: session, body: .start(streams: [
                MediaStream(source: .system, id: 1, asr: "en", target: "zh-Hans"),
                MediaStream(source: .microphone, id: 1, asr: "zh", target: "en")]), version: 5)),
            ("wrong microphone language", MediaMessage(sessionID: session, body: .start(streams: [
                MediaStream(source: .system, id: 1, asr: "en", target: "zh-Hans"),
                MediaStream(source: .microphone, id: 2, asr: "en", target: "zh-Hans")]), version: 5)),
            ("v4 shape at version 5", MediaMessage(sessionID: session, body: .ready(model: "base.en", language: "en", capacity: 32000), version: 5)),
            ("v5 ready at version 4", MediaMessage(sessionID: session, body: .readyStreams(model: "base", capacity: 32000, streams: [
                ReadyStream(id: 1, source: .system, asr: "en", target: "zh-Hans", translation: "ready")]), version: 4)),
            ("unknown translation state", MediaMessage(sessionID: session, body: .readyStreams(model: "base", capacity: 32000, streams: [
                ReadyStream(id: 1, source: .system, asr: "en", target: "zh-Hans", translation: "maybe")]), version: 5)),
            ("v5 caption without voiced sample", MediaMessage(sessionID: session, body: .caption(MediaCaption(
                streamID: 1, segmentID: UUID(), start: 0, end: 3200, text: "你好")), version: 5)),
            ("v4 caption with voiced sample", MediaMessage(sessionID: session, body: .caption(MediaCaption(
                streamID: 1, segmentID: UUID(), start: 0, end: 3200, text: "hello", voiceStartSample: 10)), version: 4))
        ]
        for (label, message) in bad {
            XCTAssertThrowsError(try message.encoded(), label)
        }
    }

    @MainActor
    func testV5LoopbackRoutesBothLanguagesAndRequiresOriginBeforeFrames() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.v5server." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.v5phone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.reserveModel = { "base" }; phone.releaseModel = {}
        phone.modelLanguages = { _ in ["en", "zh"] }
        phone.translationState = { _, _ in "downloadable" }
        phone.transcribeAudio = { context, samples in
            context.language == "en" ? "System speech" : "麦克风原话"
        }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Bilingual fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        XCTAssertTrue(hub.supportsBilingual)
        XCTAssertEqual(phone.negotiatedMediaVersions, [4, 5])
        XCTAssertEqual(phone.negotiatedFeatures, ["origin1", "commit1"])

        let media = try await hub.startMedia(microphone: true, bilingual: true)
        XCTAssertEqual(media.version, 5)
        XCTAssertEqual(Set(media.streams.map(\.source)), [.system, .microphone])
        let ready = try XCTUnwrap(media.readyStreams)
        XCTAssertEqual(ready.count, 2)
        XCTAssertEqual(ready.first { $0.source == .system }?.asr, "en")
        XCTAssertEqual(ready.first { $0.source == .microphone }?.asr, "zh")
        XCTAssertEqual(ready.first { $0.source == .system }?.target, "zh-Hans")
        XCTAssertEqual(ready.first { $0.source == .microphone }?.target, "en")

        // No PCM may move before the per-stream origin anchor.
        do {
            try await media.ingest(Array(repeating: 0.1, count: 1600), source: .system)
            XCTFail("Frame before origin must be rejected")
        } catch {}
        let now = MonotonicClock.nowMicroseconds()
        try await media.noteCaptureStart(source: .system, hostTimeUS: now)
        try await media.noteCaptureStart(source: .microphone, hostTimeUS: now + 350_000)
        XCTAssertNoThrow(try media.originMicros(source: .system))
        XCTAssertNotEqual(media.originMicros(source: .system), media.originMicros(source: .microphone))

        var captions: [AudioSource: MediaCaption] = [:]
        media.onCaption = { source, caption in captions[source] = caption }
        for _ in 0..<3 {
            try await media.ingest(Array(repeating: 0.1, count: 1600), source: .system)
            try await media.ingest(Array(repeating: -0.1, count: 1600), source: .microphone)
            try await Task.sleep(for: .milliseconds(150))
        }
        try await media.end(source: .system); try await media.end(source: .microphone)
        try await media.waitForFinish()
        XCTAssertEqual(captions[.system]?.text, "System speech")
        XCTAssertEqual(captions[.microphone]?.text, "麦克风原话")
        XCTAssertNotNil(captions[.system]?.voiceStartSample)
        XCTAssertNotNil(captions[.microphone]?.voiceStartSample)
        XCTAssertEqual(phone.captionFeed.timeline().map(\.original).sorted(), ["System speech", "麦克风原话"].sorted())
        XCTAssertEqual(Set(phone.captionFeed.timeline().map(\.source)), [.system, .microphone])
    }

    @MainActor
    func testBilingualStartRequiresV5NegotiationAndMultilingualModel() async throws {
        func makePair(configureHub: (LANHub) -> Void = { _ in },
                      _ configure: (LANClient) -> Void) async throws -> (LANHub, LANClient) {
            let serverStore = IdentityStore(service: "local.whisperlan.test.negserver." + UUID().uuidString)
            let phoneStore = IdentityStore(service: "local.whisperlan.test.negphone." + UUID().uuidString)
            let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
            phone.reserveModel = { "base" }; phone.releaseModel = {}
            phone.transcribeAudio = { _, _ in "fixture" }
            configureHub(hub); configure(phone)
            hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
            hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Negotiation fixture")
            try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
            return (hub, phone)
        }
        do {
            let (hub, phone) = try await makePair { $0.mediaVersionOffer = "4"; $0.reserveModel = { "base.en" } }
            defer { phone.disconnect(); hub.stop() }
            XCTAssertFalse(hub.supportsBilingual)
            do { _ = try await hub.startMedia(microphone: true, bilingual: true); XCTFail("v4-only phone accepted bilingual") }
            catch {}
            let english = try await hub.startMedia(microphone: false)
            XCTAssertEqual(english.version, 4)
            try await english.end(source: .system); try await english.waitForFinish()
        }
        do {
            let (hub, phone) = try await makePair { $0.modelLanguages = { _ in ["en"] } }
            defer { phone.disconnect(); hub.stop() }
            do { _ = try await hub.startMedia(microphone: true, bilingual: true); XCTFail("English-only model accepted Chinese") }
            catch {}
            XCTAssertTrue(phone.connected, "A model mismatch must not break the trusted connection")
        }
        do {
            let (hub, phone) = try await makePair(configureHub: { $0.versionOffer = [4] }) { $0.modelLanguages = { _ in ["en"] } }
            defer { phone.disconnect(); hub.stop() }
            XCTAssertEqual(phone.negotiatedMediaVersions, [4])
            do { _ = try await hub.startMedia(microphone: false); XCTFail("Old Mac accepted a multilingual-only model") }
            catch {}
            XCTAssertTrue(phone.connected)
        }
    }

    private func spans(for caption: MediaCaption) throws -> ([TranslationSpan], [String]) {
        let pieces = CaptionPunctuation.split(caption.text)
        let revision = caption.revision
        let text = caption.text
        var cursor = text.startIndex
        var spans: [TranslationSpan] = []
        for piece in pieces {
            guard let range = text.range(of: piece.text, range: cursor..<text.endIndex) else {
                throw TransportError.invalidMessage
            }
            let start = text.utf8.distance(from: text.startIndex, to: range.lowerBound)
            let end = start + piece.text.utf8.count
            spans.append(TranslationSpan(segmentID: caption.segmentID, segmentRevision: revision,
                pieceStart: start, pieceEnd: end, bubbleStart: start, bubbleEnd: end))
            cursor = range.upperBound
        }
        return (spans, pieces.map(\.text))
    }

    @MainActor
    func testBilingualTranslationWaitsForCommitAndBindsEverySpanOnce() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.commitserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.commitphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.reserveModel = { "base" }; phone.releaseModel = {}
        phone.modelLanguages = { _ in ["en", "zh"] }
        phone.transcribeAudio = { _, _ in "Hello world. Hello world." }
        var translateCalls = 0
        phone.translateText = { text, _, _ in translateCalls += 1; return "译文\(translateCalls)" }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Commit fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let media = try await hub.startMedia(microphone: false, bilingual: true)
        try await media.noteCaptureStart(source: .system, hostTimeUS: MonotonicClock.nowMicroseconds())
        try await media.ingest(Array(repeating: 0.1, count: 1600), source: .system)
        try await media.end(source: .system); try await media.waitForFinish()
        let caption = try XCTUnwrap(phone.captionFeed.captions.first)
        XCTAssertEqual(caption.value.text, "Hello world. Hello world.")
        let (translationSpans, pieces) = try spans(for: caption.value)
        XCTAssertEqual(translationSpans.count, 2)

        let request = BilingualTranslationRequest(text: caption.value.text, source: "en", target: "zh-Hans",
            audioSource: .system, captionID: caption.id, mediaSessionID: media.id, streamID: media.streams[0].id,
            bubbleRevision: caption.value.revision, policyEpoch: 1, spans: translationSpans,
            batchID: "batch-1", scope: .live)
        let receipt = try await hub.translateBilingual(request)
        XCTAssertEqual(receipt.translation.original, caption.value.text)
        XCTAssertTrue(phone.captionFeed.timeline().allSatisfy { $0.translations.isEmpty },
                      "A live result must stay off the phone until translate.commit")

        let firstConfirmation = await hub.confirmBilingual(receipt)
        XCTAssertTrue(firstConfirmation)
        let rows = phone.captionFeed.timeline()
        XCTAssertEqual(rows.map(\.original), pieces)
        XCTAssertEqual(rows.map { $0.translations.count }, [1, 1])
        XCTAssertEqual(translateCalls, 1, "Identical text may reuse the compute cache, but each slot binds once")

        // A duplicate confirmation only acknowledges the same committed batch.
        let duplicateConfirmation = await hub.confirmBilingual(receipt)
        XCTAssertTrue(duplicateConfirmation)
        XCTAssertEqual(phone.captionFeed.timeline().map { $0.translations.count }, [1, 1])

        let discarded = BilingualTranslationRequest(text: caption.value.text, source: "en", target: "zh-Hans",
            audioSource: .system, captionID: caption.id, mediaSessionID: media.id, streamID: media.streams[0].id,
            bubbleRevision: caption.value.revision, policyEpoch: 2, spans: translationSpans,
            batchID: "batch-2", scope: .live)
        let discardReceipt = try await hub.translateBilingual(discarded)
        await hub.discardBilingual(discardReceipt)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(phone.captionFeed.timeline().map { $0.translations.count }, [1, 1])

        let history = BilingualTranslationRequest(text: "Hello world.", source: "en", target: "zh-Hans",
            audioSource: .system, captionID: caption.id, mediaSessionID: nil, streamID: 0,
            bubbleRevision: 1, policyEpoch: 3, spans: [], batchID: "history-1", scope: .history)
        let historyResult = try await hub.translateBilingual(history)
        XCTAssertEqual(historyResult.translation.original, "Hello world.")
        XCTAssertEqual(phone.captionFeed.timeline().map { $0.translations.count }, [1, 1],
                       "History repair never writes the phone timeline")
    }

    @MainActor
    func testBilingualTranslationRejectsStaleRevisionAtCommit() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.staleserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.stalephone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.reserveModel = { "base" }; phone.releaseModel = {}
        phone.modelLanguages = { _ in ["en", "zh"] }
        phone.transcribeAudio = { _, _ in "Draft words" }
        phone.translateText = { _, _, _ in "草稿译文" }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Stale fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let media = try await hub.startMedia(microphone: false, bilingual: true)
        try await media.noteCaptureStart(source: .system, hostTimeUS: MonotonicClock.nowMicroseconds())
        let segment = UUID()
        phone.captionFeed.record(.init(streamID: media.streams[0].id, segmentID: segment, start: 0, end: 1600,
            text: "Draft words", revision: 1, isFinal: false), source: .system)
        let draft = try XCTUnwrap(phone.captionFeed.captions.first)
        let (translationSpans, _) = try spans(for: draft.value)
        let request = BilingualTranslationRequest(text: draft.value.text, source: "en", target: "zh-Hans",
            audioSource: .system, captionID: draft.id, mediaSessionID: media.id, streamID: media.streams[0].id,
            bubbleRevision: 1, policyEpoch: 1, spans: translationSpans, batchID: "stale-1", scope: .live)
        let receipt = try await hub.translateBilingual(request)
        // The revised text arrived before the confirmation: the old batch must not bind.
        phone.captionFeed.record(.init(streamID: media.streams[0].id, segmentID: segment, start: 0, end: 1600,
            text: "Final words", revision: 2, isFinal: false), source: .system)
        let staleConfirmation = await hub.confirmBilingual(receipt)
        XCTAssertFalse(staleConfirmation)
        XCTAssertTrue(phone.captionFeed.timeline().allSatisfy { $0.translations.isEmpty })
        XCTAssertEqual(phone.captionFeed.timeline().map(\.original), ["Final words"])
    }

    @MainActor
    func testSystemOnlyBilingualCreatesNoMicrophoneStreamOrCaption() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.sysonlyserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.sysonlyphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.reserveModel = { "base" }; phone.releaseModel = {}
        phone.modelLanguages = { _ in ["en", "zh"] }
        var contexts: [RecognitionContext] = []
        phone.transcribeAudio = { context, _ in contexts.append(context); return "System only." }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "System only")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let media = try await hub.startMedia(microphone: false, bilingual: true)
        XCTAssertEqual(media.streams.map(\.source), [.system])
        XCTAssertEqual(media.readyStreams?.count, 1)
        try await media.noteCaptureStart(source: .system, hostTimeUS: MonotonicClock.nowMicroseconds())
        try await media.ingest(Array(repeating: 0.1, count: 1600), source: .system)
        try await media.end(source: .system); try await media.waitForFinish()
        XCTAssertEqual(contexts.map(\.source), [.system])
        XCTAssertTrue(phone.captionFeed.captions.allSatisfy { $0.source == .system })
        XCTAssertNil(phone.captionFeed.latest(.microphone))
    }

    @MainActor
    func testOversizedTranslatedValueIsRejectedBeforePhoneDisplay() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.largeserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.largephone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.reserveModel = { "base" }; phone.releaseModel = {}
        phone.modelLanguages = { _ in ["en", "zh"] }
        phone.transcribeAudio = { _, _ in "A sentence." }
        phone.translateText = { _, _, _ in String(repeating: "x", count: 4097) }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Large fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let media = try await hub.startMedia(microphone: false, bilingual: true)
        try await media.noteCaptureStart(source: .system, hostTimeUS: MonotonicClock.nowMicroseconds())
        try await media.ingest(Array(repeating: 0.1, count: 1600), source: .system)
        try await media.end(source: .system); try await media.waitForFinish()
        let caption = try XCTUnwrap(phone.captionFeed.captions.first)
        let (translationSpans, _) = try spans(for: caption.value)
        let request = BilingualTranslationRequest(text: caption.value.text, source: "en", target: "zh-Hans",
            audioSource: .system, captionID: caption.id, mediaSessionID: media.id, streamID: media.streams[0].id,
            bubbleRevision: caption.value.revision, policyEpoch: 1, spans: translationSpans,
            batchID: "large-1", scope: .live)
        do {
            _ = try await hub.translateBilingual(request)
            XCTFail("A 4,097-byte value must not be accepted")
        } catch let error as BilingualTranslationError {
            XCTAssertEqual(error, .rejected("too_large"))
        }
        XCTAssertTrue(phone.captionFeed.timeline().allSatisfy { $0.translations.isEmpty })
    }

    @MainActor
    func testPendingBatchDoesNotBindAfterANewMediaSession() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.switchserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.switchphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.reserveModel = { "base" }; phone.releaseModel = {}
        phone.modelLanguages = { _ in ["en", "zh"] }
        phone.transcribeAudio = { _, _ in "First session words." }
        phone.translateText = { _, _, _ in "第一段译文" }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Switch fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let first = try await hub.startMedia(microphone: false, bilingual: true)
        try await first.noteCaptureStart(source: .system, hostTimeUS: MonotonicClock.nowMicroseconds())
        try await first.ingest(Array(repeating: 0.1, count: 1600), source: .system)
        try await first.end(source: .system); try await first.waitForFinish()
        let caption = try XCTUnwrap(phone.captionFeed.captions.first)
        let (translationSpans, _) = try spans(for: caption.value)
        let receipt = try await hub.translateBilingual(BilingualTranslationRequest(text: caption.value.text,
            source: "en", target: "zh-Hans", audioSource: .system, captionID: caption.id,
            mediaSessionID: first.id, streamID: first.streams[0].id, bubbleRevision: caption.value.revision,
            policyEpoch: 1, spans: translationSpans, batchID: "switch-1", scope: .live))
        phone.transcribeAudio = { _, _ in "Second session words." }
        let second = try await hub.startMedia(microphone: false, bilingual: true)
        XCTAssertNotEqual(first.id, second.id)
        let confirmed = await hub.confirmBilingual(receipt)
        XCTAssertFalse(confirmed, "A result from a retired media session must not be acknowledged")
        XCTAssertTrue(phone.captionFeed.timeline().allSatisfy { $0.translations.isEmpty })
    }

    @MainActor
    func testTailFrameAndInterleavedAcksAreReceived() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.tailserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.tailphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.reserveModel = { "base" }; phone.releaseModel = {}
        phone.modelLanguages = { _ in ["en", "zh"] }
        phone.transcribeAudio = { context, _ in context.source == .system ? "System tail" : "Mic tail" }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Tail fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let media = try await hub.startMedia(microphone: true, bilingual: true)
        let now = MonotonicClock.nowMicroseconds()
        try await media.noteCaptureStart(source: .system, hostTimeUS: now)
        try await media.noteCaptureStart(source: .microphone, hostTimeUS: now)
        var captions: [AudioSource: MediaCaption] = [:]
        media.onCaption = { source, caption in captions[source] = caption }
        try await media.ingest(Array(repeating: 0.1, count: 1600), source: .system)
        try await media.ingest(Array(repeating: -0.1, count: 1600), source: .microphone)
        try await media.ingest(Array(repeating: 0.1, count: 480), source: .system)
        try await media.ingest(Array(repeating: -0.1, count: 480), source: .microphone)
        try await media.end(source: .system); try await media.end(source: .microphone)
        try await media.waitForFinish()
        XCTAssertEqual(captions[.system]?.end.value, 2080)
        XCTAssertEqual(captions[.microphone]?.end.value, 2080)
    }
}
