import Foundation
import Network

/// A destination is only a route to an already trusted identity, never new trust.
public struct PeerEndpoint: Sendable, Equatable {
    public let host: String
    public let port: UInt16
    public let url: URL
    public var display: String { "\(host.contains(":") ? "[\(host)]" : host):\(port)" }

    public init(host: String, port: UInt16) throws {
        var host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
            guard host.contains(":") else { throw TransportError.invalidEndpoint }
        }
        guard port > 0, !host.isEmpty, host.utf8.count <= 253 else { throw TransportError.invalidEndpoint }
        let ipv6 = host.contains(":")
        if ipv6 {
            guard IPv6Address(host) != nil, !host.contains("%") else { throw TransportError.invalidEndpoint }
        } else {
            let labels = (host.hasSuffix(".") ? String(host.dropLast()) : host).split(separator: ".", omittingEmptySubsequences: false)
            guard labels.allSatisfy({ label in
                !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-" &&
                label.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
            }) else { throw TransportError.invalidEndpoint }
            if host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }), IPv4Address(host) == nil {
                throw TransportError.invalidEndpoint
            }
        }
        var components = URLComponents()
        components.scheme = "wss"; components.host = ipv6 ? "[\(host)]" : host
        components.port = Int(port); components.path = "/"
        guard let url = components.url else { throw TransportError.invalidEndpoint }
        self.host = host; self.port = port; self.url = url
    }
}
