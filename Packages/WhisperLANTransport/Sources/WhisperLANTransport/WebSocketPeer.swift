import Foundation
import Network
import Security

@MainActor public final class WebSocketPeer {
    public enum ClosureKind { case intentional, network, security, protocolViolation, remote }
    public private(set) var closureKind: ClosureKind = .intentional
    public let id = UUID()
    public var onReady: (() -> Void)?
    public var onMessage: ((Data, Bool) async throws -> Void)?
    public var onClose: ((String) -> Void)?
    public private(set) var ready = false
    public private(set) var closed = false
    private var clientSide = false
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "WhisperLAN.websocket")
    private struct Pending {
        let data: Data
        let binary: Bool
        let continuation: CheckedContinuation<Void, any Error>
    }
    private var pending: [Pending] = []
    private var inFlight: Pending?
    private var startedSending: TimeInterval = 0
    private var lastResponse = ProcessInfo.processInfo.systemUptime
    private var timer: Task<Void, Never>?
    public init(connection: NWConnection) { self.connection = connection }
    public convenience init(host: String, port: UInt16, pin: String) throws {
        guard let port = NWEndpoint.Port(rawValue: port), CertificatePin.isValid(pin) else { throw TransportError.invalidMessage }
        let parameters = Self.parameters(pin: pin)
        let endpoint = try PeerEndpoint(host: host, port: port.rawValue)
        self.init(connection: NWConnection(to: .url(endpoint.url), using: parameters))
        clientSide = true
    }
    nonisolated public static func parameters(identity: DeviceIdentity? = nil, pin: String? = nil) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        if let identity {
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, sec_identity_create(identity.identity)!)
        }
        if let pin {
            sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, complete in
                let trust = sec_trust_copy_ref(trust).takeRetainedValue()
                guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else {
                    complete(false); return
                }
                let der = SecCertificateCopyData(leaf) as Data
                // This exception is only for the exact out-of-band pinned self-signed leaf.
                let valid = CertificatePin.validate(der, expected: pin)
                complete(valid)
            }, DispatchQueue(label: "WhisperLAN.tls.verify"))
        }
        let options = NWProtocolWebSocket.Options()
        options.maximumMessageSize = 65536; options.autoReplyPing = true
        options.setSubprotocols(["wlcap.v1"])
        if identity != nil {
            options.setClientRequestHandler(DispatchQueue(label: "WhisperLAN.websocket.handshake")) { protocols, _ in
                .init(status: protocols.contains("wlcap.v1") ? .accept : .reject, subprotocol: protocols.contains("wlcap.v1") ? "wlcap.v1" : nil)
            }
        }
        let parameters = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        parameters.includePeerToPeer = false
        return parameters
    }
    public func start() {
        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                switch state {
                case .ready:
                    if self.clientSide {
                        let metadata = self.connection.metadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                        guard metadata?.selectedSubprotocol == "wlcap.v1" else { self.close(reason: "WebSocket 子协议不匹配"); return }
                    }
                    self.ready = true; self.onReady?(); self.receive()
                case .waiting: self.close(reason: "网络不可达，请重新连接", kind: .network)
                case .failed(let error): self.close(reason: "网络连接失败：\(error.localizedDescription)", kind: Self.closureKind(for: error))
                case .cancelled: self.close(reason: "连接已关闭")
                default: break
                }
            }
        }
        connection.start(queue: queue)
        timer = Task { [weak self] in
            var ticks = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
                guard let self, !self.closed else { break }
                let now = ProcessInfo.processInfo.systemUptime
                if now - self.lastResponse > 15 || (self.inFlight != nil && now - self.startedSending > 5) {
                    self.close(reason: "网络响应超时", kind: .network); break
                }
                ticks += 1
                if ticks % 5 == 0 && self.ready { self.ping() }
            }
        }
    }
    private func receive() {
        guard !closed else { return }
        connection.receiveMessage { [weak self] data, context, complete, error in
            let opcode = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            let isBinary = opcode?.opcode == .binary
            let isText = opcode?.opcode == .text
            let isClose = opcode?.opcode == .close
            Task { @MainActor [weak self] in
                guard let self, !self.closed else { return }
                if let error { self.close(reason: "接收失败：\(error.localizedDescription)", kind: Self.closureKind(for: error)); return }
                if isClose { self.close(reason: "对端已断开", kind: .remote); return }
                guard complete else { self.close(reason: "WebSocket 消息不完整"); return }
                if isText || isBinary {
                    guard let data, data.count <= (isBinary ? 6448 : 65536) else { self.close(reason: "消息超过上限"); return }
                    self.lastResponse = ProcessInfo.processInfo.systemUptime
                    do { try await self.onMessage?(data, isBinary) }
                    catch { self.close(reason: "协议或认证失败", kind: .protocolViolation); return }
                }
                self.receive() // One outstanding receive; no unbounded AsyncStream or task backlog.
            }
        }
    }
    public func send(_ message: WireMessage) async throws { try await send(message.encoded(), binary: false) }
    public func send(_ data: Data, binary: Bool) async throws {
        guard ready, !closed else { throw TransportError.notReady }
        guard data.count <= (binary ? 6448 : 65536), pending.count < 16,
              pending.reduce(data.count, { $0 + $1.data.count }) + (inFlight?.data.count ?? 0) <= 65536 else {
            throw TransportError.busy
        }
        try await withCheckedThrowingContinuation { continuation in
            pending.append(Pending(data: data, binary: binary, continuation: continuation)); pump()
        }
    }
    private func pump() {
        guard !closed, inFlight == nil, !pending.isEmpty else { return }
        let next = pending.removeFirst(); inFlight = next; startedSending = ProcessInfo.processInfo.systemUptime
        let metadata = NWProtocolWebSocket.Metadata(opcode: next.binary ? .binary : .text)
        let context = NWConnection.ContentContext(identifier: "wlcap", metadata: [metadata])
        connection.send(content: next.data, contentContext: context, isComplete: true, completion: .contentProcessed { [weak self] error in
            Task { @MainActor [weak self] in
                guard let self, let active = self.inFlight else { return }
                self.inFlight = nil
                if let error { active.continuation.resume(throwing: error); self.close(reason: "发送失败", kind: Self.closureKind(for: error)) }
                else { active.continuation.resume(); self.pump() }
            }
        })
    }
    private func ping() {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .ping)
        metadata.setPongHandler(queue) { [weak self] error in
            Task { @MainActor [weak self] in
                if error == nil { self?.lastResponse = ProcessInfo.processInfo.systemUptime }
            }
        }
        connection.send(content: Data(), contentContext: .init(identifier: "ping", metadata: [metadata]), isComplete: true,
                        completion: .contentProcessed { _ in })
    }
    private static func closureKind(for error: NWError) -> ClosureKind {
        if case .tls = error { return .security }
        return .network
    }
    public func close(reason: String = "连接已停止", kind: ClosureKind = .intentional) {
        guard !closed else { return }; closureKind = kind; closed = true; ready = false
        timer?.cancel(); timer = nil; connection.cancel()
        if let active = inFlight { inFlight = nil; active.continuation.resume(throwing: TransportError.disconnected) }
        let waiting = pending; pending = []
        for item in waiting { item.continuation.resume(throwing: TransportError.disconnected) }
        onClose?(reason)
        onReady = nil; onMessage = nil; onClose = nil
    }
}
