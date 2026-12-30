import XCTest
@testable import WhisperLANCore
final class CaptionPunctuationTests: XCTestCase {
    func testSentenceBoundariesKeepClausesIntact() {
        let parts = CaptionPunctuation.split("Hello, this is a sentence. Still speaking")
        XCTAssertEqual(parts.map(\.text), ["Hello, this is a sentence.", "Still speaking"])
        XCTAssertEqual(parts.map(\.terminated), [true, false])
        XCTAssertEqual(CaptionPunctuation.split("你好，继续说。还没有结束").map(\.text), ["你好，继续说。", "还没有结束"])
        XCTAssertEqual(CaptionPunctuation.split("He said ‘yes.’ Next").map(\.text), ["He said ‘yes.’", "Next"])
    }
    func testNumbersAbbreviationsQuotesDecimalsAndSemicolonsStayInSentence() {
        XCTAssertEqual(CaptionPunctuation.split("Dr. Chen paid 1,200.50 dollars, then left.").map(\.text),
                       ["Dr. Chen paid 1,200.50 dollars, then left."])
        XCTAssertEqual(CaptionPunctuation.split("今天先讨论需求，下午再看预算；如果没有问题，我们周五发布。").map(\.text),
                       ["今天先讨论需求，下午再看预算；如果没有问题，我们周五发布。"])
        XCTAssertEqual(CaptionPunctuation.split("one,two,three,four", maximumParts: 2).map(\.text), ["one,two,three,four"])
        XCTAssertEqual(CaptionPunctuation.split("a very long unfinished sentence").count, 1)
        XCTAssertEqual(CaptionPunctuation.split("Dr.").first?.terminated, false)
        XCTAssertEqual(CaptionPunctuation.split("The U.S. policy.").map(\.text), ["The U.S. policy."])
        XCTAssertEqual(CaptionPunctuation.split("Is it 3.5 or 4? Fine.").map(\.text), ["Is it 3.5 or 4?", "Fine."])
    }
}
