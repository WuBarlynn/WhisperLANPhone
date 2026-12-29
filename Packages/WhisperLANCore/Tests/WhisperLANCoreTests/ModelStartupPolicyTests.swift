import XCTest
@testable import WhisperLANCore

final class ModelStartupPolicyTests: XCTestCase {
    func testWaitsForInventoryAndUnloadThenAttemptsOnce() {
        var policy = ModelStartupPolicy(modelID: "base.en")
        policy.enterForeground()
        XCTAssertNil(policy.takeCandidate(installed: [], selected: nil, busy: false, inventoryReady: false))
        XCTAssertNil(policy.takeCandidate(installed: ["base.en"], selected: nil, busy: true, inventoryReady: true))
        XCTAssertEqual(policy.takeCandidate(installed: ["base.en"], selected: nil, busy: false, inventoryReady: true), "base.en")
        policy.enterForeground()
        XCTAssertNil(policy.takeCandidate(installed: ["base.en"], selected: nil, busy: false, inventoryReady: true))
        policy.leaveForeground(); policy.enterForeground()
        XCTAssertEqual(policy.takeCandidate(installed: ["base.en"], selected: nil, busy: false, inventoryReady: true), "base.en")
    }
    func testOffMissingManualOverrideAndBackgroundNeverLoad() {
        var policy = ModelStartupPolicy()
        policy.enterForeground()
        XCTAssertNil(policy.takeCandidate(installed: ["base.en"], selected: nil, busy: false, inventoryReady: true))
        policy.modelID = "base.en"
        policy.leaveForeground(); policy.enterForeground()
        XCTAssertNil(policy.takeCandidate(installed: [], selected: nil, busy: false, inventoryReady: true))
        XCTAssertNil(policy.takeCandidate(installed: ["base.en"], selected: nil, busy: false, inventoryReady: true))
        policy.leaveForeground(); policy.enterForeground(); policy.userOperation()
        XCTAssertNil(policy.takeCandidate(installed: ["base.en"], selected: nil, busy: false, inventoryReady: true))
        policy.leaveForeground()
        XCTAssertNil(policy.takeCandidate(installed: ["base.en"], selected: nil, busy: false, inventoryReady: true))
        policy.enterForeground()
        XCTAssertNil(policy.takeCandidate(installed: ["base.en"], selected: "small.en", busy: false, inventoryReady: true))
    }
}
