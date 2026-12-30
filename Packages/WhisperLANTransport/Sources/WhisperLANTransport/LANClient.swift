import Foundation
import Combine
import CryptoKit
import WhisperLANCore

@MainActor public final class LANClient: ObservableObject {
    public let captionFeed = PhoneCaptionFeed()
    @Published public private(set) var status = "尚未连接 Mac"
    @Published public private(set) var connected = false
    @Published public private(set) var connecting = false
    @Published public private(set) var reconnecting = false
    @Published public private(set) var reconnectAttempt = 0
    public var automaticReconnectEnabled = false {
        didSet {
            if !automaticReconnectEnabled {
                if reconnecting { disconnect() } else { cancelReconnect() }
            }
        }
    }
    private var foreground = true
    private var reconnectPeerID: UUID?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectGeneration = UUID()
    private var retryDelays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16)]
    @Published public private(set) var peers: [TrustedPeer] = []
    @Published public private(set) var probeFrames = 0
    @Published public private(set) var probeSamples: UInt64 = 0
    /// Reservation must fail when model management or an earlier decode is still running.
    public var reserveModel: (() throws -> String)?
    /// Languages the loaded model can actually decode, verified at load time.
    public var modelLanguages: ((String) -> Set<String>)?
    /// Translation availability for a ready echo: ready, downloadable, unsupported or unknown.
    public var translationState: ((String, String) -> String)?
    @Published public private(set) var negotiatedMediaVersions: Set<Int> = [4]
    @Published public private(set) var negotiatedFeatures: Set<String> = []
    /// Fixture seams. Production always offers both versions and both features.
    public var mediaVersionOffer = "4,5"
    public var captionFeatureOffer = "origin1,commit1"
    public var transcribeStreamingAudio: StreamingTranscriber?
    public var transcribeAudio: ((RecognitionContext, [Float]) async throws -> String)?
    public var translateText: ((String, String, String) async throws -> String)?
    private var translationCache: [PhoneTranslation] = []
    private struct PendingLiveBatch {
        let requestID: UUID
        let batchID: String
        let audioSource: AudioSource
        let captionID: UUID
        let mediaSessionID: UUID
        let streamID: UInt32
        let bubbleRevision: Int
        let policyEpoch: UInt64
        let generation: UUID
        let parts: [PhoneTranslation]
        let spans: [TranslationSpan]
        var expiry: Task<Void, Never>?
    }
    private var pendingLive: PendingLiveBatch?
    private var committedBatches: [String] = []
    private var translationTask: Task<Void, Never>?
    private var translationDeadlineTask: Task<Void, Never>?
    private var translationRequestID: UUID?
    public var releaseModel: (() -> Void)?
    @Published public private(set) var mediaActive = false
    /// Snapshotted when a media session starts; changing this never repartitions an active session.
    public var segmentation: AudioSegmentation = .seconds8
    public var livePreview = false
    /// Unlike user preferences, thermal pressure applies immediately to an active session.
    public var thermalConstrained = false {
        didSet { media?.setThermalConstrained(thermalConstrained) }
    }
    @Published public private(set) var mediaStatistics: MediaStatistics?
    private var declinedSession: UUID?
    private var media: MediaReceiver?
    private let store: IdentityStore
    private var identity: DeviceIdentity?
    private var socket: WebSocketPeer?
    private var pair: TrustedPeer?
    private var pendingEndpoint: PeerEndpoint?
    private var offer: PairingOffer?
    private var nonce = Data()
    private var awaiting: UUID?
    private var receiver: ReceiveWindow?
    private var deadlineTask: Task<Void, Never>?
    private var budgetStart = ProcessInfo.processInfo.systemUptime
    private var messages = 0
    private enum Phase { case idle, pairing, confirming, hello, proof, authenticated }
    private var phase: Phase = .idle
    public init(store: IdentityStore = IdentityStore()) { self.store = store }
    init(store: IdentityStore, retryDelays: [Duration]) {
        self.store = store; self.retryDelays = retryDelays
    }
    public func setForeground(_ active: Bool) {
        foreground = active
        if !active { disconnect() }
    }
    public func refresh() {
        do { peers = try store.peers() } catch { status = error.localizedDescription }
    }
    public func pair(using text: String, name: String) {
        disconnect(); reconnectAttempt = 0
        guard foreground else { return }
        do {
            let offer = try PairingOffer.parse(text); self.offer = offer
            let identity = try store.loadOrCreate(); self.identity = identity
            guard identity.deviceId != offer.macId else { throw TransportError.authenticationFailed }
            let socket = try open(host: offer.host, port: offer.port, pin: offer.certificateSha256)
            phase = .pairing; setDeadline(130); status = "正在连接，随后请在 Mac 允许配对"
            socket.onReady = { [weak self, weak socket] in
                Task { @MainActor [weak self, weak socket] in
                    guard let self, let socket, self.socket === socket else { return }
                    do {
                        let m = WireMessage("pair.request", body: ["pairing_id": offer.pairingId.text, "pairing_secret": offer.pairingSecret,
                            "phone_id": identity.deviceId.text, "phone_certificate_sha256": identity.pin,
                            "display_name": String((name.isEmpty ? "iPhone" : name).prefix(64))])
                        self.awaiting = m.messageId; try await socket.send(m)
                    } catch { socket.close(reason: "配对请求失败") }
                }
            }
            socket.start()
        } catch { disconnect(); status = error.localizedDescription }
    }
    public func connect(_ peer: TrustedPeer, endpoint: PeerEndpoint? = nil) {
        disconnect(); reconnectAttempt = 0
        guard foreground else { return }
        connectAttempt(peer, endpoint: endpoint)
    }
    private func connectAttempt(_ peer: TrustedPeer, endpoint: PeerEndpoint? = nil) {
        do {
            guard let peer = try store.peers().first(where: { $0.id == peer.id }) else { throw TransportError.authenticationFailed }
            identity = try store.loadOrCreate()
            guard identity?.deviceId == peer.localId else { throw TransportError.authenticationFailed }
            pair = peer
            let destination = try endpoint ?? PeerEndpoint(host: peer.host, port: peer.port)
            pendingEndpoint = destination
            let socket = try open(host: destination.host, port: destination.port, pin: peer.remotePin)
            status = "正在验证 Mac 身份…"; setDeadline(15)
            socket.onReady = { [weak self, weak socket] in
                Task { @MainActor [weak self, weak socket] in
                    guard let self, let socket, self.socket === socket else { return }
                    do { try await self.hello(socket) } catch { socket.close(reason: "认证失败，请重新配对") }
                }
            }
            socket.start()
        } catch { disconnect(); status = error.localizedDescription }
    }
    private func open(host: String, port: UInt16, pin: String) throws -> WebSocketPeer {
        let socket = try WebSocketPeer(host: host, port: port, pin: pin); self.socket = socket; connecting = true
        socket.onMessage = { [weak self, weak socket] data, binary in
            guard let self, let socket, self.socket === socket else { throw TransportError.disconnected }
            try await self.receive(data, binary: binary, socket: socket)
        }
        socket.onClose = { [weak self, weak socket] reason in
            guard let self, let socket, self.socket === socket else { return }
            // Only retry transport failures of an authenticated link, or a retry
            // that never reached the authentication handshake. Failed proofs stop.
            let peer = self.pair
            let retryable = socket.closureKind == .network &&
                (self.phase == .authenticated || (self.reconnecting && self.phase == .idle))
            self.clear(); self.status = reason
            if retryable, let peer { self.scheduleReconnect(peer, reason: reason) }
            else { self.cancelReconnect() }
        }
        return socket
    }
    private func hello(_ socket: WebSocketPeer) async throws {
        guard let pair else { throw TransportError.authenticationFailed }
        nonce = try SecureRandom.bytes(); phase = .hello; setDeadline(10)
        let m = WireMessage("auth.hello", body: ["pair_id": pair.id.text, "initiator_id": pair.localId.text,
            "responder_id": pair.remoteId.text, "client_nonce": nonce.base64URL, "purpose": "media",
            "media_versions": mediaVersionOffer, "caption_features": captionFeatureOffer])
        awaiting = m.messageId; try await socket.send(m)
    }
    private func receive(_ data: Data, binary: Bool, socket: WebSocketPeer) async throws {
        let now = ProcessInfo.processInfo.systemUptime
        if now - budgetStart >= 1 { budgetStart = now; messages = 0 }
        messages += 1; guard messages <= 64 else { throw TransportError.invalidMessage }
        if binary {
            if phase == .authenticated, receiver == nil, let media {
                try await media.audio(PCMFrame(decoding: data)); return
            }
            guard phase == .authenticated, var receiver else { throw TransportError.authenticationFailed }
            let frame = try PCMFrame(decoding: data)
            try receiver.accept(frame, authenticated: true)
            guard let consumed = receiver.consume(), consumed.samples.count == 1600, receiver.nextSequence <= 50 else { throw TransportError.invalidMessage }
            // Probe validates every synthetic sample without retaining meeting audio or invoking the model.
            for (i, sample) in consumed.samples.enumerated() {
                let expected = Int16((sin(Double(consumed.startSample + UInt64(i)) * 2 * .pi * 440 / 16000) * 4000).rounded())
                guard abs(Int(sample) - Int(expected)) <= 1 else { throw TransportError.invalidMessage }
            }
            self.receiver = receiver; probeFrames += 1; probeSamples = receiver.consumedEnd
            try await socket.send(WireMessage("probe.ack", body: ["stream_id": String(receiver.streamID), "consumed_end": String(receiver.consumedEnd)]))
            return
        }
        if MediaMessage.isMedia(data) {
            guard phase == .authenticated, receiver == nil else { throw TransportError.authenticationFailed }
            let message = try MediaMessage.decode(data)
            if case .start(let streams) = message.body {
                guard declinedSession == nil, media == nil || media?.closed == true else { throw TransportError.busy }
                if message.version == 5 {
                    guard negotiatedMediaVersions.contains(5),
                          negotiatedFeatures.isSuperset(of: ["origin1", "commit1"]) else {
                        try await declineMedia(message.sessionID, reason: "两端未协商成功 v5 双向字幕，请升级后重新连接", socket: socket); return
                    }
                } else {
                    guard negotiatedMediaVersions.contains(4) else {
                        try await declineMedia(message.sessionID, reason: "两端没有兼容的媒体版本", socket: socket); return
                    }
                }
                guard let reserveModel, let transcribeAudio, let releaseModel else {
                    try await declineMedia(message.sessionID, reason: "请先在手机加载模型", socket: socket); return
                }
                let model: String
                do { model = try reserveModel() }
                catch {
                    try await declineMedia(message.sessionID, reason: "请在手机前台加载模型并结束当前操作", socket: socket); return
                }
                if message.version == 4, !model.hasSuffix(".en") {
                    releaseModel()
                    try await declineMedia(message.sessionID, reason: "旧版 Mac 仅支持英语模型，请切换为 base.en / small.en / medium.en", socket: socket)
                    return
                }
                let allowed = modelLanguages?(model) ?? ["en"]
                if let unsupported = streams.first(where: { !allowed.contains($0.recognitionLanguage) }) {
                    releaseModel()
                    try await declineMedia(message.sessionID,
                        reason: "当前模型不支持 \(unsupported.recognitionLanguage) 识别，请加载多语模型", socket: socket)
                    return
                }
                do {
                    // A translation that started before this media session may still be
                    // running. Let it finish and return to the Mac; the reset generation
                    // keeps its result out of the new phone timeline. Cancelling here would
                    // turn an ordinary Start into a spurious translation failure.
                    pendingLive?.expiry?.cancel(); pendingLive = nil; committedBatches.removeAll()
                    captionFeed.reset(); translationCache.removeAll()
                    mediaStatistics = MediaStatistics(segmentation: segmentation, livePreview: livePreview)
                    media = try MediaReceiver(id: message.sessionID, streams: streams, socket: socket, version: message.version,
                        transcribe: transcribeAudio, streaming: transcribeStreamingAudio, release: releaseModel,
                        onStatus: { [weak self] status, active in
                            guard let self, self.media?.id == message.sessionID else { return }
                            self.status = status; self.mediaActive = active
                        }, segmentation: segmentation, livePreview: livePreview, onStatistics: { [weak self] statistics in
                            guard let self, self.media?.id == message.sessionID else { return }
                            self.mediaStatistics = statistics
                        }, onCaption: { [weak self] caption, source in
                            guard let self, self.media?.id == message.sessionID else { return }
                            self.captionFeed.record(caption, source: source,
                                                    originMicros: self.media?.origin(for: source))
                        })
                    media?.setThermalConstrained(thermalConstrained)
                    let body: MediaMessage.Body
                    if message.version == 5 {
                        let ready = streams.map {
                            ReadyStream(id: $0.id, source: $0.source, asr: $0.recognitionLanguage, target: $0.translationTarget,
                                        translation: translationState?($0.recognitionLanguage, $0.translationTarget) ?? "unknown")
                        }
                        body = .readyStreams(model: model, capacity: 32000, streams: ready)
                    } else {
                        body = .ready(model: model, language: "en", capacity: 32000)
                    }
                    try await socket.send(MediaMessage(sessionID: message.sessionID, body: body, version: message.version).encoded(), binary: false)
                    mediaActive = true
                    status = message.version == 5 ? "正在接收 Mac 双路音频（系统 en → zh-Hans，麦克风 zh → en）" : "正在接收 Mac 音频并转录（英语）"
                } catch {
                    if let media, media.id == message.sessionID { media.cancel() } else { releaseModel() }
                    throw error
                }
            } else if declinedSession == message.sessionID, case .stop = message.body {
                declinedSession = nil
                try await socket.send(MediaMessage(sessionID: message.sessionID, body: .stopped).encoded(), binary: false)
            } else {
                guard let media else { throw TransportError.invalidMessage }
                try await media.receive(message)
            }
            return
        }
        let m = try WireMessage.decode(data)
        switch m.type {
        case "pair.accepted":
            guard phase == .pairing, m.replyTo == awaiting, let offer, let identity else { throw TransportError.authenticationFailed }
            let pair = TrustedPeer(id: try m.uuid("pair_id"), localId: identity.deviceId, remoteId: offer.macId,
                remotePin: offer.certificateSha256, key: try m.bytes("pair_key"), name: offer.host, host: offer.host, port: offer.port)
            self.pair = pair; self.offer = nil; phase = .confirming; setDeadline(10)
            let confirm = WireMessage("pair.confirm", body: ["pair_id": pair.id.text], replyTo: m.messageId)
            awaiting = confirm.messageId; try await socket.send(confirm)
        case "pair.confirmed":
            guard phase == .confirming, m.replyTo == awaiting, let pair, try m.uuid("pair_id") == pair.id else { throw TransportError.authenticationFailed }
            try store.savePeer(pair); refresh(); try await hello(socket)
        case "auth.challenge":
            guard phase == .hello, m.replyTo == awaiting, let pair, try m.required("expires_in_ms") == "10000" else { throw TransportError.authenticationFailed }
            let id = try m.uuid("challenge_id"), server = try m.bytes("server_nonce")
            let transcript = try AuthProof.transcript(purpose: .media, pairID: pair.id, initiator: pair.localId, responder: pair.remoteId,
                challengeID: id, clientNonce: nonce, serverNonce: server, role: .server)
            guard AuthProof.verify(try m.bytes("server_proof"), transcript: transcript, key: pair.key) else { throw TransportError.authenticationFailed }
            let proof = try AuthChallenge.proof(key: pair.key, pairId: pair.id, initiator: pair.localId, responder: pair.remoteId,
                challengeId: id, clientNonce: nonce, serverNonce: server, role: .client)
            phase = .proof
            let answer = WireMessage("auth.proof", body: ["challenge_id": id.text, "client_proof": proof.base64URL], replyTo: m.messageId)
            awaiting = answer.messageId; try await socket.send(answer)
        case "auth.ok":
            guard phase == .proof, m.replyTo == awaiting, let pair else { throw TransportError.authenticationFailed }
            _ = try m.uuid("connection_id")
            let destination = try pendingEndpoint ?? PeerEndpoint(host: pair.host, port: pair.port)
            self.pair = try store.updateEndpoint(of: pair, to: destination)
            pendingEndpoint = nil; refresh()
            if let text = m.body["media_versions"] {
                let values = text.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                guard !values.isEmpty, values.allSatisfy({ $0 == 4 || $0 == 5 }) else { throw TransportError.invalidMessage }
                negotiatedMediaVersions = Set(values)
            } else { negotiatedMediaVersions = [4] }
            negotiatedFeatures = Set((m.body["caption_features"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
                .intersection(["origin1", "commit1"])
            phase = .authenticated; nonce = Data(); awaiting = nil; deadlineTask?.cancel(); deadlineTask = nil
            let recovered = reconnecting
            cancelReconnect()
            connected = true; connecting = false
            status = recovered ? "已重新连接 Mac；上一段录音已停止，请在 Mac 点击 Start 开始新会话。" : "已连接 Mac；加载模型后可在 Mac 开始识别"
        case "translate.request":
            guard phase == .authenticated else { throw TransportError.authenticationFailed }
            if m.body["scope"] != nil {
                try await receiveBilingualRequest(m, socket: socket)
                return
            }
            let original = try m.required("original"), source = try m.required("source"), target = try m.required("target")
            try PhoneTranslation.validate(text: original, source: source, target: target)
            guard translationTask == nil, let translateText else {
                try await socket.send(WireMessage("translate.error", body: ["reason": "translation_unavailable"], replyTo: m.messageId)); return
            }
            // Never await translation in the socket receive loop: PCM and ACK must keep flowing.
            let displayGeneration = captionFeed.generation
            let audioSource = m.body["audio_source"].flatMap(AudioSource.init(rawValue:))
            let captionID = m.body["caption_id"].flatMap(UUID.init(uuidString:))
            guard m.body["audio_source"] == nil || audioSource != nil,
                  m.body["caption_id"] == nil || captionID != nil else { throw TransportError.invalidMessage }
            let pieces = CaptionPunctuation.split(original, maximumParts: 32)
            let associations = captionFeed.translationAssociations(for: pieces, audioSource: audioSource, captionID: captionID)
            translationRequestID = m.messageId
            translationTask = Task { [weak self, weak socket] in
                guard let self else { return }
                defer {
                    if self.translationRequestID == m.messageId {
                        self.translationDeadlineTask?.cancel(); self.translationDeadlineTask = nil
                        self.translationTask = nil; self.translationRequestID = nil
                    }
                }
                // Disconnect can release the socket before this Task even starts.
                // Still run the cleanup above so the next connection can translate.
                guard let socket else { return }
                do {
                    var parts: [PhoneTranslation] = []
                    // Shared punctuation boundaries give the phone exact bilingual
                    // pairs. Reuse finished clauses when a growing Mac draft returns.
                    for piece in pieces {
                        try Task.checkCancellation()
                        let value: PhoneTranslation
                        if let cached = self.translationCache.last(where: { $0.original == piece.text && $0.source == source && $0.target == target }) {
                            value = cached
                        } else {
                            let text = try await translateText(piece.text, source, target)
                            try Task.checkCancellation()
                            guard !text.isEmpty, text.utf8.count <= 4096 else { throw TransportError.notReady }
                            value = PhoneTranslation(original: piece.text, translated: text, source: source, target: target)
                            if self.captionFeed.generation == displayGeneration {
                                self.translationCache.append(value)
                                if self.translationCache.count > 48 { self.translationCache.removeFirst(self.translationCache.count - 48) }
                            }
                        }
                        guard self.socket === socket, self.connected else { throw TransportError.disconnected }
                        parts.append(value)
                        // A media Start between request and reply retires the old display
                        // generation. Return the verified result to the Mac, but never write
                        // it into the new phone timeline.
                        if self.captionFeed.generation == displayGeneration {
                            self.captionFeed.record(parts, generation: displayGeneration, audioSource: audioSource, captionID: captionID, associations: associations)
                        }
                    }
                    let translated = parts.map(\.translated).reduce("", CaptionPunctuation.join)
                    guard !translated.isEmpty, translated.utf8.count <= 4096 else { throw TransportError.notReady }
                    try await socket.send(WireMessage("translate.result", body: ["original": original, "translated": translated,
                        "source": source, "target": target], replyTo: m.messageId))
                } catch {
                    if self.socket === socket, self.connected {
                        try? await socket.send(WireMessage("translate.error", body: ["reason": "translation_failed"], replyTo: m.messageId))
                    }
                }
            }
            // Leave time to reply before the Mac's 60-second deadline. This also
            // cancels a language-pack preparation wait through PhoneTranslator.
            translationDeadlineTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(55)) } catch { return }
                guard let self, self.translationRequestID == m.messageId else { return }
                self.translationTask?.cancel()
            }
        case "translate.commit":
            guard phase == .authenticated else { throw TransportError.authenticationFailed }
            try await commitBilingual(m, socket: socket)
        case "translate.discard":
            guard phase == .authenticated else { throw TransportError.authenticationFailed }
            guard let batch = m.body["batch_id"], m.replyTo == pendingLive?.requestID,
                  batch == pendingLive?.batchID else { return }
            pendingLive?.expiry?.cancel(); pendingLive = nil
        case "probe.start":
            guard phase == .authenticated, receiver == nil, media == nil || media?.closed == true, let stream = UInt32(try m.required("stream_id")), stream > 0 else { throw TransportError.invalidMessage }
            receiver = try ReceiveWindow(streamID: stream, capacity: 3200); probeFrames = 0; probeSamples = 0
            status = "正在校验合成 PCM…"
            try await socket.send(WireMessage("probe.ready", body: ["stream_id": String(stream)], replyTo: m.messageId))
        case "probe.stop":
            guard phase == .authenticated, var receiver, try m.required("stream_id") == String(receiver.streamID),
                  try m.required("last_end") == String(receiver.consumedEnd), probeFrames == 50, probeSamples == 80000 else { throw TransportError.invalidMessage }
            try receiver.end(lastSequence: 49, lastEnd: 80000); self.receiver = nil
            status = "合成 PCM 测试通过：50 帧 / 80000 样本"
        default: throw TransportError.invalidMessage
        }
    }
    private func bilingualError(_ request: WireMessage, reason: String, socket: WebSocketPeer) async throws {
        try await socket.send(WireMessage("translate.error", body: ["reason": reason], replyTo: request.messageId))
    }
    private func receiveBilingualRequest(_ m: WireMessage, socket: WebSocketPeer) async throws {
        guard negotiatedMediaVersions.contains(5), negotiatedFeatures.contains("commit1") else {
            try await bilingualError(m, reason: "v5_unavailable", socket: socket); return
        }
        guard translationTask == nil, translationRequestID == nil else {
            try await bilingualError(m, reason: "translation_busy", socket: socket); return
        }
        guard let original = m.body["original"], let source = m.body["source"], let target = m.body["target"],
              let scope = TranslationScope(rawValue: m.body["scope"] ?? ""),
              let audioSource = AudioSource(rawValue: m.body["audio_source"] ?? ""),
              let captionID = UUID(uuidString: m.body["caption_id"] ?? ""),
              let streamID = UInt32(m.body["stream_id"] ?? ""),
              let revision = Int(m.body["bubble_revision"] ?? ""),
              let epoch = UInt64(m.body["policy_epoch"] ?? ""),
              let batchID = m.body["batch_id"], !batchID.isEmpty, batchID.utf8.count <= 128,
              (try? PhoneTranslation.validate(text: original, source: source, target: target)) != nil,
              (1...4096).contains(revision) else {
            try await bilingualError(m, reason: "identity_mismatch", socket: socket); return
        }
        let mediaSessionID = UUID(uuidString: m.body["media_session_id"] ?? "")
        let spansText = m.body["spans"] ?? ""
        var spans: [TranslationSpan] = []
        if scope == .live {
            guard mediaSessionID != nil, streamID > 0, let decoded = try? TranslationSpan.decodeList(spansText) else {
                try await bilingualError(m, reason: "identity_mismatch", socket: socket); return
            }
            spans = decoded
        } else {
            guard spansText.isEmpty, mediaSessionID == nil else {
                try await bilingualError(m, reason: "identity_mismatch", socket: socket); return
            }
        }
        let pieces = CaptionPunctuation.split(original, maximumParts: 32)
        if scope == .live {
            guard pieces.count == spans.count else {
                try await bilingualError(m, reason: "span_mismatch", socket: socket); return
            }
            let bytes = Array(original.utf8)
            for (piece, span) in zip(pieces, spans) {
                guard span.pieceEnd <= bytes.count,
                      let text = String(bytes: bytes[span.pieceStart..<span.pieceEnd], encoding: .utf8),
                      text == piece.text else {
                    try await bilingualError(m, reason: "span_mismatch", socket: socket); return
                }
            }
        }
        guard let translateText else {
            try await bilingualError(m, reason: "translation_unavailable", socket: socket); return
        }
        let displayGeneration = captionFeed.generation
        let requestID = m.messageId
        @MainActor func finish(_ parts: [PhoneTranslation]) async throws {
            if scope == .live, let mediaSessionID {
                pendingLive?.expiry?.cancel()
                var pending = PendingLiveBatch(requestID: requestID, batchID: batchID, audioSource: audioSource,
                    captionID: captionID, mediaSessionID: mediaSessionID, streamID: streamID,
                    bubbleRevision: revision, policyEpoch: epoch, generation: displayGeneration,
                    parts: parts, spans: spans, expiry: nil)
                pending.expiry = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                    guard let self, self.pendingLive?.batchID == batchID, self.pendingLive?.requestID == requestID else { return }
                    self.pendingLive?.expiry?.cancel(); self.pendingLive = nil
                }
                pendingLive = pending
            }
            var body = m.body
            body["translated"] = parts.map(\.translated).reduce("", CaptionPunctuation.join)
            guard let translated = body["translated"], !translated.isEmpty, translated.utf8.count <= 4096 else {
                throw TransportError.notReady
            }
            try await socket.send(WireMessage("translate.result", body: body, replyTo: requestID))
        }
        translationRequestID = requestID
        translationTask = Task { [weak self, weak socket] in
            guard let self else { return }
            defer {
                if self.translationRequestID == requestID {
                    self.translationDeadlineTask?.cancel(); self.translationDeadlineTask = nil
                    self.translationTask = nil; self.translationRequestID = nil
                }
            }
            guard let socket else { return }
            do {
                var parts: [PhoneTranslation] = []
                for piece in pieces {
                    try Task.checkCancellation()
                    let cached = self.translationCache.last {
                        $0.original == piece.text && $0.source == source && $0.target == target
                    }
                    let value: PhoneTranslation
                    if let cached { value = cached }
                    else {
                        let text = try await translateText(piece.text, source, target)
                        try Task.checkCancellation()
                        guard !text.isEmpty else { throw TransportError.notReady }
                        guard text.utf8.count <= 4096 else {
                            try await self.bilingualError(m, reason: "too_large", socket: socket); return
                        }
                        value = PhoneTranslation(original: piece.text, translated: text, source: source, target: target)
                        if self.captionFeed.generation == displayGeneration {
                            self.translationCache.append(value)
                            if self.translationCache.count > 48 { self.translationCache.removeFirst(self.translationCache.count - 48) }
                        }
                    }
                    guard self.socket === socket, self.connected else { throw TransportError.disconnected }
                    parts.append(value)
                }
                try await finish(parts)
            } catch {
                if self.pendingLive?.requestID == requestID {
                    self.pendingLive?.expiry?.cancel(); self.pendingLive = nil
                }
                if self.socket === socket, self.connected {
                    try? await self.bilingualError(m, reason: "translation_failed", socket: socket)
                }
            }
        }
        translationDeadlineTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(55)) } catch { return }
            guard let self, self.translationRequestID == requestID else { return }
            self.translationTask?.cancel()
        }
    }
    private func commitBilingual(_ m: WireMessage, socket: WebSocketPeer) async throws {
        guard let batch = m.body["batch_id"], let requestID = m.replyTo, !batch.isEmpty else {
            throw TransportError.invalidMessage
        }
        if committedBatches.contains(batch) {
            try await socket.send(WireMessage("translate.committed",
                body: ["request_id": requestID.uuidString, "batch_id": batch], replyTo: m.messageId))
            return
        }
        guard let pending = pendingLive, pending.batchID == batch, pending.requestID == requestID,
              m.body["media_session_id"] == pending.mediaSessionID.uuidString,
              m.body["stream_id"] == String(pending.streamID),
              m.body["bubble_revision"] == String(pending.bubbleRevision),
              m.body["policy_epoch"] == String(pending.policyEpoch),
              m.body["caption_id"] == pending.captionID.uuidString else { return }
        pending.expiry?.cancel()
        guard pending.generation == captionFeed.generation, media?.id == pending.mediaSessionID else {
            pendingLive = nil; return
        }
        let written = captionFeed.record(pending.parts, generation: pending.generation,
            audioSource: pending.audioSource, captionID: pending.captionID, spans: pending.spans)
        pendingLive = nil
        guard written else { return }
        committedBatches.append(batch)
        if committedBatches.count > 32 { committedBatches.removeFirst(committedBatches.count - 32) }
        try await socket.send(WireMessage("translate.committed",
            body: ["request_id": requestID.uuidString, "batch_id": batch], replyTo: m.messageId))
    }
    private func declineMedia(_ id: UUID, reason: String, socket: WebSocketPeer) async throws {
        status = reason; mediaActive = false; declinedSession = id
        try await socket.send(MediaMessage(sessionID: id, body: .stop(reason: reason)).encoded(), binary: false)
    }
    private func setDeadline(_ seconds: Int) {
        deadlineTask?.cancel()
        deadlineTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.socket?.close(reason: "配对或认证超时，请重试")
        }
    }
    private func cancelReconnect() {
        reconnectGeneration = UUID(); reconnectTask?.cancel(); reconnectTask = nil; reconnecting = false; reconnectPeerID = nil
    }
    private func scheduleReconnect(_ peer: TrustedPeer, reason: String) {
        guard automaticReconnectEnabled, foreground, reconnectAttempt < retryDelays.count else {
            cancelReconnect()
            if automaticReconnectEnabled, foreground { status = "重连已达上限，请检查网络后手动连接。" }
            return
        }
        let delay = retryDelays[reconnectAttempt]
        reconnectAttempt += 1; reconnecting = true; reconnectPeerID = peer.id
        let token = UUID(); reconnectGeneration = token
        status = "连接中断，正在等待第 \(reconnectAttempt)/\(retryDelays.count) 次重连；上一段录音已停止。\(reason)"
        reconnectTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.reconnectGeneration == token, self.foreground, self.automaticReconnectEnabled else { return }
            self.reconnectTask = nil
            self.connectAttempt(peer)
        }
    }
    public func disconnect() {
        cancelReconnect(); socket?.close(); clear(); status = "已断开连接"
    }
    private func cancelTranslation() {
        translationDeadlineTask?.cancel(); translationDeadlineTask = nil
        translationTask?.cancel()
        // Keep the slot reserved until the old task unwinds. Cancelling a Task
        // does not prove that its underlying translation operation has stopped.
    }
    private func clear() {
        pendingLive?.expiry?.cancel(); pendingLive = nil; committedBatches.removeAll()
        captionFeed.reset(); translationCache.removeAll()
        cancelTranslation()
        media?.cancel(); media = nil; mediaActive = false; declinedSession = nil
        mediaStatistics = nil
        deadlineTask?.cancel(); deadlineTask = nil; socket = nil; connected = false; connecting = false; phase = .idle
        pair = nil; pendingEndpoint = nil; offer = nil; nonce = Data(); awaiting = nil; receiver = nil
    }
    public func revoke(_ id: UUID) {
        if pair?.id == id || reconnectPeerID == id { disconnect() }
        do { try store.revoke(id); refresh() } catch { status = error.localizedDescription }
    }
}
