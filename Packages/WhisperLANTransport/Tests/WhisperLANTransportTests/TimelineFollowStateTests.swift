import XCTest
@testable import WhisperLANTransport

final class TimelineFollowStateTests: XCTestCase {
    func testReadingHistoryAndScrollingBackToBottom() {
        var state = TimelineFollowState()
        XCTAssertTrue(state.followsLatest)
        state.beginUserScroll()
        XCTAssertFalse(state.followsLatest)
        state.endUserScroll(nearBottom: false)
        XCTAssertFalse(state.followsLatest)
        // A translation, viewport resize or programmatic scroll cannot resume it.
        state.endUserScroll(nearBottom: true)
        XCTAssertFalse(state.followsLatest)
        state.beginUserScroll()
        state.endUserScroll(nearBottom: true)
        XCTAssertTrue(state.followsLatest)
    }

    func testIncomingGrowthDoesNotCancelFollowingAndResetRestoresIt() {
        var state = TimelineFollowState()
        state.endUserScroll(nearBottom: false)
        XCTAssertTrue(state.followsLatest)
        state.beginUserScroll()
        state.endUserScroll(nearBottom: false)
        state.resume()
        XCTAssertTrue(state.followsLatest)
        state.beginUserScroll()
        state.reset()
        XCTAssertTrue(state.followsLatest)
        XCTAssertFalse(state.userIsScrolling)
    }
}
