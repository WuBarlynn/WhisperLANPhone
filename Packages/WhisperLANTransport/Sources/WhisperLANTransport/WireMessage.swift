import Foundation

public struct WireMessage: Codable, Sendable {
    public let v: Int
    public let type: String
    public let messageId: UUID
    public let replyTo: UUID?
    public let sessionId: UUID?
    public let body: [String: String]
    // Connection-level v1 subset. Typed session messages will use their own bodies.
    public init(_ type: String, body: [String: String] = [:], replyTo: UUID? = nil) {
        self.v = 1; self.type = type; self.messageId = UUID(); self.replyTo = replyTo; self.sessionId = nil; self.body = body
    }
    enum CodingKeys: String, CodingKey { case v, type, messageId = "message_id", replyTo = "reply_to", sessionId = "session_id", body }
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decode(Int.self, forKey: .v); type = try c.decode(String.self, forKey: .type)
        messageId = try c.decode(UUID.self, forKey: .messageId)
        replyTo = try c.decodeIfPresent(UUID.self, forKey: .replyTo)
        sessionId = try c.decodeIfPresent(UUID.self, forKey: .sessionId)
        let values = try c.decode([String: Scalar].self, forKey: .body)
        body = values.mapValues { value in
            switch value { case .string(let value): return value; case .integer(let value): return String(value) }
        }
        for (key, value) in values {
            if key == "expires_in_ms" { guard case .integer = value else { throw TransportError.invalidMessage } }
            else { guard case .string = value else { throw TransportError.invalidMessage } }
        }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(v, forKey: .v); try c.encode(type, forKey: .type)
        try c.encode(messageId.uuidString.lowercased(), forKey: .messageId)
        try c.encodeIfPresent(replyTo?.uuidString.lowercased(), forKey: .replyTo)
        try c.encodeNil(forKey: .sessionId)
        var values: [String: Scalar] = [:]
        for (key, value) in body {
            if key == "expires_in_ms" {
                guard let number = Int(value), number == 10000 else { throw TransportError.invalidMessage }
                values[key] = .integer(number)
            } else { values[key] = .string(value) }
        }
        try c.encode(values, forKey: .body)
    }
    private enum Scalar: Codable {
        case string(String), integer(Int)
        init(from decoder: any Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let value = try? c.decode(String.self) { self = .string(value) }
            else { self = .integer(try c.decode(Int.self)) }
        }
        func encode(to encoder: any Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self { case .string(let value): try c.encode(value); case .integer(let value): try c.encode(value) }
        }
    }
    public func encoded() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= 65536 else { throw TransportError.invalidMessage }
        return data
    }
    public static func decode(_ data: Data) throws -> Self {
        guard data.count <= 65536 else { throw TransportError.invalidMessage }
        let message = try JSONDecoder().decode(Self.self, from: data)
        let types: Set<String> = ["pair.request", "pair.accepted", "pair.confirm", "pair.confirmed", "auth.hello", "auth.challenge",
            "translate.request", "translate.result", "translate.error", "translate.commit", "translate.committed", "translate.discard",
            "auth.proof", "auth.ok", "health", "probe.start", "probe.ready", "probe.ack", "probe.stop", "error"]
        guard message.v == 1, message.sessionId == nil, types.contains(message.type), message.body.count <= 16,
              message.body.allSatisfy({ $0.key.utf8.count <= 64 && $0.value.utf8.count <= 4096 }) else {
            throw TransportError.invalidMessage
        }
        return message
    }
    public func required(_ key: String) throws -> String {
        guard let result = body[key], !result.isEmpty else { throw TransportError.invalidMessage }; return result
    }
    public func uuid(_ key: String) throws -> UUID {
        guard let id = UUID(uuidString: try required(key)) else { throw TransportError.invalidMessage }; return id
    }
    public func bytes(_ key: String, count: Int = 32) throws -> Data {
        guard let data = Data(base64URL: try required(key)), data.count == count else { throw TransportError.invalidMessage }; return data
    }
}

extension Data {
    public var base64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    public init?(base64URL text: String) {
        guard text.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }), text.count < 8192 else { return nil }
        let padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + String(repeating: "=", count: (4 - text.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), data.base64URL == text else { return nil }; self = data
    }
}
