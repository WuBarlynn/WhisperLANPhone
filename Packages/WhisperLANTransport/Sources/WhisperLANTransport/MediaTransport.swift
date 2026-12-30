import Foundation
import WhisperLANCore

/// Mac side, one session and one in-flight PCM frame per source. Capture queues are bounded by the caller.
@MainActor public final class MediaSender {
    public let id = UUID()
    public let streams: [MediaStream]
    public let version: Int
    public private(set) var model: String?
    public private(set) var readyStreams: [ReadyStream]?
    public private(set) var failure: String?
    public private(set) var finished = false
    public private(set) var stopped = false
    public var reusable: Bool { finished || stopped }
    private var stopSent = false
    private var terminalMessages = 0
    private let originHostUS = MonotonicClock.nowMicroseconds()
    private var origins: [UInt32: UInt64] = [:]
    private var originSent: Set<UInt32> = []
    public var onCaption: ((AudioSource, MediaCaption) -> Void)?
    public var onFailure: ((String) -> Void)?
    private let socket: WebSocketPeer
    private struct Lane { var end: UInt64 = 0; var sequence: UInt64 = 0; var ack: UInt64 = 0; var busy = false; var ended = false; var captionProgress = MediaCaptionProgress() }
    private var lanes: [UInt32: Lane] = [:]
    private struct Waiter {
        let condition: () -> Bool
        let continuation: CheckedContinuation<Void, Error>
        let timeout: Task<Void, Never>
    }
    private var waiters: [UUID: Waiter] = [:]
    private func wakeWaiters() {
        for (id, waiter) in Array(waiters) where failure != nil || waiter.condition() {
            waiters.removeValue(forKey: id); waiter.timeout.cancel()
            if failure != nil { waiter.continuation.resume(throwing: TransportError.disconnected) }
            else { waiter.continuation.resume() }
        }
    }
    init(socket: WebSocketPeer, microphone: Bool, version: Int = 4, streams: [MediaStream]? = nil) {
        self.socket = socket; self.version = version
        if let streams {
            self.streams = streams
        } else {
            let first = UInt32.random(in: 1..<(UInt32.max - 1))
            self.streams = [MediaStream(source: .system, id: first)] + (microphone ? [MediaStream(source: .microphone, id: first + 1)] : [])
        }
        for stream in self.streams { lanes[stream.id] = Lane() }
    }
    func start() async throws {
        try await send(.start(streams: streams))
        try await wait(seconds: 15) { self.model != nil && (self.version == 4 || self.readyStreams != nil) }
    }
    /// Sends the v5 origin once per stream, after ready and before the first PCM frame.
    /// The host time is the capture callback's monotonic timestamp, not the send time.
    public func noteCaptureStart(source: AudioSource, hostTimeUS: UInt64) async throws {
        try check()
        guard version == 5, let stream = streams.first(where: { $0.source == source }),
              model != nil, lanes[stream.id]?.end == 0, !originSent.contains(stream.id) else {
            if version == 4 { return }
            throw ProtocolFailure.invalidTransition
        }
        let offset = hostTimeUS > originHostUS ? hostTimeUS - originHostUS : 0
        origins[stream.id] = offset; originSent.insert(stream.id)
        try await send(.origin(streamID: stream.id, offsetMicros: .init(offset)))
    }
    public func originMicros(source: AudioSource) -> UInt64? {
        guard let stream = streams.first(where: { $0.source == source }) else { return nil }
        return origins[stream.id]
    }
    /// Caption time on the shared Mac clock, including the stream anchor.
    public func captionStartSeconds(source: AudioSource, caption: MediaCaption) -> Double {
        guard version == 5, let stream = streams.first(where: { $0.source == source }),
              let origin = origins[stream.id] else { return Double(caption.start.value) / 16000 }
        let sample = caption.voiceStartSample ?? caption.start.value
        return Double(origin) / 1_000_000 + Double(sample) / 16000
    }
    public func ingest(_ samples: [Float], source: AudioSource) async throws {
        guard samples.count <= 32000, let stream = streams.first(where: { $0.source == source }),
              let lane = lanes[stream.id], !lane.busy, !lane.ended, model != nil,
              version == 4 || originSent.contains(stream.id) else { throw TransportError.busy }
        lanes[stream.id]?.busy = true
        defer { lanes[stream.id]?.busy = false }
        for start in stride(from: 0, to: samples.count, by: 3200) {
            try check()
            guard var lane = lanes[stream.id] else { throw TransportError.disconnected }
            let frame = try PCMFrame(streamID: stream.id, sequence: lane.sequence, startSample: lane.end,
                samples: samples[start..<min(start + 3200, samples.count)].map(PCMFrame.quantize))
            lane.end = frame.endSample; lane.sequence += 1; lanes[stream.id] = lane
            try await socket.send(frame.encoded(), binary: true)
            try await wait(seconds: 5) { self.lanes[stream.id]?.ack == frame.endSample }
        }
    }
    public func position(source: AudioSource) -> UInt64 {
        guard let stream = streams.first(where: { $0.source == source }) else { return 0 }
        return lanes[stream.id]?.end ?? 0
    }
    public func end(source: AudioSource) async throws {
        try check()
        guard let stream = streams.first(where: { $0.source == source }), var lane = lanes[stream.id], !lane.busy else { throw TransportError.busy }
        if lane.ended { return }; lane.ended = true; lanes[stream.id] = lane
        try await send(.end(streamID: stream.id, sequence: lane.sequence == 0 ? nil : .init(lane.sequence - 1), end: .init(lane.end)))
    }
    public func waitForFinish() async throws { try await wait(seconds: 120) { self.finished } }
    public func cancel(reason: String = "Mac 已停止识别") async {
        guard !finished, !stopped else { return }
        fail(reason)
        do {
            if !stopSent {
                stopSent = true
                try await send(.stop(reason: String(reason.prefix(120))))
            }
            // A cancelled Core ML call may still be returning. Do not open another session
            // until the phone has released its model and ordered all older messages before stopped.
            let deadline = ContinuousClock.now + .seconds(120)
            while !stopped && !socket.closed {
                guard ContinuousClock.now < deadline else {
                    socket.close(reason: "iPhone 停止超时，请重新连接"); return
                }
                try await Task.sleep(for: .milliseconds(20))
            }
        } catch { socket.close(reason: "停止音频会话失败，请重新连接") }
    }
    func receive(_ message: MediaMessage) throws {
        defer { wakeWaiters() }
        guard message.sessionID == id else { throw ProtocolFailure.invalidTransition }
        if failure != nil {
            // Only bounded, already-in-flight responses from this session may precede stopped.
            terminalMessages += 1
            guard terminalMessages <= 8 else { throw ProtocolFailure.invalidTransition }
            switch message.body {
            case .ack(let stream, let end):
                guard let lane = lanes[stream], end.value == lane.end else { throw ProtocolFailure.invalidSequence }
            case .caption(let caption):
                guard let lane = lanes[caption.streamID], caption.end.value <= lane.end else { throw ProtocolFailure.invalidCaption }
            case .ready, .readyStreams, .finished, .stop: break
            case .stopped: stopped = true
            default: throw ProtocolFailure.invalidTransition
            }
            return
        }
        guard !finished else { throw ProtocolFailure.invalidTransition }
        switch message.body {
        case .ready(let model, _, _):
            guard version == 4, self.model == nil else { throw ProtocolFailure.invalidTransition }; self.model = model
        case .readyStreams(let model, let capacity, let ready):
            guard version == 5, self.model == nil, !model.isEmpty, capacity == 32000,
                  ready.count == streams.count else { throw ProtocolFailure.invalidTransition }
            for requested in streams {
                guard let echoed = ready.first(where: { $0.id == requested.id }) else { throw ProtocolFailure.invalidTransition }
                guard echoed.source == requested.source, echoed.asr == requested.recognitionLanguage,
                      echoed.target == requested.translationTarget else { throw ProtocolFailure.wrongStream }
            }
            self.model = model; self.readyStreams = ready
        case .ack(let id, let end):
            guard var lane = lanes[id], lane.busy, end.value == lane.end, end.value > lane.ack else { throw ProtocolFailure.invalidSequence }
            lane.ack = end.value; lanes[id] = lane
        case .caption(let caption):
            guard model != nil, var lane = lanes[caption.streamID], let stream = streams.first(where: { $0.id == caption.streamID }) else { throw ProtocolFailure.invalidCaption }
            try lane.captionProgress.accept(caption, sentEnd: lane.end)
            lanes[caption.streamID] = lane; onCaption?(stream.source, caption)
        case .finished:
            guard lanes.values.allSatisfy({ $0.ended && !$0.captionProgress.awaitingFinal }) else { throw ProtocolFailure.invalidTransition }; finished = true
        case .stop(let reason):
            fail(reason)
            // Echo stop as a client-to-server ordering barrier. The phone can acknowledge
            // only after all PCM already sent before this marker has been consumed/discarded.
            Task { await self.cancel(reason: reason) }
        default: throw ProtocolFailure.invalidTransition
        }
    }
    func fail(_ reason: String) { guard failure == nil, !finished else { return }; failure = reason; wakeWaiters(); onFailure?(reason) }
    private func check() throws {
        try Task.checkCancellation()
        guard failure == nil, !finished, !socket.closed else { throw TransportError.disconnected }
    }
    private func send(_ body: MediaMessage.Body) async throws {
        try await socket.send(MediaMessage(sessionID: id, body: body, version: version).encoded(), binary: false)
    }
    private func wait(seconds: Int, _ condition: @escaping () -> Bool) async throws {
        try Task.checkCancellation()
        if failure != nil { throw TransportError.disconnected }
        if condition() { return }
        try check()
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timeout = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
                    guard let self, self.waiters[id] != nil else { return }
                    self.fail("iPhone 响应超时，请停止后重新连接")
                }
                waiters[id] = Waiter(condition: condition, continuation: continuation, timeout: timeout)
                wakeWaiters()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let waiter = self?.waiters.removeValue(forKey: id) else { return }
                waiter.timeout.cancel(); waiter.continuation.resume(throwing: CancellationError())
            }
        }
    }
}

public typealias StreamingTranscriber = (RecognitionContext, [Float], @escaping @Sendable (String) -> Void) async throws -> String

/// Phone side, one SDK decode at a time; cancellation acknowledges only after the model is released.
@MainActor final class MediaReceiver {
    let id: UUID
    let version: Int
    private let socket: WebSocketPeer
    private var origins: [UInt32: UInt64] = [:]
    private var originRequired: Set<UInt32> = []
    private var buffer: DualAudioBuffer?
    private var worker: Task<Void, Never>?
    private var settlement: Task<Void, Never>?
    private let transcribe: (RecognitionContext, [Float]) async throws -> String
    private let streaming: StreamingTranscriber?
    private var emitted: [UInt32: (id: UUID, revision: Int)] = [:]
    private var previewCache: [UInt32: (id: UUID, end: UInt64, language: String, text: String)] = [:]
    private let release: () -> Void
    private let onStatus: (String, Bool) -> Void
    private let onStatistics: (MediaStatistics) -> Void
    private let onCaption: (MediaCaption, AudioSource) -> Void
    private var statistics: MediaStatistics
    private var previewCadence: PreviewCadence
    private var released = false
    private var acknowledgeStop = false
    private var stopAcknowledged = false
    private var announcingFailure = false
    private var lateFrames: Set<UInt32> = []
    private var lateEnds: Set<UInt32> = []
    private let streamIDs: Set<UInt32>
    private var terminalReason = "音频会话已停止，可在 Mac 重新开始"
    private(set) var closed = false
    init(id: UUID, streams: [MediaStream], socket: WebSocketPeer, version: Int = 4,
         transcribe: @escaping (RecognitionContext, [Float]) async throws -> String, streaming: StreamingTranscriber? = nil, release: @escaping () -> Void,
         onStatus: @escaping (String, Bool) -> Void, segmentation: AudioSegmentation = .seconds8, livePreview: Bool = false,
         onStatistics: @escaping (MediaStatistics) -> Void = { _ in },
         onCaption: @escaping (MediaCaption, AudioSource) -> Void = { _, _ in }) throws {
        self.onCaption = onCaption
        self.id = id; self.version = version; self.socket = socket; self.transcribe = transcribe; self.streaming = streaming; self.release = release; self.onStatus = onStatus
        self.bufferStreams = streams
        self.originRequired = version == 5 ? Set(streams.map(\.id)) : []
        previewCadence = PreviewCadence(sourceCount: streams.count)
        self.onStatistics = onStatistics; statistics = MediaStatistics(segmentation: segmentation, livePreview: livePreview)
        streamIDs = Set(streams.map(\.id)); buffer = try DualAudioBuffer(streams: streams, segmentation: segmentation, livePreview: livePreview)
    }
    func origin(for source: AudioSource) -> UInt64? {
        guard let stream = bufferStreams.first(where: { $0.source == source }) else { return nil }
        return origins[stream.id]
    }
    private let bufferStreams: [MediaStream]
    func setThermalConstrained(_ constrained: Bool) {
        statistics.thermalConstrained = constrained
        publishStatistics()
    }
    private var previewMinimumSamples: Int {
        max(previewCadence.minimumSamples, statistics.thermalConstrained ? 64000 : 16000)
    }
    func audio(_ frame: PCMFrame) async throws {
        if version == 5, !closed, originRequired.contains(frame.streamID) {
            throw ProtocolFailure.invalidTransition
        }
        if closed {
            // The Mac may already have sent one final in-flight frame per source when stop arrived.
            guard !stopAcknowledged, streamIDs.contains(frame.streamID), lateFrames.insert(frame.streamID).inserted else {
                throw ProtocolFailure.invalidTransition
            }
            return
        }
        guard buffer != nil else { throw ProtocolFailure.invalidTransition }
        do {
            let end = try buffer!.accept(frame)
            publishStatistics()
            try await send(.ack(streamID: frame.streamID, end: .init(end)))
            pump()
        } catch { await fail("手机音频缓冲已满或序号异常，请停止后重新开始") }
    }
    func receive(_ message: MediaMessage) async throws {
        guard message.sessionID == id else { throw ProtocolFailure.invalidTransition }
        if case .stop(let reason) = message.body {
            terminalReason = reason
            cancel(acknowledge: true); return
        }
        if closed {
            if case .end(let stream, _, _) = message.body, !stopAcknowledged,
               streamIDs.contains(stream), lateEnds.insert(stream).inserted { return }
            throw ProtocolFailure.invalidTransition
        }
        switch message.body {
        case .origin(let stream, let offset):
            guard version == 5, streamIDs.contains(stream), origins[stream] == nil,
                  buffer?.hasAcceptedAudio(streamID: stream) == false else { throw ProtocolFailure.invalidTransition }
            origins[stream] = offset.value; originRequired.remove(stream)
        case .end(let stream, let sequence, let end):
            do { try buffer?.end(streamID: stream, sequence: sequence?.value, end: end.value); pump() }
            catch { await fail("音频结束位置异常，请停止后重新开始") }
        default: throw ProtocolFailure.invalidTransition
        }
    }
    func cancel(acknowledge: Bool = false) {
        acknowledgeStop = acknowledgeStop || acknowledge
        if !closed {
            closed = true; buffer = nil; worker?.cancel()
            publishStatistics()
            onStatus("正在停止，等待当前转录释放模型…", true)
        }
        if worker == nil { releaseOnce(); scheduleSettlement() }
    }
    private func releaseOnce() {
        if !released { released = true; release(); onStatus(terminalReason, false) }
    }
    private func scheduleSettlement() {
        guard acknowledgeStop, !stopAcknowledged, !announcingFailure, settlement == nil else { return }
        settlement = Task {
            defer { settlement = nil }
            do {
                // This marker is ordered after all prior sends on the same socket.
                try await send(.stopped); stopAcknowledged = true
            } catch { socket.close(reason: "发送停止确认失败") }
        }
    }
    private func pump() {
        guard worker == nil, !closed else { return }
        worker = Task {
            do {
                while !closed, let segment = buffer?.next(previewMinimumSamples: previewMinimumSamples) {
                    try Task.checkCancellation()
                    statistics.decodingSource = segment.stream.source; publishStatistics()
                    let started = ContinuousClock.now
                    let cached = previewCache[segment.stream.id]
                    let canReuse = streaming != nil && segment.isFinal && cached?.id == segment.id
                        && cached?.end == segment.end && cached?.language == segment.stream.recognitionLanguage
                    let text: String
                    if canReuse { text = cached!.text; statistics.reusedFinals += 1 }
                    else { text = try await decode(segment) }
                    if !segment.isFinal { previewCache[segment.stream.id] = (segment.id, segment.end, segment.stream.recognitionLanguage, text) }
                    else { previewCache.removeValue(forKey: segment.stream.id) }
                    let elapsed = started.duration(to: .now)
                    try Task.checkCancellation()
                    guard !closed else { throw CancellationError() }
                    let superseded = buffer?.previewWasSuperseded(segment) == true
                    if !superseded {
                        try await emit(text, segment: segment, final: segment.isFinal)
                    }
                    try buffer?.complete(segment.id)
                    if superseded { statistics.supersededPreviews += 1 }
                    else if segment.isFinal { statistics.completedSegments += 1 }
                    else { statistics.interimUpdates += 1 }
                    let decodeSeconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                    if statistics.livePreview && !canReuse {
                        previewCadence.record(decodeSeconds: decodeSeconds)
                    }
                    statistics.lastReusedFinal = canReuse
                    statistics.lastWasFinal = segment.isFinal; statistics.lastSource = segment.stream.source
                    statistics.lastAudioSeconds = Double(segment.samples.count) / 16000
                    statistics.lastDecodeSeconds = decodeSeconds
                    statistics.decodingSource = nil; publishStatistics()
                }
                if !closed, buffer?.isFinished == true {
                    closed = true; buffer = nil
                    terminalReason = "转录完成，已回传全部字幕；可在 Mac 重新开始"
                    releaseOnce()
                    try await send(.finished)
                }
            } catch {
                if !closed { await fail("iPhone 转录失败，请检查模型和设备状态后重试") }
            }
            worker = nil
            statistics.decodingSource = nil; publishStatistics()
            if closed { releaseOnce(); scheduleSettlement() }
        }
    }
    private func emit(_ text: String, segment: AudioSegment, final: Bool) async throws {
        guard !closed else { throw CancellationError() }
        let prior = emitted[segment.stream.id]
        let revision = max(segment.revision, prior?.id == segment.id ? prior!.revision + 1 : 1)
        emitted[segment.stream.id] = (segment.id, revision)
        let caption = MediaCaption(streamID: segment.stream.id, segmentID: segment.id,
            start: segment.start, end: segment.end, text: text, revision: revision, isFinal: final,
            voiceStartSample: version == 5 ? segment.voiceStartSample : nil)
        onCaption(caption, segment.stream.source)
        try await send(.caption(caption))
    }
    private func decode(_ segment: AudioSegment) async throws -> String {
        let samples = segment.samples.map { Float($0) / 32768 }
        let context = RecognitionContext(sessionID: id, streamID: segment.stream.id, source: segment.stream.source,
                                         language: segment.stream.recognitionLanguage, segmentID: segment.id)
        guard statistics.livePreview, let streaming else { return try await transcribe(context, samples) }
        let (updates, continuation) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let pump = Task {
            var last = ""
            for await text in updates {
                guard !closed, !Task.isCancelled else { break }
                guard !text.isEmpty, text != last, text.utf8.count <= 16384 else { continue }
                // A final decode may also expose tokens early. Only the eventual result is final.
                try await emit(text, segment: segment, final: false)
                last = text; statistics.tokenUpdates += 1; publishStatistics()
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        do {
            let result = try await streaming(context, samples) { text in continuation.yield(text) }
            continuation.finish(); pump.cancel()
            // Finish an already-sent draft before sending final; no late draft can overwrite final.
            _ = try? await pump.value
            return result
        } catch {
            continuation.finish(); pump.cancel(); _ = try? await pump.value
            throw error
        }
    }
    private func fail(_ reason: String) async {
        // Never send stopped ahead of the error that explains why the session ended.
        announcingFailure = true; terminalReason = reason; cancel()
        do { try await send(.stop(reason: reason)) }
        catch { socket.close(reason: reason) }
        announcingFailure = false
        if worker == nil { scheduleSettlement() }
    }
    private func publishStatistics() {
        statistics.previewIntervalSeconds = previewMinimumSamples / 16000
        statistics.systemQueuedFinalSamples = buffer?.queuedFinalSamples(source: .system) ?? 0
        statistics.microphoneQueuedFinalSamples = buffer?.queuedFinalSamples(source: .microphone) ?? 0
        statistics.systemWaitingSamples = buffer?.waitingSamples(source: .system) ?? 0
        statistics.microphoneWaitingSamples = buffer?.waitingSamples(source: .microphone) ?? 0
        onStatistics(statistics)
    }
    private func send(_ body: MediaMessage.Body) async throws {
        try await socket.send(MediaMessage(sessionID: id, body: body, version: version).encoded(), binary: false)
    }
}
