import Foundation
import Combine
import Network
import WhisperLANCore

@MainActor public final class LANHub: ObservableObject {
    @Published public private(set) var status = "局域网服务未启动"
    @Published public private(set) var running = false
    @Published public private(set) var pairingText = ""
    @Published public private(set) var pendingName: String?
    @Published public private(set) var connectedName: String?
    @Published public private(set) var peers: [TrustedPeer] = []
    @Published public private(set) var probeFrames = 0
    @Published public private(set) var probing = false
    public private(set) var media: MediaSender?
    @Published public private(set) var translationStatus = "翻译由已连接的 iPhone 本地处理"
    /// Capability offer used by fixtures to emulate an older Mac.
    public var versionOffer: Set<Int> = [4, 5]
    public var featureOffer: Set<String> = ["origin1", "commit1"]
    private var translationRequest: WireMessage?
    private var translationReply: Result<PhoneTranslation, Error>?
    private var bilingualRequest: WireMessage?
    private var bilingualPayload: BilingualTranslationRequest?
    private var bilingualReply: Result<PhoneTranslation, Error>?
    private var commitReply: (replyTo: UUID, batchID: String)?
    private var commitRequestID: UUID?
    public func translate(text: String, source: String, target: String, audioSource: AudioSource? = nil, captionID: UUID? = nil) async throws -> PhoneTranslation {
        try PhoneTranslation.validate(text: text, source: source, target: target)
        guard translationRequest == nil, let socket = contexts.values.first(where: { $0.phase == .authenticated })?.socket else {
            throw TransportError.notReady
        }
        var body = ["original": text, "source": source, "target": target]
        body["audio_source"] = audioSource?.rawValue
        body["caption_id"] = captionID?.uuidString
        let request = WireMessage("translate.request", body: body)
        translationRequest = request; translationReply = nil
        defer { translationRequest = nil; translationReply = nil }
        translationStatus = "iPhone 正在本地翻译…"
        do {
            try await socket.send(request)
            let deadline = ContinuousClock.now + .seconds(60)
            while translationReply == nil {
                try Task.checkCancellation()
                guard !socket.closed else { throw TransportError.disconnected }
                guard ContinuousClock.now < deadline else { throw TransportError.timeout }
                try await Task.sleep(for: .milliseconds(20))
            }
            let result = try translationReply!.get()
            translationStatus = "译文已由 iPhone 返回"
            return result
        } catch {
            translationStatus = "手机翻译暂不可用，请检查手机语言包或连接；原文继续显示。"
            throw error
        }
    }
    /// v5 translation with full identity. The caller must confirm a live result
    /// before the phone is allowed to show it.
    public func translateBilingual(_ payload: BilingualTranslationRequest) async throws -> BilingualTranslationReceipt {
        try payload.validate()
        guard translationRequest == nil, bilingualRequest == nil,
              let socket = contexts.values.first(where: { $0.phase == .authenticated })?.socket else {
            throw TransportError.notReady
        }
        let request = WireMessage("translate.request", body: try payload.encodedBody())
        bilingualRequest = request; bilingualPayload = payload; bilingualReply = nil
        defer { bilingualRequest = nil; bilingualPayload = nil; bilingualReply = nil }
        translationStatus = payload.scope == .live ? "iPhone 正在准备本批译文…" : "iPhone 正在补译历史条目…"
        do {
            try await socket.send(request)
            let deadline = ContinuousClock.now + .seconds(60)
            while bilingualReply == nil {
                try Task.checkCancellation()
                guard !socket.closed else { throw TransportError.disconnected }
                guard ContinuousClock.now < deadline else { throw TransportError.timeout }
                try await Task.sleep(for: .milliseconds(20))
            }
            let result = try bilingualReply!.get()
            return BilingualTranslationReceipt(translation: result, requestID: request.messageId, request: payload)
        } catch {
            translationStatus = "手机翻译暂不可用，原文继续显示；可稍后手动补译。"
            throw error
        }
    }
    /// Confirms a live batch. One retry resends only the confirmation, never the translation.
    public func confirmBilingual(_ receipt: BilingualTranslationReceipt) async -> Bool {
        guard receipt.request.scope == .live,
              let socket = contexts.values.first(where: { $0.phase == .authenticated })?.socket else { return false }
        for _ in 0..<2 {
            guard !socket.closed else { return false }
            let message = WireMessage("translate.commit", body: [
                "batch_id": receipt.request.batchID,
                "media_session_id": receipt.request.mediaSessionID?.uuidString ?? "",
                "stream_id": String(receipt.request.streamID),
                "bubble_revision": String(receipt.request.bubbleRevision),
                "policy_epoch": String(receipt.request.policyEpoch),
                "caption_id": receipt.request.captionID.uuidString
            ], replyTo: receipt.requestID)
            commitReply = nil; commitRequestID = receipt.requestID
            do { try await socket.send(message) } catch { return false }
            let deadline = ContinuousClock.now + .seconds(1)
            while commitReply == nil {
                guard !socket.closed else { return false }
                guard ContinuousClock.now < deadline else { break }
                try? await Task.sleep(for: .milliseconds(20))
            }
            if let reply = commitReply, reply.replyTo == message.messageId, reply.batchID == receipt.request.batchID {
                translationStatus = "手机已显示本批译文"
                return true
            }
        }
        translationStatus = "手机同步待确认：原文和已验证译文保留在 Mac"
        return false
    }
    public func discardBilingual(_ receipt: BilingualTranslationReceipt, reason: String = "stale") async {
        guard let socket = contexts.values.first(where: { $0.phase == .authenticated })?.socket else { return }
        let message = WireMessage("translate.discard", body: ["batch_id": receipt.request.batchID,
            "media_session_id": receipt.request.mediaSessionID?.uuidString ?? "",
            "reason": String(reason.prefix(64))], replyTo: receipt.requestID)
        try? await socket.send(message)
    }
    private let store: IdentityStore
    private var identity: DeviceIdentity?
    public var discoveryName: String { identity.map { "WhisperCaption " + String($0.deviceId.uuidString.prefix(8)) } ?? "" }
    private var listener: NWListener?
    private var host = ""
    private var window: PairingWindow?
    private var windowTask: Task<Void, Never>?
    private var pendingID: UUID?
    private var contexts: [UUID: Context] = [:]
    private var arrivals: [TimeInterval] = []
    private var probeTask: Task<Void, Never>?
    private var stream: UInt32 = 0
    private var ack: UInt64 = 0
    private var sent: UInt64 = 0
    private var probeReady = false
    private enum Phase { case initial, approval, confirming, paired, challenge, authenticated }
    private final class Context {
        let socket: WebSocketPeer
        var phase: Phase = .initial
        var mediaVersions: Set<Int> = [4]
        var captionFeatures: Set<String> = []
        var pair: TrustedPeer?
        var challenge: AuthChallenge?
        var request: WireMessage?
        var deadline: TimeInterval = ProcessInfo.processInfo.systemUptime + 10
        var watchdog: Task<Void, Never>?
        var budgetStart = ProcessInfo.processInfo.systemUptime
        var messages = 0
        init(_ socket: WebSocketPeer) { self.socket = socket }
    }
    public init(store: IdentityStore = IdentityStore()) { self.store = store }
    public func start(host: String, port: UInt16 = 49173) {
        guard listener == nil else { return }
        do {
            guard !host.isEmpty, host.utf8.count <= 253, !host.contains(where: { $0.isWhitespace || "/?#@".contains($0) }) else { throw TransportError.invalidMessage }
            self.host = host
            let identity = try store.loadOrCreate(); self.identity = identity; peers = try store.peers()
            let listener = try NWListener(using: WebSocketPeer.parameters(identity: identity), on: port == 0 ? .any : NWEndpoint.Port(rawValue: port)!)
            self.listener = listener
            listener.service = .init(name: discoveryName, type: DiscoveredMac.serviceType)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                Task { @MainActor [weak self, weak listener] in
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready: self.running = true; self.status = "WSS 已启动 · 端口 \(listener.port?.rawValue ?? 0)"
                    case .failed: self.stop(); self.status = "局域网监听失败"
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                Task { @MainActor [weak self] in self?.accept(connection) }
            }
            listener.start(queue: DispatchQueue(label: "WhisperLAN.listener"))
            status = "正在启动安全服务…"
        } catch { status = error.localizedDescription }
    }
    public func stop() {
        listener?.cancel(); listener = nil; running = false; cancelPairing(); stopProbe()
        for context in Array(contexts.values) { context.socket.close() }
        contexts.removeAll(); connectedName = nil; status = "局域网服务已停止"
    }
    public func beginPairing() {
        guard running, let identity, let port = listener?.port?.rawValue else { return }
        cancelPairing()
        do {
            let offer = PairingOffer(macId: identity.deviceId, host: host, port: port, pin: identity.pin, secret: try SecureRandom.bytes())
            window = PairingWindow(offer: offer); pairingText = try offer.text()
            status = "配对窗口开启，120 秒内在手机粘贴文本"
            windowTask = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(120)) } catch { return }
                self?.cancelPairing()
            }
        } catch { status = error.localizedDescription }
    }
    public func cancelPairing() {
        windowTask?.cancel(); windowTask = nil; window = nil; pairingText = ""
        if let id = pendingID { contexts[id]?.socket.close(reason: "配对已取消或过期") }
        pendingID = nil; pendingName = nil
    }
    public func approve() async {
        guard let id = pendingID, let context = contexts[id], let request = context.request,
              context.phase == .approval, let identity else { return }
        do {
            guard var window else { throw TransportError.pairingExpired }
            try window.consume(id: request.uuid("pairing_id"), secret: request.bytes("pairing_secret"))
            self.window = nil; pairingText = ""; windowTask?.cancel(); windowTask = nil
            pendingID = nil; pendingName = nil
            let pair = TrustedPeer(id: UUID(), localId: identity.deviceId, remoteId: try request.uuid("phone_id"),
                remotePin: try request.required("phone_certificate_sha256"), key: try SecureRandom.bytes(),
                name: try request.required("display_name"), host: "", port: 0)
            context.pair = pair; context.phase = .confirming; context.deadline = ProcessInfo.processInfo.systemUptime + 10
            try await context.socket.send(WireMessage("pair.accepted", body: ["pair_id": pair.id.text, "pair_key": pair.key.base64URL], replyTo: request.messageId))
            context.request = nil
        } catch { context.socket.close(reason: "配对失败") }
    }
    public func reject() { cancelPairing() }
    public func revoke(_ id: UUID) {
        do {
            try store.revoke(id); peers = try store.peers()
            for context in Array(contexts.values) where context.pair?.id == id { context.socket.close(reason: "配对已撤销") }
        } catch { status = error.localizedDescription }
    }
    private func accept(_ connection: NWConnection) {
        let now = ProcessInfo.processInfo.systemUptime
        arrivals.removeAll { now - $0 > 10 }
        guard running, arrivals.count < 8, contexts.count < 5,
              contexts.values.filter({ $0.phase != .authenticated }).count < 4 else { connection.cancel(); return }
        arrivals.append(now)
        let socket = WebSocketPeer(connection: connection)
        // The single retained wrapper owns all callbacks and cancellation.
        let actual = Context(socket)
        contexts[socket.id] = actual
        socket.onMessage = { [weak self, weak actual] data, binary in
            guard let self, let actual else { throw TransportError.disconnected }
            try await self.receive(data, binary: binary, context: actual)
        }
        socket.onClose = { [weak self] reason in self?.closed(socket.id, reason: reason) }
        actual.watchdog = Task { [weak self, weak actual] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
                guard let self, let actual, self.contexts[socket.id] != nil else { break }
                if actual.phase != .authenticated && ProcessInfo.processInfo.systemUptime >= actual.deadline {
                    actual.socket.close(reason: "认证或配对超时"); break
                }
            }
        }
        socket.start()
    }
    private func receive(_ data: Data, binary: Bool, context c: Context) async throws {
        guard !binary else { throw TransportError.authenticationFailed }
        let now = ProcessInfo.processInfo.systemUptime
        if now - c.budgetStart >= 1 { c.budgetStart = now; c.messages = 0 }
        c.messages += 1
        guard c.messages <= 64, c.phase == .authenticated || now < c.deadline else { throw TransportError.authenticationFailed }
        if MediaMessage.isMedia(data) {
            guard c.phase == .authenticated, let media else { throw TransportError.authenticationFailed }
            try media.receive(MediaMessage.decode(data)); return
        }
        let m = try WireMessage.decode(data)
        switch m.type {
        case "pair.request":
            guard c.phase == .initial, pendingID == nil, let window, let identity else { throw TransportError.authenticationFailed }
            try window.validate(id: m.uuid("pairing_id"), secret: m.bytes("pairing_secret"))
            guard CertificatePin.isValid(try m.required("phone_certificate_sha256")), try m.uuid("phone_id") != identity.deviceId,
                  try m.required("display_name").count <= 64 else { throw TransportError.invalidMessage }
            c.phase = .approval; c.request = m; c.deadline = now + 120
            pendingID = c.socket.id; pendingName = try m.required("display_name"); status = "请核对并允许待配对手机"
        case "pair.confirm":
            guard c.phase == .confirming, let pair = c.pair, try m.uuid("pair_id") == pair.id else { throw TransportError.authenticationFailed }
            try store.savePeer(pair); peers = try store.peers(); c.phase = .paired; c.deadline = now + 10
            try await c.socket.send(WireMessage("pair.confirmed", body: ["pair_id": pair.id.text], replyTo: m.messageId))
        case "auth.hello":
            guard c.phase == .initial || c.phase == .paired,
                  let pair = try store.peers().first(where: { $0.id == (try? m.uuid("pair_id")) }),
                  try m.uuid("initiator_id") == pair.remoteId, try m.uuid("responder_id") == pair.localId,
                  try m.required("purpose") == "media" else { throw TransportError.authenticationFailed }
            let challenge = try AuthChallenge(connectionId: c.socket.id, pair: pair, initiator: pair.remoteId,
                responder: pair.localId, clientNonce: m.bytes("client_nonce"))
            if let text = m.body["media_versions"] {
                let offered = Self.versionSet(text)
                guard !offered.isEmpty else { throw TransportError.invalidMessage }
                c.mediaVersions = offered.intersection(versionOffer)
                guard !c.mediaVersions.isEmpty else { throw TransportError.authenticationFailed }
            } else { c.mediaVersions = [4] }
            if let text = m.body["caption_features"] {
                let offered = Self.featureSet(text)
                guard !offered.isEmpty else { throw TransportError.invalidMessage }
                c.captionFeatures = offered.intersection(featureOffer)
            }
            c.pair = pair; c.challenge = challenge; c.phase = .challenge; c.deadline = now + 10
            try await c.socket.send(WireMessage("auth.challenge", body: ["server_nonce": challenge.serverNonce.base64URL,
                "challenge_id": challenge.id.text, "expires_in_ms": "10000", "server_proof": try challenge.proof(role: .server).base64URL], replyTo: m.messageId))
        case "auth.proof":
            guard c.phase == .challenge, var challenge = c.challenge, try m.uuid("challenge_id") == challenge.id,
                  !contexts.values.contains(where: { $0.phase == .authenticated }) else { throw TransportError.authenticationFailed }
            c.challenge = nil
            try challenge.verifyClient(m.bytes("client_proof"), on: c.socket.id)
            c.phase = .authenticated; c.watchdog?.cancel(); connectedName = c.pair?.name
            status = c.mediaVersions.contains(5) ? "手机已通过双向认证 · 支持 v5 双向字幕" : "手机已通过双向认证 · 仅 v4 英语模式"
            var body = ["connection_id": c.socket.id.text,
                        "media_versions": c.mediaVersions.sorted().map(String.init).joined(separator: ",")]
            if !c.captionFeatures.isEmpty { body["caption_features"] = c.captionFeatures.sorted().joined(separator: ",") }
            try await c.socket.send(WireMessage("auth.ok", body: body, replyTo: m.messageId))
        case "translate.result", "translate.error":
            guard c.phase == .authenticated else { throw TransportError.authenticationFailed }
            if let request = translationRequest, m.replyTo == request.messageId {
                guard translationReply == nil else { throw TransportError.invalidMessage }
                if m.type == "translate.error" {
                    translationReply = .failure(TransportError.notReady)
                } else {
                    guard m.body["original"] == request.body["original"], m.body["source"] == request.body["source"],
                          m.body["target"] == request.body["target"] else { throw TransportError.invalidMessage }
                    translationReply = .success(PhoneTranslation(original: try m.required("original"), translated: try m.required("translated"),
                        source: try m.required("source"), target: try m.required("target")))
                }
                return
            }
            guard let request = bilingualRequest, let payload = bilingualPayload,
                  m.replyTo == request.messageId else { return }
            guard bilingualReply == nil else { throw TransportError.invalidMessage }
            if m.type == "translate.error" {
                bilingualReply = .failure(BilingualTranslationError.rejected(m.body["reason"] ?? "translation_failed"))
                return
            }
            guard m.body["original"] == payload.text,
                  m.body["source"] == payload.source, m.body["target"] == payload.target,
                  m.body["audio_source"] == payload.audioSource.rawValue,
                  m.body["caption_id"]?.lowercased() == payload.captionID.uuidString.lowercased(),
                  m.body["media_session_id"]?.lowercased() == (payload.mediaSessionID?.uuidString.lowercased() ?? ""),
                  m.body["stream_id"] == String(payload.streamID),
                  m.body["bubble_revision"] == String(payload.bubbleRevision),
                  m.body["policy_epoch"] == String(payload.policyEpoch),
                  m.body["batch_id"] == payload.batchID,
                  m.body["scope"] == payload.scope.rawValue else { throw TransportError.invalidMessage }
            let translated = try m.required("translated")
            guard translated.utf8.count <= 4096 else { throw TransportError.invalidMessage }
            bilingualReply = .success(PhoneTranslation(original: payload.text, translated: translated,
                                                       source: payload.source, target: payload.target))
        case "translate.committed":
            guard c.phase == .authenticated, let replyTo = m.replyTo,
                  let batch = m.body["batch_id"], !batch.isEmpty,
                  let requestID = UUID(uuidString: m.body["request_id"] ?? ""),
                  requestID == commitRequestID else { throw TransportError.invalidMessage }
            commitReply = (replyTo, batch)
            commitRequestID = nil
        case "probe.ready":
            guard c.phase == .authenticated, probing, try m.required("stream_id") == String(stream), !probeReady else { throw TransportError.invalidMessage }
            probeReady = true
        case "probe.ack":
            guard c.phase == .authenticated, probing, probeReady, try m.required("stream_id") == String(stream),
                  let end = UInt64(try m.required("consumed_end")), end == sent, end == ack + 1600 else { throw TransportError.invalidMessage }
            ack = end; probeFrames += 1
        default: throw TransportError.invalidMessage
        }
    }
    private func closed(_ id: UUID, reason: String) {
        guard let c = contexts.removeValue(forKey: id) else { return }; c.watchdog?.cancel()
        if pendingID == id { pendingID = nil; pendingName = nil }
        if c.phase == .authenticated { stopProbe(); connectedName = nil; media?.fail(reason); media = nil }
        status = reason
    }
    public var supportsBilingual: Bool {
        contexts.values.contains {
            $0.phase == .authenticated && $0.mediaVersions.contains(5)
                && $0.captionFeatures.isSuperset(of: ["origin1", "commit1"])
        }
    }
    public func startMedia(microphone: Bool, bilingual: Bool = false) async throws -> MediaSender {
        guard !probing, media == nil || media?.reusable == true,
              let context = contexts.values.first(where: { $0.phase == .authenticated }) else { throw TransportError.notReady }
        let session: MediaSender
        if bilingual {
            guard context.mediaVersions.contains(5),
                  context.captionFeatures.isSuperset(of: ["origin1", "commit1"]) else { throw TransportError.notReady }
            let first = UInt32.random(in: 1..<(UInt32.max - 1))
            var streams = [MediaStream(source: .system, id: first, asr: RecognitionLanguage.english,
                                       target: RecognitionLanguage.simplifiedChinese)]
            if microphone {
                streams.append(MediaStream(source: .microphone, id: first + 1, asr: RecognitionLanguage.chinese,
                                           target: RecognitionLanguage.english))
            }
            session = MediaSender(socket: context.socket, microphone: microphone, version: 5, streams: streams)
        } else {
            session = MediaSender(socket: context.socket, microphone: microphone)
        }
        media = session
        do { try await session.start(); return session }
        catch {
            let reason = session.failure ?? "手机尚未准备好，请先在手机加载模型"
            await session.cancel(reason: reason)
            throw NSError(domain: "WhisperLAN", code: 1, userInfo: [NSLocalizedDescriptionKey: reason])
        }
    }
    private static func versionSet(_ text: String) -> Set<Int> {
        let values = text.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard !values.isEmpty, values.allSatisfy({ $0 == 4 || $0 == 5 }) else { return [] }
        return Set(values)
    }
    private static func featureSet(_ text: String) -> Set<String> {
        Set(text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
            .intersection(["origin1", "commit1"])
    }
    public func startProbe() {
        guard !probing, media == nil || media?.reusable == true, let socket = contexts.values.first(where: { $0.phase == .authenticated })?.socket else { return }
        probing = true; probeFrames = 0; ack = 0; sent = 0; probeReady = false
        stream = UInt32.random(in: 1...UInt32.max)
        let streamID = stream
        probeTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await socket.send(WireMessage("probe.start", body: ["stream_id": String(streamID)]))
                try await waitForProbe { self.probeReady }
                for sequence in 0..<50 {
                    try Task.checkCancellation()
                    let start = UInt64(sequence * 1600)
                    let samples = (0..<1600).map { i in Int16((sin(Double(Int(start) + i) * 2 * .pi * 440 / 16000) * 4000).rounded()) }
                    let frame = try PCMFrame(streamID: streamID, sequence: UInt64(sequence), startSample: start, samples: samples)
                    sent = frame.endSample
                    try await socket.send(frame.encoded(), binary: true)
                    try await waitForProbe { self.ack == frame.endSample }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try await socket.send(WireMessage("probe.stop", body: ["stream_id": String(streamID), "last_end": String(sent)]))
                status = "合成 PCM 测试完成：50 帧 / 80000 样本全部确认"
                probing = false; probeTask = nil
            } catch {
                if !Task.isCancelled { socket.close(reason: "合成 PCM 测试失败或超时") }
            }
        }
    }
    private func waitForProbe(_ predicate: () -> Bool) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while !predicate() {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw TransportError.timeout }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    private func stopProbe() { probeTask?.cancel(); probeTask = nil; probing = false; probeReady = false; stream = 0 }
}

extension UUID { var text: String { uuidString.lowercased() } }
