import XCTest
import Network
@testable import WhisperLANTransport

final class DiscoveryTests: XCTestCase {
    func testDiscoveryCatalogFiltersBoundsAndDeduplicatesServices() {
        func endpoint(_ name: String, _ type: String = "_wlcap-mac._tcp", _ domain: String = "local.") -> NWEndpoint {
            .service(name: name, type: type, domain: domain, interface: nil)
        }
        let entries = (0..<100).map { endpoint(String(format: "Mac %03d", $0)) }
        let invalid = [endpoint("SSH", "_ssh._tcp"), endpoint("Remote", "_wlcap-mac._tcp", "example.com."),
                       endpoint("bad\nname"), endpoint(String(repeating: "x", count: 64)), endpoint("")]
        let catalog = DiscoveredMac.catalog(entries.reversed() + invalid + [endpoint("MAC 000", "_wlcap-mac._tcp.")])
        XCTAssertEqual(catalog.count, 32)
        XCTAssertEqual(catalog.first?.id, "mac 000"); XCTAssertEqual(catalog.last?.id, "mac 031")
        XCTAssertEqual(Set(catalog.map(\.id)).count, 32)
        XCTAssertTrue(DiscoveredMac.catalog([.hostPort(host: "localhost", port: 1234)]).isEmpty)
    }

    @MainActor func testBonjourResolvesSelectedMacAndReconnectsWithOriginalTrust() async throws {
        let serverStore = IdentityStore(service: "local.whisperlan.test.discoveryserver." + UUID().uuidString)
        let phoneStore = IdentityStore(service: "local.whisperlan.test.discoveryphone." + UUID().uuidString)
        defer { serverStore.removeTestIdentity(); phoneStore.removeTestIdentity() }
        let hub = LANHub(store: serverStore), phone = LANClient(store: phoneStore), discovery = LANDiscovery()
        defer { discovery.stop(); phone.disconnect(); hub.stop() }
        hub.start(host: "127.0.0.1", port: 0)
        try await until { hub.running }
        hub.beginPairing(); let offer = try PairingOffer.parse(hub.pairingText)
        phone.pair(using: hub.pairingText, name: "Discovery fixture")
        try await until { hub.pendingName != nil }; await hub.approve(); try await until { phone.connected }
        let paired = try XCTUnwrap(phone.peers.first)
        phone.disconnect(); try await until { hub.connectedName == nil }
        discovery.start()
        try await until { discovery.services.contains(where: { $0.name == hub.discoveryName }) }
        let service = try XCTUnwrap(discovery.services.first(where: { $0.name == hub.discoveryName }))
        // A queued selection cancelled on backgrounding must never start resolving.
        let cancelled = Task { try await discovery.resolve(service) }
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("Resolved a cancelled selection") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(discovery.resolving)
        let endpoint = try await discovery.resolve(service)
        XCTAssertEqual(endpoint.port, offer.port)
        XCTAssertFalse(endpoint.host.isEmpty); XCTAssertFalse(discovery.resolving)
        phone.connect(paired, endpoint: endpoint); try await until { phone.connected }
        let updated = try XCTUnwrap(phone.peers.first)
        XCTAssertEqual(updated.host, endpoint.host); XCTAssertEqual(updated.port, endpoint.port)
        XCTAssertEqual(updated.key, paired.key); XCTAssertEqual(updated.remotePin, paired.remotePin)
        XCTAssertEqual(updated.id, paired.id); XCTAssertEqual(updated.remoteId, paired.remoteId)
        phone.disconnect(); hub.stop()
        try await until { !discovery.services.contains(service) }
        discovery.stop()
        XCTAssertFalse(discovery.searching); XCTAssertFalse(discovery.resolving); XCTAssertTrue(discovery.services.isEmpty)
        do { _ = try await discovery.resolve(service); XCTFail("Resolved a stopped browser selection") }
        catch { XCTAssertTrue(discovery.services.isEmpty) }
    }
    @MainActor private func until(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(15)
        while !condition() {
            if ContinuousClock.now > deadline { XCTFail("Timed out waiting for Bonjour fixture"); throw TransportError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor func testResolutionCancellationStopAndTimeoutReleasePendingWork() async throws {
        let discovery = LANDiscovery()
        defer { discovery.stop() }
        let missing = "Missing-" + UUID().uuidString
        let first = Task { try await discovery.resolveName(missing) }
        try await until { discovery.resolving }
        do { _ = try await discovery.resolveName(missing); XCTFail("Started a second simultaneous resolve") }
        catch TransportError.busy {} catch { XCTFail("Unexpected error: \(error)") }
        first.cancel()
        do { _ = try await first.value; XCTFail("Cancelled resolve succeeded") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(discovery.resolving)
        let second = Task { try await discovery.resolveName(missing) }
        try await until { discovery.resolving }
        discovery.stop()
        do { _ = try await second.value; XCTFail("Stopped resolve succeeded") }
        catch is CancellationError {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertFalse(discovery.resolving)
        let start = ContinuousClock.now
        do { _ = try await discovery.resolveName(missing); XCTFail("Nonexistent service resolved") }
        catch TransportError.discoveryUnavailable {} catch { XCTFail("Unexpected error: \(error)") }
        XCTAssertLessThan(start.duration(to: .now), .seconds(8))
        XCTAssertFalse(discovery.resolving)
    }
}
