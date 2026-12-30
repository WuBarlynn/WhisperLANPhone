import XCTest
@testable import WhisperLANCore

final class ChineseTextNormalizerTests: XCTestCase {
    func testTraditionalChineseIsConvertedWithoutChangingByteLengths() {
        let cases = [("貝爾", "贝尔"), ("嘆氣", "叹气"), ("與會計師討論", "与会计师讨论"), ("你不肯", "你不肯")]
        for (input, expected) in cases {
            let output = ChineseTextNormalizer.simplified(input)
            XCTAssertEqual(output, expected)
            XCTAssertEqual(output.utf8.count, input.utf8.count, "Spans stay byte-aligned for \(input)")
        }
    }
    func testNonChineseAndEnglishAreUntouched() {
        XCTAssertEqual(ChineseTextNormalizer.simplified("Hello, world."), "Hello, world.")
        XCTAssertEqual(ChineseTextNormalizer.simplified("123.45"), "123.45")
        XCTAssertEqual(ChineseTextNormalizer.normalized("貝爾", language: "en"), "貝爾")
        XCTAssertEqual(ChineseTextNormalizer.normalized("貝爾", language: "zh"), "贝尔")
    }
}
