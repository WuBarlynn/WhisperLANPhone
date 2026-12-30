import XCTest
import WhisperLANCore
@testable import WhisperLANTransport

final class LoopbackTests: XCTestCase {
    @MainActor func testPunctuationTranslationReusesClausesAndEchoesMacOriginal() async throws {
        let server = IdentityStore(service: "local.whisperlan.test.clause.server." + UUID().uuidString)
        let store = IdentityStore(service: "local.whisperlan.test.clause.phone." + UUID().uuidString)
        defer { server.removeTestIdentity(); store.removeTestIdentity() }
        let hub = LANHub(store: server), phone = LANClient(store: store)
        defer { phone.disconnect(); hub.stop() }
        var calls: [String] = []
        phone.translateText = { original, _, _ in
            calls.append(original)
            return original == "Hello, world." ? "你好，世界。" : "再见。"
        }
        phone.reserveModel = { "base.en" }; phone.releaseModel = {}
        phone.transcribeAudio = { _, _ in "Hello, world. Goodbye." }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Clause fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let media = try await hub.startMedia(microphone: false)
        try await media.ingest(Array(repeating: 0.1, count: 1600), source: .system)
        try await media.end(source: .system); try await media.waitForFinish()
        _ = try await hub.translate(text: "Hello, world.", source: "en", target: "zh-Hans", audioSource: .system, captionID: UUID())
        let result = try await hub.translate(text: "Hello, world. Goodbye.", source: "en", target: "zh-Hans", audioSource: .system, captionID: UUID())
        XCTAssertEqual(result.original, "Hello, world. Goodbye.")
        XCTAssertEqual(result.translated, "你好，世界。再见。")
        XCTAssertEqual(calls, ["Hello, world.", "Goodbye."], "Finished sentences are reused; commas stay inside one sentence")
        XCTAssertEqual(phone.captionFeed.timeline().map(\.original), ["Hello, world.", "Goodbye."])
        XCTAssertEqual(phone.captionFeed.timeline().map { $0.translations.count }, [1, 1])
        phone.disconnect(); try await until { hub.connectedName == nil }
        phone.connect(try XCTUnwrap(phone.peers.first)); try await until { phone.connected }
        _ = try await hub.translate(text: "Hello, world.", source: "en", target: "zh-Hans", audioSource: .system)
        XCTAssertEqual(calls, ["Hello, world.", "Goodbye.", "Hello, world."], "Session changes clear the clause cache")
    }
    @MainActor func testReplacedPairingCodeCannotPersistTrust() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.qrserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.qrphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); let oldCode = hub.pairingText
        hub.beginPairing(); let currentCode = hub.pairingText
        XCTAssertNotEqual(oldCode, currentCode)
        phone.pair(using: oldCode, name: "Old QR fixture")
        try await until { !phone.connecting }
        XCTAssertFalse(phone.connected); XCTAssertNil(hub.pendingName)
        XCTAssertTrue(try phoneStore.peers().isEmpty); XCTAssertTrue(try serverStore.peers().isEmpty)
        phone.pair(using: currentCode, name: "Current QR fixture")
        try await until { hub.pendingName != nil }
        XCTAssertFalse(phone.connected); XCTAssertTrue(try phoneStore.peers().isEmpty)
        await hub.approve(); try await until { phone.connected }
        XCTAssertEqual(try phoneStore.peers().count, 1); XCTAssertEqual(try serverStore.peers().count, 1)
        XCTAssertTrue(hub.pairingText.isEmpty)
    }
    @MainActor func testPinnedPairingAuthenticationPCMReconnectAndRevocation() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.server." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.phone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let first = try serverStore.loadOrCreate()
        let second = try serverStore.loadOrCreate()
        XCTAssertEqual(first.deviceId, second.deviceId); XCTAssertEqual(first.pin, second.pin)
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { print("Loopback final state: hub=\(hub.status), phone=\(phone.status), frames=\(phone.probeFrames)"); phone.disconnect(); hub.stop() }
        hub.start(host: "127.0.0.1", port: 0)
        try await until { hub.running }
        hub.beginPairing(); XCTAssertFalse(hub.pairingText.isEmpty)
        phone.pair(using: hub.pairingText, name: "Loopback Phone")
        try await until { hub.pendingName != nil }
        XCTAssertFalse(phone.connected); XCTAssertNil(hub.connectedName)
        await hub.approve()
        try await until { phone.connected }
        XCTAssertEqual(hub.peers.count, 1); XCTAssertEqual(phone.peers.count, 1)
        hub.startProbe()
        try await until { phone.probeSamples == 80000 && !hub.probing }
        XCTAssertEqual(phone.probeFrames, 50); XCTAssertEqual(hub.probeFrames, 50)
        phone.disconnect(); try await until { hub.connectedName == nil }
        phone.connect(try XCTUnwrap(phone.peers.first))
        try await until { phone.connected }
        hub.revoke(try XCTUnwrap(hub.peers.first).id)
        try await until { !phone.connected }
        XCTAssertTrue(hub.peers.isEmpty)
        phone.connect(try XCTUnwrap(phone.peers.first))
        try await until { !phone.connecting }
        XCTAssertFalse(phone.connected)
    }
    @MainActor func testEndpointChangeAuthenticatesBeforeSavingAndRetainsOldAddressOnFailure() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.moveserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.movephone." + UUID().uuidString)
        let impostorStore = IdentityStore(service: "local.whisperlan.test.impostor." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity(); impostorStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore), impostor = LANHub(store: impostorStore)
        defer { phone.disconnect(); hub.stop(); impostor.stop() }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Address fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let saved = try XCTUnwrap(phone.peers.first)
        phone.disconnect(); try await until { hub.connectedName == nil }
        // An unrelated server at the new address must fail the original certificate pin.
        impostor.start(host: "127.0.0.1", port: 0); try await until { impostor.running }
        impostor.beginPairing()
        let wrong = try PairingOffer.parse(impostor.pairingText)
        phone.connect(saved, endpoint: try PeerEndpoint(host: wrong.host, port: wrong.port))
        try await until { !phone.connecting }
        XCTAssertFalse(phone.connected)
        XCTAssertEqual(try phoneStore.peers().first?.port, saved.port)
        // Keep the original listener's port reserved while the same identity moves to a new port.
        let moved = LANHub(store: serverStore)
        defer { moved.stop() }
        moved.start(host: "127.0.0.1", port: 0); try await until { moved.running }
        moved.beginPairing()
        let destination = try PairingOffer.parse(moved.pairingText)
        XCTAssertNotEqual(destination.port, saved.port)
        phone.connect(saved, endpoint: try PeerEndpoint(host: destination.host, port: destination.port))
        XCTAssertEqual(try phoneStore.peers().first?.port, saved.port, "Must not persist before authentication")
        try await until { phone.connected }
        let updated = try XCTUnwrap(phone.peers.first)
        XCTAssertEqual(updated.port, destination.port); XCTAssertEqual(updated.key, saved.key)
        XCTAssertEqual(updated.remotePin, saved.remotePin); XCTAssertEqual(updated.id, saved.id)
        phone.disconnect(); try await until { moved.connectedName == nil }
        // Normal reconnect reads the current stored address, even with a stale UI snapshot.
        phone.connect(saved); try await until { phone.connected }
        XCTAssertNotNil(moved.connectedName); XCTAssertNil(hub.connectedName)
        phone.disconnect(); try await until { moved.connectedName == nil }
        // A valid certificate alone is insufficient when the server has revoked the pair.
        hub.revoke(try XCTUnwrap(hub.peers.first).id)
        phone.connect(updated, endpoint: try PeerEndpoint(host: saved.host, port: saved.port))
        try await until { !phone.connecting }
        XCTAssertFalse(phone.connected); XCTAssertEqual(try phoneStore.peers().first?.port, destination.port)
        phone.revoke(updated.id)
        phone.connect(saved)
        XCTAssertFalse(phone.connecting); XCTAssertFalse(phone.connected); XCTAssertTrue(try phoneStore.peers().isEmpty)
    }
    @MainActor func testDualSourceMediaFinalsAndModelReservation() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.mediaserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.mediaphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        var busy = false, inFlight = 0, maxFlight = 0
        phone.reserveModel = { guard !busy else { throw TransportError.busy }; busy = true; return "base.en" }
        phone.releaseModel = { busy = false }
        phone.transcribeAudio = { _, samples in
            inFlight += 1; maxFlight = max(maxFlight, inFlight)
            defer { inFlight -= 1 }
            try await Task.sleep(for: .milliseconds(40))
            return samples.first! > 0 ? "System speech" : "Microphone speech"
        }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Media Phone")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let media = try await hub.startMedia(microphone: true)
        var captions: [AudioSource: String] = [:]
        media.onCaption = { source, caption in captions[source] = caption.text }
        for _ in 0..<8 {
            try await media.ingest(Array(repeating: 0.1, count: 16000), source: .system)
            try await media.ingest(Array(repeating: -0.2, count: 16000), source: .microphone)
            // ACK is now event-driven; explicitly pace this accelerated fixture under 64 messages/s.
            try await Task.sleep(for: .milliseconds(200))
        }
        try await media.end(source: .system); try await media.end(source: .microphone)
        try await media.waitForFinish(); try await until { !busy }
        XCTAssertEqual(captions[.system], "System speech"); XCTAssertEqual(captions[.microphone], "Microphone speech")
        XCTAssertEqual(maxFlight, 1)
        // Delayed packets cannot advance another session or another source's ACK.
        XCTAssertThrowsError(try media.receive(MediaMessage(sessionID: UUID(), body: .ack(streamID: media.streams[0].id, end: .init(128000)))))
        phone.reserveModel = { throw TransportError.busy }
        do { _ = try await hub.startMedia(microphone: false); XCTFail("Busy phone accepted a media session") }
        catch { XCTAssertTrue(phone.connected, "Model readiness failure should not discard the trusted connection") }
        phone.reserveModel = { guard !busy else { throw TransportError.busy }; busy = true; return "base.en" }
        let single = try await hub.startMedia(microphone: false)
        XCTAssertEqual(single.streams.count, 1)
        XCTAssertThrowsError(try single.receive(MediaMessage(sessionID: single.id, body: .ack(streamID: single.streams[0].id, end: .init(1)))))
        XCTAssertThrowsError(try single.receive(MediaMessage(sessionID: single.id, body: .ack(streamID: UInt32.max, end: .init(1)))))
        try await single.ingest(Array(repeating: 0.1, count: 1600), source: .system)
        try await single.end(source: .system); try await single.waitForFinish()
        try await until { !busy }
        // Simulate Core ML returning after cancellation: no stale caption may escape.
        var decoding = false, lateCaption = false
        phone.transcribeAudio = { _, _ in
            decoding = true
            try? await Task.sleep(for: .milliseconds(500))
            return "Cancelled result"
        }
        let cancelled = try await hub.startMedia(microphone: false)
        cancelled.onCaption = { _, _ in lateCaption = true }
        try await cancelled.ingest(Array(repeating: 0.1, count: 1600), source: .system)
        try await cancelled.end(source: .system); try await until { decoding }
        phone.disconnect(); try await until { !busy && hub.connectedName == nil }
        XCTAssertFalse(lateCaption)
        XCTAssertNotNil(cancelled.failure)
    }
    @MainActor func testSegmentationSnapshotEarlyFinalAndLocalStatistics() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.segmentserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.segmentphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.reserveModel = { "base.en" }; phone.releaseModel = {}
        phone.transcribeAudio = { _, _ in
            try await Task.sleep(for: .milliseconds(40))
            return "Segment fixture"
        }
        phone.segmentation = .seconds4
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Segment fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let first = try await hub.startMedia(microphone: false)
        phone.segmentation = .seconds8
        var captions: [MediaCaption] = []
        first.onCaption = { _, caption in captions.append(caption) }
        for _ in 0..<4 {
            try await first.ingest(Array(repeating: 0.1, count: 16000), source: .system)
            try await Task.sleep(for: .milliseconds(100))
        }
        // A four-second final arrives before end even if the next-session setting changed.
        try await until { captions.count == 1 && phone.mediaStatistics?.completedSegments == 1 }
        XCTAssertFalse(first.finished); XCTAssertEqual(captions.first?.end.value, 64000)
        let stats = try XCTUnwrap(phone.mediaStatistics)
        XCTAssertEqual(stats.segmentation, .seconds4); XCTAssertEqual(stats.lastAudioSeconds, 4)
        XCTAssertEqual(stats.lastSource, .system); XCTAssertNil(stats.decodingSource)
        XCTAssertEqual(stats.systemWaitingSamples, 0); XCTAssertEqual(stats.microphoneWaitingSamples, 0)
        XCTAssertGreaterThan(try XCTUnwrap(stats.lastDecodeSeconds), 0)
        XCTAssertEqual(try XCTUnwrap(stats.lastRTF), try XCTUnwrap(stats.lastDecodeSeconds) / 4, accuracy: 0.000001)
        try await first.ingest(Array(repeating: 0.1, count: 1600), source: .system)
        XCTAssertEqual(phone.mediaStatistics?.systemWaitingSamples, 1600)
        try await first.end(source: .system); try await first.waitForFinish()
        XCTAssertEqual(captions.map(\.start.value), [0, 64000]); XCTAssertEqual(captions.map(\.end.value), [64000, 65600])
        XCTAssertEqual(phone.mediaStatistics?.completedSegments, 2)
        let next = try await hub.startMedia(microphone: false)
        XCTAssertEqual(phone.mediaStatistics?.segmentation, .seconds8)
        XCTAssertEqual(phone.mediaStatistics?.completedSegments, 0)
        XCTAssertNil(phone.mediaStatistics?.lastDecodeSeconds)
        for _ in 0..<4 {
            try await next.ingest(Array(repeating: 0.1, count: 16000), source: .system)
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(phone.mediaStatistics?.systemWaitingSamples, 64000)
        XCTAssertEqual(phone.mediaStatistics?.completedSegments, 0)
        try await next.end(source: .system); try await next.waitForFinish()
        XCTAssertEqual(phone.mediaStatistics?.completedSegments, 1)
        phone.disconnect(); XCTAssertNil(phone.mediaStatistics)
    }
    @MainActor func testLiveDualSourceRevisionsBeforeEndAndFinalReplacement() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.liveserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.livephone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.livePreview = true
        phone.reserveModel = { "base.en" }; phone.releaseModel = {}
        var flight = 0, maxFlight = 0
        phone.transcribeAudio = { _, samples in
            flight += 1; maxFlight = max(maxFlight, flight); defer { flight -= 1 }
            try await Task.sleep(for: .milliseconds(30))
            return (samples.first! > 0 ? "System " : "Microphone ") + (samples.count < 32000 ? "draft" : "corrected words")
        }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Live fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let media = try await hub.startMedia(microphone: true)
        phone.livePreview = false // preference changes must not stop active-session previews
        var results: [AudioSource: [MediaCaption]] = [:]
        media.onCaption = { source, value in results[source, default: []].append(value) }
        for revision in 1...2 {
            try await media.ingest(Array(repeating: 0.1, count: 16000), source: .system)
            try await media.ingest(Array(repeating: -0.1, count: 16000), source: .microphone)
            try await Task.sleep(for: .milliseconds(100))
            try await until { results[.system]?.count == revision && results[.microphone]?.count == revision }
            XCTAssertFalse(media.finished)
        }
        XCTAssertEqual(phone.mediaStatistics?.interimUpdates, 4)
        XCTAssertEqual(phone.mediaStatistics?.completedSegments, 0)
        try await media.end(source: .system); try await media.end(source: .microphone); try await media.waitForFinish()
        for source in [AudioSource.system, .microphone] {
            let values = try XCTUnwrap(results[source])
            XCTAssertEqual(values.count, 3); XCTAssertEqual(Set(values.map(\.segmentID)).count, 1)
            XCTAssertEqual(values.map(\.isFinal), [false, false, true])
            XCTAssertEqual(values.map(\.revision), [1, 2, 3])
            XCTAssertEqual(values.map(\.end.value), [16000, 32000, 32000])
            XCTAssertTrue(values[0].text.contains("draft")); XCTAssertTrue(values[1].text.contains("corrected"))
        }
        XCTAssertEqual(maxFlight, 1); XCTAssertEqual(phone.mediaStatistics?.completedSegments, 2)
        XCTAssertEqual(phone.mediaStatistics?.interimUpdates, 4)
        XCTAssertEqual(phone.mediaStatistics?.systemWaitingSamples, 0)
    }
    @MainActor func testPhoneTranslationReturnsOriginalAndDoesNotBlockAudio() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.translation-server." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.translation-phone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        var held: CheckedContinuation<String, Never>?
        defer { held?.resume(returning: "Cleanup"); phone.disconnect(); hub.stop() }
        phone.reserveModel = { "base.en" }; phone.releaseModel = {}; phone.transcribeAudio = { _, _ in "English original" }
        phone.translateText = { text, source, target in
            XCTAssertEqual(text, "Hello world"); XCTAssertEqual(source, "en"); XCTAssertEqual(target, "zh-Hans")
            return await withCheckedContinuation { held = $0 }
        }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Translation fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let translation = Task { try await hub.translate(text: "Hello world", source: "en", target: "zh-Hans") }
        try await until { held != nil }
        let media = try await hub.startMedia(microphone: false)
        var original = ""
        media.onCaption = { _, caption in original = caption.text }
        try await media.ingest(Array(repeating: 0.1, count: 1600), source: .system)
        try await media.end(source: .system); try await media.waitForFinish()
        XCTAssertEqual(original, "English original", "Slow translation must not stop PCM reception or ASR")
        held?.resume(returning: "你好，世界"); held = nil
        let result = try await translation.value
        XCTAssertEqual(result.original, "Hello world"); XCTAssertEqual(result.translated, "你好，世界")
        XCTAssertEqual(result.target, "zh-Hans")
        XCTAssertTrue(phone.captionFeed.translations.isEmpty, "A translation requested before the new media session must not enter its display")
        phone.translateText = { _, _, _ in "本地可见译文" }
        _ = try await hub.translate(text: "English original", source: "en", target: "zh-Hans", audioSource: .system, captionID: phone.captionFeed.captions.first?.id)
        XCTAssertEqual(phone.captionFeed.latest(.system)?.value.text, "English original")
        XCTAssertEqual(phone.captionFeed.translations.last?.value.original, "English original")
        XCTAssertEqual(phone.captionFeed.translations.last?.value.translated, "本地可见译文")
        XCTAssertEqual(phone.captionFeed.translations.last?.audioSource, .system)
        XCTAssertEqual(phone.captionFeed.translations.last?.captionID, phone.captionFeed.captions.first?.id)
        phone.translateText = { _, _, _ in throw TransportError.notReady }
        do { _ = try await hub.translate(text: "No model", source: "en", target: "zh-Hans"); XCTFail("Must surface failure") } catch {}
        XCTAssertTrue(phone.connected)
        XCTAssertThrowsError(try PhoneTranslation.validate(text: "", source: "en", target: "zh-Hans"))
        XCTAssertThrowsError(try PhoneTranslation.validate(text: "hello", source: "en", target: "../bad"))
    }
    @MainActor func testDecoderTokensArriveBeforeCompletionAndUnchangedFinalReusesResult() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.tokens-server." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.tokens-phone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        var held: CheckedContinuation<String, Never>?
        defer { held?.resume(returning: "Cleanup"); phone.disconnect(); hub.stop() }
        phone.livePreview = true; phone.reserveModel = { "base.en" }; phone.releaseModel = {}
        phone.transcribeAudio = { _, _ in XCTFail("Streaming adapter should be used"); return "" }
        var calls = 0
        phone.transcribeStreamingAudio = { _, _, progress in
            calls += 1; progress("Early words")
            return await withCheckedContinuation { held = $0 }
        }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Tokens fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let media = try await hub.startMedia(microphone: false)
        var captions: [MediaCaption] = []
        media.onCaption = { _, caption in captions.append(caption) }
        try await media.ingest(Array(repeating: 0.1, count: 16000), source: .system)
        try await until { captions.count == 1 && held != nil }
        XCTAssertEqual(captions[0].text, "Early words"); XCTAssertFalse(captions[0].isFinal)
        XCTAssertEqual(phone.captionFeed.latest(.system)?.value.text, "Early words", "Phone displays tokens before decode completion")
        try await media.end(source: .system)
        held?.resume(returning: "Correct final words"); held = nil
        try await media.waitForFinish()
        XCTAssertEqual(calls, 1, "Identical final audio must not invoke the model twice")
        XCTAssertEqual(captions.last?.text, "Correct final words"); XCTAssertEqual(captions.last?.isFinal, true)
        XCTAssertEqual(phone.mediaStatistics?.reusedFinals, 1)
        XCTAssertEqual(phone.mediaStatistics?.tokenUpdates, 1)
        XCTAssertEqual(captions.first?.segmentID, captions.last?.segmentID)
        XCTAssertEqual(phone.captionFeed.captions.count, 1)
        XCTAssertEqual(phone.captionFeed.latest(.system)?.value.text, "Correct final words")
        phone.disconnect()
        XCTAssertTrue(phone.captionFeed.captions.isEmpty); XCTAssertTrue(phone.captionFeed.translations.isEmpty)
    }
    @MainActor func testThermalPressureAppliesDuringSessionAndNeverDelaysFinal() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.thermalserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.thermalphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        phone.livePreview = true; phone.thermalConstrained = true
        phone.reserveModel = { "base.en" }; phone.releaseModel = {}
        phone.transcribeAudio = { _, _ in "Fixture sentence" }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Thermal fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let media = try await hub.startMedia(microphone: false)
        var captions: [MediaCaption] = []
        media.onCaption = { _, value in captions.append(value) }
        XCTAssertEqual(phone.mediaStatistics?.previewIntervalSeconds, 4)
        try await media.ingest(Array(repeating: 0.1, count: 16000), source: .system)
        try await until { phone.mediaStatistics?.systemWaitingSamples == 16000 }
        XCTAssertTrue(captions.isEmpty)
        phone.thermalConstrained = false
        XCTAssertEqual(phone.mediaStatistics?.previewIntervalSeconds, 1)
        try await media.ingest(Array(repeating: 0.1, count: 3200), source: .system)
        try await until { captions.count == 1 }
        XCTAssertFalse(captions[0].isFinal)
        phone.thermalConstrained = true
        XCTAssertEqual(phone.mediaStatistics?.previewIntervalSeconds, 4)
        try await media.ingest(Array(repeating: 0.1, count: 16000), source: .system)
        try await until { phone.mediaStatistics?.systemWaitingSamples == 35200 }
        XCTAssertEqual(captions.count, 1)
        try await media.end(source: .system); try await media.waitForFinish()
        XCTAssertEqual(captions.count, 2); XCTAssertEqual(captions.last?.end.value, 35200)
        XCTAssertEqual(captions.last?.isFinal, true); XCTAssertEqual(phone.mediaStatistics?.completedSegments, 1)
        XCTAssertEqual(phone.mediaStatistics?.thermalConstrained, true)
    }
    @MainActor func testSlowPreviewIsSuppressedWhenFinalAlreadyQueued() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.slowserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.slowphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        var held: CheckedContinuation<String, Never>?
        defer { held?.resume(returning: "Cleanup"); phone.disconnect(); hub.stop() }
        phone.livePreview = true; phone.segmentation = .seconds4
        phone.reserveModel = { "base.en" }; phone.releaseModel = {}
        var calls = 0
        phone.transcribeAudio = { _, _ in
            calls += 1
            if calls == 1 { return await withCheckedContinuation { held = $0 } }
            return "Complete sentence"
        }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Slow preview")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let media = try await hub.startMedia(microphone: false)
        var captions: [MediaCaption] = []
        media.onCaption = { _, value in captions.append(value) }
        try await media.ingest(Array(repeating: 0.1, count: 16000), source: .system)
        try await until { held != nil }
        for _ in 0..<3 {
            try await media.ingest(Array(repeating: 0.1, count: 16000), source: .system)
            try await Task.sleep(for: .milliseconds(100))
        }
        try await media.end(source: .system)
        held?.resume(returning: "Outdated words"); held = nil
        try await media.waitForFinish()
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(captions.count, 1); XCTAssertEqual(captions.first?.isFinal, true)
        XCTAssertEqual(captions.first?.revision, 2); XCTAssertEqual(captions.first?.end.value, 64000)
        XCTAssertEqual(captions.first?.text, "Complete sentence")
        XCTAssertEqual(phone.mediaStatistics?.supersededPreviews, 1)
        XCTAssertEqual(phone.mediaStatistics?.interimUpdates, 0)
        XCTAssertEqual(phone.mediaStatistics?.completedSegments, 1)
        XCTAssertTrue(phone.connected)
    }
    @MainActor func testCancelWaitsForUninterruptibleDecodeThenReusesConnection() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.stopserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.stopphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        var busy = false, releaseCount = 0
        var decode: CheckedContinuation<String, Never>?
        phone.livePreview = true
        phone.reserveModel = { guard !busy else { throw TransportError.busy }; busy = true; return "base.en" }
        phone.releaseModel = { busy = false; releaseCount += 1 }
        phone.transcribeAudio = { _, _ in await withCheckedContinuation { decode = $0 } }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Stop fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let old = try await hub.startMedia(microphone: false)
        var captions = 0
        old.onCaption = { _, _ in captions += 1 }
        try await old.ingest(Array(repeating: 0.1, count: 16000), source: .system)
        try await until { decode != nil }
        let cancellation = Task { await old.cancel(reason: "Fixture cancellation") }
        try await until { old.failure != nil }
        XCTAssertFalse(old.reusable); XCTAssertTrue(busy)
        // Queue an already-in-flight caption: it must not escape or kill the authenticated connection.
        try old.receive(MediaMessage(sessionID: old.id, body: .caption(.init(streamID: old.streams[0].id,
            segmentID: UUID(), start: 0, end: 1600, text: "Stale result"))))
        do { _ = try await hub.startMedia(microphone: false); XCTFail("Reused a model before stop acknowledgment") }
        catch { XCTAssertTrue(phone.connected) }
        decode?.resume(returning: "Late Core ML result"); decode = nil
        await cancellation.value
        XCTAssertTrue(old.stopped); XCTAssertFalse(busy); XCTAssertEqual(releaseCount, 1)
        XCTAssertEqual(captions, 0); XCTAssertTrue(phone.connected); XCTAssertFalse(phone.mediaActive)
        XCTAssertEqual(phone.mediaStatistics?.completedSegments, 0)
        XCTAssertEqual(phone.mediaStatistics?.interimUpdates, 0)
        XCTAssertNil(phone.mediaStatistics?.decodingSource); XCTAssertNil(phone.mediaStatistics?.lastDecodeSeconds)
        phone.transcribeAudio = { _, _ in "Fresh result" }
        let fresh = try await hub.startMedia(microphone: false)
        var result = ""
        fresh.onCaption = { _, caption in result = caption.text }
        try await fresh.ingest(Array(repeating: 0.1, count: 1600), source: .system)
        try await fresh.end(source: .system); try await fresh.waitForFinish()
        XCTAssertEqual(result, "Fresh result"); XCTAssertFalse(busy); XCTAssertEqual(releaseCount, 2)
        XCTAssertEqual(phone.mediaStatistics?.completedSegments, 1)
        XCTAssertTrue(phone.connected); XCTAssertFalse(phone.mediaActive)
        XCTAssertTrue(phone.status.contains("全部字幕"))
    }
    @MainActor func testPhoneOverloadStopsWithBarrierAndRetainsPairing() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.overloadserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.overloadphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        var decode: CheckedContinuation<String, Never>?
        defer { decode?.resume(returning: "Cleanup"); phone.disconnect(); hub.stop() }
        var busy = false
        phone.reserveModel = { guard !busy else { throw TransportError.busy }; busy = true; return "base.en" }
        phone.releaseModel = { busy = false }
        phone.transcribeAudio = { _, _ in await withCheckedContinuation { decode = $0 } }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Overload fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let session = try await hub.startMedia(microphone: false)
        var captions = 0
        session.onCaption = { _, _ in captions += 1 }
        do {
            for _ in 0..<21 {
                try await session.ingest(Array(repeating: 0.1, count: 16000), source: .system)
                try await Task.sleep(for: .milliseconds(100))
            }
            XCTFail("Accepted more than the bounded pending/active audio budget")
        } catch { XCTAssertNotNil(session.failure) }
        XCTAssertTrue(busy); XCTAssertFalse(session.reusable)
        decode?.resume(returning: "Discarded overload result"); decode = nil
        try await until { session.stopped }
        XCTAssertEqual(captions, 0); XCTAssertFalse(busy); XCTAssertTrue(phone.connected)
        XCTAssertTrue(phone.status.contains("缓冲"))
        let next = try await hub.startMedia(microphone: false)
        try await next.end(source: .system); try await next.waitForFinish()
        XCTAssertTrue(phone.connected)
    }
    @MainActor func testWrongPinAndUnauthenticatedPCMRejected() async throws {
        let store = IdentityStore(service: "local.whisperlan.test.reject." + UUID().uuidString)
        defer { store.removeTestIdentity() }
        let hub = LANHub(store: store)
        defer { hub.stop() }
        hub.start(host: "127.0.0.1", port: 0)
        try await until { hub.running }
        hub.beginPairing()
        let offer = try PairingOffer.parse(hub.pairingText)
        let wrong = try WebSocketPeer(host: offer.host, port: offer.port, pin: String(repeating: "0", count: 64))
        var reachedReady = false
        wrong.onReady = { reachedReady = true }
        wrong.start(); try await until { wrong.closed }
        XCTAssertFalse(reachedReady)
        let raw = try WebSocketPeer(host: offer.host, port: offer.port, pin: offer.certificateSha256)
        defer { raw.close() }
        raw.start(); try await until { raw.ready }
        let frame = try PCMFrame(streamID: 1, sequence: 0, startSample: 0, samples: [0])
        try await raw.send(frame.encoded(), binary: true)
        try await until { raw.closed }
        XCTAssertNil(hub.connectedName); XCTAssertTrue(hub.peers.isEmpty); XCTAssertEqual(hub.probeFrames, 0)
    }
    @MainActor func testRejectedPairingDoesNotPersistTrust() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.denyserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.denyphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore)
        defer { phone.disconnect(); hub.stop() }
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Rejected Phone")
        try await until { hub.pendingName != nil }
        hub.reject(); try await until { !phone.connecting }
        XCTAssertFalse(phone.connected); XCTAssertTrue(try serverStore.peers().isEmpty); XCTAssertTrue(try phoneStore.peers().isEmpty)
    }
    @MainActor private func until(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(15)
        while !condition() {
            if ContinuousClock.now > limit { XCTFail("Timed out waiting for loopback state", file: file, line: line); throw TransportError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}