import XCTest
import CryptoKit
@testable import WhisperLANTransport

final class SecurityTests: XCTestCase {
    func testPairingPayloadRejectsUnrelatedOversizedAndMalformedOffers() throws {
        let offer = PairingOffer(macId: UUID(), host: "mac.local", port: 49173,
            pin: String(repeating: "a", count: 64), secret: try SecureRandom.bytes())
        let text = try offer.text()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        for (key, value) in [("expires_at", "not-a-date"), ("kind", "website"), ("host", "https://example.com"),
                             ("certificate_sha256", "not-a-pin"), ("pairing_secret", "short")] {
            var invalid = object; invalid[key] = value
            let payload = String(decoding: try JSONSerialization.data(withJSONObject: invalid), as: UTF8.self)
            XCTAssertThrowsError(try PairingOffer.parse(payload), key)
        }
        for text in ["https://example.com", "{}", String(repeating: "x", count: 4097)] {
            XCTAssertThrowsError(try PairingOffer.parse(text))
        }
        // Cross-device clocks can differ; the Mac's monotonic pairing window is authoritative.
        var expired = object; expired["expires_at"] = "2000-01-01T00:00:00Z"
        XCTAssertNoThrow(try PairingOffer.parse(String(decoding: JSONSerialization.data(withJSONObject: expired), as: UTF8.self)))
    }
    func testEndpointValidationAndIPv6URL() throws {
        XCTAssertEqual(try PeerEndpoint(host: " mac.local ", port: 49173).url.absoluteString, "wss://mac.local:49173/")
        XCTAssertEqual(try PeerEndpoint(host: "192.168.1.2", port: 1).display, "192.168.1.2:1")
        for host in ["::1", "[::1]"] {
            let endpoint = try PeerEndpoint(host: host, port: 65535)
            XCTAssertEqual(endpoint.host, "::1")
            XCTAssertEqual(endpoint.url.absoluteString, "wss://[::1]:65535/")
            XCTAssertEqual(endpoint.display, "[::1]:65535")
        }
        for host in ["", "https://mac.local", "mac.local:49173", "user@mac.local", "mac.local/path", "mac.local?x=1", "mac.local#x", "mac local", "mac\\local", "mac%2elocal", "[mac.local]bad", "-mac.local", "mac..local", "256.1.2.3", "fe80::1%en0", String(repeating: "a", count: 64) + ".local"] {
            XCTAssertThrowsError(try PeerEndpoint(host: host, port: 49173), host)
        }
        XCTAssertThrowsError(try PeerEndpoint(host: "mac.local", port: 0))
    }
    func testEndpointUpdatePreservesTrustAndCannotRestoreRevokedPair() throws {
        let store = IdentityStore(service: "local.whisperlan.test.endpoint." + UUID().uuidString)
        defer { store.removeTestIdentity() }
        let peer = TrustedPeer(id: UUID(), localId: UUID(), remoteId: UUID(), remotePin: String(repeating: "a", count: 64),
            key: try SecureRandom.bytes(), name: "Saved Mac", host: "old.local", port: 49173)
        let other = TrustedPeer(id: UUID(), localId: peer.localId, remoteId: UUID(), remotePin: String(repeating: "b", count: 64),
            key: try SecureRandom.bytes(), name: "Other Mac", host: "other.local", port: 49173)
        try store.savePeer(peer); try store.savePeer(other)
        let endpoint = try PeerEndpoint(host: "new.local", port: 12345)
        let updated = try store.updateEndpoint(of: peer, to: endpoint)
        XCTAssertEqual(updated.host, endpoint.host); XCTAssertEqual(updated.port, endpoint.port)
        XCTAssertEqual(updated.id, peer.id); XCTAssertEqual(updated.localId, peer.localId)
        XCTAssertEqual(updated.remoteId, peer.remoteId); XCTAssertEqual(updated.key, peer.key)
        XCTAssertEqual(updated.remotePin, peer.remotePin); XCTAssertEqual(updated.name, peer.name)
        XCTAssertEqual(try store.peers().first(where: { $0.id == other.id })?.host, other.host)
        // A replaced key must not be rolled back by a previously started authentication.
        let replaced = TrustedPeer(id: peer.id, localId: peer.localId, remoteId: peer.remoteId, remotePin: peer.remotePin,
            key: try SecureRandom.bytes(), name: peer.name, host: "replacement.local", port: peer.port)
        try store.savePeer(replaced)
        XCTAssertThrowsError(try store.updateEndpoint(of: peer, to: endpoint))
        XCTAssertEqual(try store.peers().first(where: { $0.id == peer.id })?.host, "replacement.local")
        try store.revoke(peer.id)
        XCTAssertThrowsError(try store.updateEndpoint(of: replaced, to: endpoint))
        XCTAssertEqual(try store.peers().count, 1)
    }
    func testPairingExpiryAndSingleUse() throws {
        let secret = try SecureRandom.bytes()
        let offer = PairingOffer(macId: UUID(), host: "mac.local", port: 1234, pin: String(repeating: "a", count: 64), secret: secret)
        XCTAssertEqual(try PairingOffer.parse(offer.text()).pairingId, offer.pairingId)
        var window = PairingWindow(offer: offer, now: 0)
        XCTAssertThrowsError(try window.validate(id: offer.pairingId, secret: Data(repeating: 0, count: 32), now: 1))
        try window.consume(id: offer.pairingId, secret: secret, now: 119)
        XCTAssertThrowsError(try window.consume(id: offer.pairingId, secret: secret, now: 119))
        let expired = PairingWindow(offer: offer, now: 0)
        XCTAssertThrowsError(try expired.validate(id: offer.pairingId, secret: secret, now: 120))
    }
    func testChallengeBoundToConnectionDeadlineAndSingleAttempt() throws {
        let local = UUID(), remote = UUID(), connection = UUID()
        let peer = TrustedPeer(id: UUID(), localId: local, remoteId: remote, remotePin: String(repeating: "a", count: 64),
                               key: try SecureRandom.bytes(), name: "test", host: "localhost", port: 1)
        var challenge = try AuthChallenge(connectionId: connection, pair: peer, initiator: remote, responder: local,
                                           clientNonce: SecureRandom.bytes(), now: 0)
        let proof = try challenge.proof(role: .client)
        var replay = challenge, wrongConnection = challenge, expired = challenge, wrongRole = challenge
        try challenge.verifyClient(proof, on: connection, now: 9)
        XCTAssertThrowsError(try challenge.verifyClient(proof, on: connection, now: 9))
        XCTAssertThrowsError(try wrongConnection.verifyClient(proof, on: UUID(), now: 1))
        XCTAssertThrowsError(try expired.verifyClient(proof, on: connection, now: 10))
        XCTAssertThrowsError(try wrongRole.verifyClient(replay.proof(role: .server), on: connection, now: 1))
        XCTAssertThrowsError(try wrongRole.verifyClient(proof, on: connection, now: 2))
        try replay.verifyClient(proof, on: connection, now: 1)
    }
    func testCertificatePinValidityAndSelfSignature() throws {
        let now = Date(timeIntervalSince1970: 1800000000)
        let der = try IdentityStore.makeCertificate(key: .init(), id: UUID(), now: now)
        let pin = CertificatePin.hash(der)
        XCTAssertTrue(CertificatePin.validate(der, expected: pin, now: now))
        XCTAssertFalse(CertificatePin.validate(der, expected: String(repeating: "0", count: 64), now: now))
        XCTAssertFalse(CertificatePin.validate(der, expected: pin, now: now.addingTimeInterval(366 * 86400)))
        var damaged = der; damaged[damaged.count - 1] ^= 1
        XCTAssertFalse(CertificatePin.validate(damaged, expected: CertificatePin.hash(damaged), now: now))
    }
    func testMessagesHaveHardSizeAndTypeLimits() throws {
        XCTAssertThrowsError(try WireMessage.decode(Data(repeating: 0, count: 65537)))
        XCTAssertThrowsError(try WireMessage.decode(WireMessage("unknown").encoded()))
        XCTAssertThrowsError(try WireMessage.decode(WireMessage("auth.hello", body: ["name": String(repeating: "x", count: 4097)]).encoded()))
        XCTAssertNil(Data(base64URL: "YWJj="))
        XCTAssertEqual(Data(base64URL: Data([255, 0, 1]).base64URL), Data([255, 0, 1]))
    }
}
