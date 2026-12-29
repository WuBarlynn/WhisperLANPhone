import Foundation
import CryptoKit
import Security
import WhisperLANCore

public enum SecureRandom {
    public static func bytes(_ count: Int = 32) throws -> Data {
        guard (1...256).contains(count) else { throw TransportError.invalidMessage }
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else { throw TransportError.certificate }
        return Data(bytes)
    }
}

public struct PairingOffer: Codable, Sendable {
    public let v: Int
    public let kind: String
    public let macId: UUID
    public let host: String
    public let port: UInt16
    public let certificateSha256: String
    public let pairingId: UUID
    public let pairingSecret: String
    public let expiresAt: String
    public init(macId: UUID, host: String, port: UInt16, pin: String, secret: Data) {
        v = 1; kind = "wlcap_pair"; self.macId = macId; self.host = host; self.port = port
        certificateSha256 = pin; pairingId = UUID(); pairingSecret = secret.base64URL
        expiresAt = ISO8601DateFormatter().string(from: .now.addingTimeInterval(120))
    }
    public func text() throws -> String {
        let object: [String: Any] = ["v": v, "kind": kind, "mac_id": macId.text, "host": host, "port": port,
            "certificate_sha256": certificateSha256, "pairing_id": pairingId.text, "pairing_secret": pairingSecret, "expires_at": expiresAt]
        return String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }
    public static func parse(_ text: String) throws -> Self {
        guard text.utf8.count <= 4096 else { throw TransportError.invalidMessage }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let offer = try decoder.decode(Self.self, from: Data(text.utf8))
        guard offer.v == 1, offer.kind == "wlcap_pair", offer.port > 0,
              !offer.host.isEmpty, offer.host.utf8.count <= 253,
              !offer.host.contains(where: { $0.isWhitespace || "/?#@".contains($0) }),
              ISO8601DateFormatter().date(from: offer.expiresAt) != nil,
              CertificatePin.isValid(offer.certificateSha256), Data(base64URL: offer.pairingSecret)?.count == 32 else {
            throw TransportError.invalidMessage
        }
        _ = try PeerEndpoint(host: offer.host, port: offer.port)
        return offer
    }
}

public struct PairingWindow: Sendable {
    public let offer: PairingOffer
    private let deadline: TimeInterval
    private var used = false
    public init(offer: PairingOffer, now: TimeInterval = ProcessInfo.processInfo.systemUptime) { self.offer = offer; deadline = now + 120 }
    public func validate(id: UUID, secret: Data, now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        guard !used, now < deadline, id == offer.pairingId,
              let expected = Data(base64URL: offer.pairingSecret), secret.count == expected.count else { throw TransportError.pairingExpired }
        // CryptoKit's MAC verification avoids direct timing-sensitive equality on the shared secret.
        let marker = Data("wlcap-pair-secret".utf8)
        let proof = try AuthProof.sign(marker, key: secret)
        guard AuthProof.verify(proof, transcript: marker, key: expected) else { throw TransportError.authenticationFailed }
    }
    public mutating func consume(id: UUID, secret: Data, now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        try validate(id: id, secret: secret, now: now); used = true
    }
}

public struct TrustedPeer: Codable, Sendable, Identifiable {
    public let id: UUID // pair ID
    public let localId: UUID
    public let remoteId: UUID
    public let remotePin: String
    public let key: Data
    public let name: String
    public let host: String
    public let port: UInt16
    public init(id: UUID, localId: UUID, remoteId: UUID, remotePin: String, key: Data, name: String, host: String, port: UInt16) {
        self.id = id; self.localId = localId; self.remoteId = remoteId; self.remotePin = remotePin
        self.key = key; self.name = String(name.prefix(64)); self.host = host; self.port = port
    }
}

public struct AuthChallenge: Sendable {
    public let id: UUID
    public let connectionId: UUID
    public let pair: TrustedPeer
    public let initiator: UUID
    public let responder: UUID
    public let clientNonce: Data
    public let serverNonce: Data
    public let purpose: AuthProof.Purpose
    private let deadline: TimeInterval
    private var consumed = false
    public init(connectionId: UUID, pair: TrustedPeer, initiator: UUID, responder: UUID, clientNonce: Data,
                purpose: AuthProof.Purpose = .media, now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        guard pair.key.count == 32, clientNonce.count == 32,
              Set([pair.localId, pair.remoteId]) == Set([initiator, responder]), initiator != responder else { throw TransportError.authenticationFailed }
        id = UUID(); self.connectionId = connectionId; self.pair = pair; self.initiator = initiator; self.responder = responder
        self.clientNonce = clientNonce; serverNonce = try SecureRandom.bytes(); self.purpose = purpose; deadline = now + 10
    }
    public func proof(role: AuthProof.Role) throws -> Data {
        try Self.proof(key: pair.key, purpose: purpose, pairId: pair.id, initiator: initiator, responder: responder,
                       challengeId: id, clientNonce: clientNonce, serverNonce: serverNonce, role: role)
    }
    public mutating func verifyClient(_ proof: Data, on connection: UUID, now: TimeInterval = ProcessInfo.processInfo.systemUptime) throws {
        let valid = !consumed && now < deadline && connection == connectionId
        consumed = true // Invalid proofs also consume the challenge.
        guard valid else { throw TransportError.authenticationFailed }
        let transcript = try AuthProof.transcript(purpose: purpose, pairID: pair.id, initiator: initiator, responder: responder,
            challengeID: id, clientNonce: clientNonce, serverNonce: serverNonce, role: .client)
        guard AuthProof.verify(proof, transcript: transcript, key: pair.key) else { throw TransportError.authenticationFailed }
    }
    public static func proof(key: Data, purpose: AuthProof.Purpose = .media, pairId: UUID, initiator: UUID, responder: UUID,
                             challengeId: UUID, clientNonce: Data, serverNonce: Data, role: AuthProof.Role) throws -> Data {
        try AuthProof.sign(AuthProof.transcript(purpose: purpose, pairID: pairId, initiator: initiator, responder: responder,
            challengeID: challengeId, clientNonce: clientNonce, serverNonce: serverNonce, role: role), key: key)
    }
}
