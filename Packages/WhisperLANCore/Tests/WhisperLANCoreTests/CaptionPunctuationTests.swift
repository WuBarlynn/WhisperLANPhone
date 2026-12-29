import XCTest
@testable import WhisperLANCore
final class CaptionPunctuationTests: XCTestCase {
    func testPunctuationKeepsClausesAndUnfinishedTail() {
        let parts = CaptionPunctuation.split("Hello, this is a sentence. Still speaking")
        XCTAssertEqual(parts.map(\.text), ["Hello,", "this is a sentence.", "Still speaking"])
        XCTAssertEqual(parts.map(\.terminated), [true, true, false])
        XCTAssertEqual(CaptionPunctuation.split("你好，继续说。还没有结束").map(\.text), ["你好，", "继续说。", "还没有结束"])
        XCTAssertEqual(CaptionPunctuation.split("He said ‘yes.’ Next").map(\.text), ["He said ‘yes.’", "Next"])
    }
    func testNumbersAbbreviationsAndBoundedParts() {
        XCTAssertEqual(CaptionPunctuation.split("Dr. Smith paid 1,000.50 dollars, then left.").map(\.text), ["Dr. Smith paid 1,000.50 dollars,", "then left."])
        XCTAssertEqual(CaptionPunctuation.split("one,two,three,four", maximumParts: 2).map(\.text), ["one,", "two,three,four"])
        XCTAssertEqual(CaptionPunctuation.split("a very long unfinished sentence").count, 1)
        XCTAssertEqual(CaptionPunctuation.split("Dr.").first?.terminated, false)
        XCTAssertEqual(CaptionPunctuation.split("The U.S. policy.").map(\.text), ["The U.S. policy."])
    }
}
