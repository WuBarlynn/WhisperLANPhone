import Foundation
import Combine
import Network

/// Names are untrusted discovery hints. No certificate, key, or pairing secret comes from Bonjour.
public struct DiscoveredMac: Identifiable, Equatable, Sendable {
    public static let serviceType = "_wlcap-mac._tcp"
    public let name: String
    public var id: String { name.lowercased() }
    init?(endpoint: NWEndpoint) {
        guard case .service(let name, let type, let domain, _) = endpoint,
              type == Self.serviceType || type == Self.serviceType + ".",
              domain.lowercased() == "local.", !name.isEmpty, name.utf8.count <= 63,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        self.name = name
    }
    static func catalog(_ endpoints: [NWEndpoint]) -> [Self] {
        var unique: [String: Self] = [:]
        for endpoint in endpoints {
            guard let service = Self(endpoint: endpoint) else { continue }
            unique[service.id] = service
            if unique.count > 32, let last = unique.keys.max() { unique.removeValue(forKey: last) }
        }
        return unique.values.sorted { $0.id < $1.id }
    }
}

/// Browse on demand. Resolve just the selected service to a hostname for the existing pinned WSS URL.
@MainActor public final class LANDiscovery: NSObject, ObservableObject, @preconcurrency NetServiceDelegate {
    @Published public private(set) var services: [DiscoveredMac] = []
    @Published public private(set) var searching = false
    @Published public private(set) var resolving = false
    @Published public private(set) var status = "搜索同一局域网中已开启 iPhone 识别的 Mac"
    private var browser: NWBrowser?
    private var resolver: NetService?
    private var resolutionID: UUID?
    private var continuation: CheckedContinuation<PeerEndpoint, any Error>?
    private var deadline: Task<Void, Never>?

    public override init() { super.init() }
    public func start() {
        stop()
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: DiscoveredMac.serviceType, domain: "local."), using: parameters)
        self.browser = browser; searching = true; status = "正在搜索 Mac…"
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            Task { @MainActor [weak self, weak browser] in
                guard let self, let browser, self.browser === browser else { return }
                self.services = DiscoveredMac.catalog(results.map(\.endpoint))
                self.status = self.services.isEmpty ? "尚未发现 Mac；请确认两端在同一局域网且 Mac 服务已开启" : "发现 \(self.services.count) 台 Mac（最多显示 32 台）"
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            Task { @MainActor [weak self, weak browser] in
                guard let self, let browser, self.browser === browser else { return }
                switch state {
                case .waiting:
                    self.services = []; self.finishResolution(.failure(TransportError.discoveryUnavailable))
                    self.status = "搜索暂不可用；请检查 Wi-Fi 和系统设置中的局域网权限，也可手动填写地址"
                case .failed:
                    self.stop(); self.status = "搜索失败；请检查局域网权限与网络后重试，也可手动填写地址"
                default: break
                }
            }
        }
        browser.start(queue: DispatchQueue(label: "WhisperLAN.discovery"))
    }
    public func stop() {
        let old = browser; browser = nil
        old?.browseResultsChangedHandler = nil; old?.stateUpdateHandler = nil; old?.cancel()
        finishResolution(.failure(CancellationError()))
        searching = false; services = []; status = "搜索已停止"
    }
    public func resolve(_ service: DiscoveredMac) async throws -> PeerEndpoint {
        try Task.checkCancellation()
        guard searching, services.contains(service) else { throw TransportError.discoveryUnavailable }
        return try await resolveName(service.name)
    }
    // Kept separate from browsing to exercise timeout and cancellation against an absent service.
    func resolveName(_ name: String) async throws -> PeerEndpoint {
        try Task.checkCancellation()
        guard resolver == nil else { throw TransportError.busy }
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation; resolutionID = id; resolving = true
                let resolver = NetService(domain: "local.", type: DiscoveredMac.serviceType + ".", name: name)
                self.resolver = resolver; resolver.delegate = self
                // Delegate callbacks are confined to the main run loop, matching MainActor isolation.
                resolver.schedule(in: .main, forMode: .common)
                resolver.resolve(withTimeout: 5)
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(6)) } catch { return }
                    guard let self, self.resolutionID == id else { return }
                    self.finishResolution(.failure(TransportError.discoveryUnavailable))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.resolutionID == id else { return }
                self.finishResolution(.failure(CancellationError()))
            }
        }
    }
    public func netServiceDidResolveAddress(_ sender: NetService) {
        guard resolver === sender else { return }
        do {
            guard let host = sender.hostName, let port = UInt16(exactly: sender.port) else { throw TransportError.discoveryUnavailable }
            finishResolution(.success(try PeerEndpoint(host: host, port: port)))
        } catch { finishResolution(.failure(error)) }
    }
    public func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard resolver === sender else { return }
        finishResolution(.failure(TransportError.discoveryUnavailable))
    }
    private func finishResolution(_ result: Result<PeerEndpoint, any Error>) {
        let pending = continuation; continuation = nil; resolutionID = nil; resolving = false
        deadline?.cancel(); deadline = nil
        resolver?.delegate = nil; resolver?.stop(); resolver?.remove(from: .main, forMode: .common); resolver = nil
        pending?.resume(with: result)
    }
}
