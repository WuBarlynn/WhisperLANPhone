import XCTest
import WhisperLANCore
@testable import WhisperLANTransport

final class ReconnectTests: XCTestCase {
    @MainActor private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            if ContinuousClock.now > deadline { throw TransportError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    @MainActor private func pair(_ hub: LANHub, _ phone: LANClient) async throws -> TrustedPeer {
        hub.start(host: "127.0.0.1", port: 0); try await until { hub.running }
        hub.beginPairing(); phone.pair(using: hub.pairingText, name: "Reconnect fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        return try XCTUnwrap(phone.peers.first)
    }
    @MainActor func testReconnectReauthenticatesButNeverRestartsMedia() async throws {
        let server = IdentityStore(service: "local.whisperlan.test.retry.server." + UUID().uuidString)
        let store = IdentityStore(service: "local.whisperlan.test.retry.phone." + UUID().uuidString)
        defer { server.removeTestIdentity(); store.removeTestIdentity() }
        let hub = LANHub(store: server), phone = LANClient(store: store, retryDelays: [.milliseconds(500), .seconds(1)])
        defer { phone.disconnect(); hub.stop() }
        phone.automaticReconnectEnabled = true
        var reservations = 0, releases = 0
        phone.reserveModel = { reservations += 1; return "base.en" }
        phone.transcribeAudio = { _, _ in "fixture" }
        phone.releaseModel = { releases += 1 }
        let peer = try await pair(hub, phone)
        _ = try await hub.startMedia(microphone: false)
        XCTAssertTrue(phone.mediaActive)
        hub.stop(); try await until { phone.reconnecting && !phone.mediaActive }
        hub.start(host: peer.host, port: peer.port); try await until { hub.running && phone.connected }
        XCTAssertFalse(phone.reconnecting); XCTAssertFalse(phone.mediaActive); XCTAssertNil(hub.media)
        XCTAssertEqual(reservations, 1); XCTAssertEqual(releases, 1)
        XCTAssertEqual(try store.peers().first?.key, peer.key)
        XCTAssertEqual(try store.peers().first?.remotePin, peer.remotePin)
        XCTAssertTrue(phone.status.contains("Start"))
    }
    @MainActor func testExhaustionManualDisconnectAndBackgroundCancelRetries() async throws {
        let server = IdentityStore(service: "local.whisperlan.test.retrylimit.server." + UUID().uuidString)
        let store = IdentityStore(service: "local.whisperlan.test.retrylimit.phone." + UUID().uuidString)
        defer { server.removeTestIdentity(); store.removeTestIdentity() }
        let hub = LANHub(store: server), phone = LANClient(store: store, retryDelays: [.milliseconds(200), .milliseconds(200)])
        defer { phone.disconnect(); hub.stop() }
        phone.automaticReconnectEnabled = true
        let peer = try await pair(hub, phone)
        hub.stop()
        try await until { phone.reconnectAttempt == 2 && !phone.reconnecting && !phone.connecting }
        XCTAssertFalse(phone.connected); XCTAssertTrue(phone.status.contains("上限"))
        hub.start(host: peer.host, port: peer.port); try await until { hub.running }
        try await Task.sleep(for: .milliseconds(300)); XCTAssertFalse(phone.connected)
        phone.connect(peer); try await until { phone.connected }; XCTAssertEqual(phone.reconnectAttempt, 0)
        hub.stop(); try await until { phone.reconnecting }
        phone.disconnect()
        hub.start(host: peer.host, port: peer.port); try await until { hub.running }
        try await Task.sleep(for: .milliseconds(300)); XCTAssertFalse(phone.connected); XCTAssertFalse(phone.reconnecting)
        phone.connect(peer); try await until { phone.connected }
        hub.stop(); try await until { phone.reconnecting }
        phone.setForeground(false); phone.setForeground(true)
        hub.start(host: peer.host, port: peer.port); try await until { hub.running }
        try await Task.sleep(for: .milliseconds(300)); XCTAssertFalse(phone.connected); XCTAssertFalse(phone.reconnecting)
    }
    @MainActor func testToggleOffAndRevocationCancelPendingRetry() async throws {
        let server = IdentityStore(service: "local.whisperlan.test.retrycancel.server." + UUID().uuidString)
        let store = IdentityStore(service: "local.whisperlan.test.retrycancel.phone." + UUID().uuidString)
        defer { server.removeTestIdentity(); store.removeTestIdentity() }
        let hub = LANHub(store: server), phone = LANClient(store: store, retryDelays: [.milliseconds(400)])
        defer { phone.disconnect(); hub.stop() }
        phone.automaticReconnectEnabled = true
        let peer = try await pair(hub, phone)
        hub.stop(); try await until { phone.reconnecting }
        phone.automaticReconnectEnabled = false
        XCTAssertFalse(phone.reconnecting)
        hub.start(host: peer.host, port: peer.port); try await until { hub.running }
        try await Task.sleep(for: .milliseconds(500)); XCTAssertFalse(phone.connected)
        phone.automaticReconnectEnabled = true
        phone.connect(peer); try await until { phone.connected }
        hub.stop(); try await until { phone.reconnecting }
        phone.revoke(peer.id)
        XCTAssertFalse(phone.reconnecting); XCTAssertTrue(phone.peers.isEmpty)
        try await Task.sleep(for: .milliseconds(500)); XCTAssertFalse(phone.connecting)
    }
    @MainActor func testRevokedTrustFailsWithoutRetryingAuthentication() async throws {
        let server = IdentityStore(service: "local.whisperlan.test.retryauth.server." + UUID().uuidString)
        let store = IdentityStore(service: "local.whisperlan.test.retryauth.phone." + UUID().uuidString)
        defer { server.removeTestIdentity(); store.removeTestIdentity() }
        let hub = LANHub(store: server), phone = LANClient(store: store, retryDelays: [.milliseconds(100), .milliseconds(100)])
        defer { phone.disconnect(); hub.stop() }
        phone.automaticReconnectEnabled = true
        _ = try await pair(hub, phone)
        // Remote revocation may look like a transport close, but the next proof
        // must fail closed and must not enter another retry cycle.
        hub.revoke(try XCTUnwrap(hub.peers.first).id)
        try await until { !phone.connected && !phone.connecting && !phone.reconnecting }
        XCTAssertLessThanOrEqual(phone.reconnectAttempt, 1)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(phone.connected); XCTAssertFalse(phone.reconnecting)
    }
}