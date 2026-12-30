import XCTest
@testable import WhisperLANCore

final class WhisperHallucinationFilterTests: XCTestCase {
    func testSubtitleCreditsAndAnnotationsAreDropped() {
        for text in ["（字幕：貝爾）", "（字幕制作:贝尔）", "字幕制作:贝尔", "字幕:三马兄", "（嘆氣）", "（sigh）", "Wee wee wee", "Thanks for watching"] {
            XCTAssertNil(WhisperHallucinationFilter.clean(text, language: "zh"), text)
        }
    }
    func testOrdinarySpeechIsKept() {
        for text in ["以后", "好 这边", "字幕制作很难，需要更多时间。", "（会议纪要）", "Afterwards", "OK, this way"] {
            XCTAssertEqual(WhisperHallucinationFilter.clean(text, language: "zh"), text)
        }
    }
}
