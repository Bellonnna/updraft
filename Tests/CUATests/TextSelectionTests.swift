import XCTest
@testable import CUA

final class TextSelectionTests: XCTestCase {
    func testLiteralAdjacentContextAndOverlappingQuotes() throws {
        let result = try TextSelection.range(in: "aaa🌊", text: "aa", after: true, prefix: "a", suffix: "🌊")
        XCTAssertEqual(result, NSRange(location: 3, length: 0))
        XCTAssertThrowsError(try TextSelection.range(in: "cat cat", text: "cat"))
        XCTAssertThrowsError(try TextSelection.range(in: "x cat", text: "cat", prefix: "x"))
        XCTAssertThrowsError(try TextSelection.range(in: "cat y", text: "cat", suffix: "y"))
        let exact = try TextSelection.range(in: "aCat! bcat!", text: "cat", prefix: "a", suffix: "!")
        XCTAssertEqual(exact, NSRange(location: 1, length: 3))
    }

    func testQuoteAndCaretRespectComposedCharacterBoundaries() throws {
        let accent = "e\u{301}"
        XCTAssertThrowsError(try TextSelection.range(in: accent, text: "e"))
        XCTAssertThrowsError(try TextSelection.range(in: accent, text: "\u{301}", before: true))
        XCTAssertThrowsError(try TextSelection.range(in: accent, text: "E", after: true))
        XCTAssertEqual(try TextSelection.range(in: accent + "e", text: "e"), NSRange(location: 2, length: 1))
        let quote = accent + accent
        let result = try TextSelection.range(in: accent + quote, text: quote, prefix: accent)
        XCTAssertEqual(result, NSRange(location: 2, length: 4))
    }

    func testPartialEmojiExplainsHowToSelectWholeGrapheme() throws {
        XCTAssertThrowsError(try TextSelection.range(in: "👍🏽", text: "👍")) { error in
            XCTAssertTrue(String(describing: error).contains("请引用完整字符"))
        }
        XCTAssertEqual(try TextSelection.range(in: "👍🏽👍", text: "👍"), NSRange(location: 4, length: 2))
        XCTAssertEqual(try TextSelection.range(in: "👍🏽", text: "👍🏽"), NSRange(location: 0, length: 4))
        XCTAssertThrowsError(try TextSelection.range(in: "👍🏽👍", text: "👍", occurrence: 2)) { error in
            XCTAssertTrue(String(describing: error).contains("未找到文本"))
        }
    }

    func testRecomputeOnceForCanonicallyEquivalentValueWithDifferentUTF16Length() throws {
        var reads = ["é猫", "e\u{301}猫", "e\u{301}猫"]
        var writes = [NSRange]()
        try TextSelection.apply(read: { reads.removeFirst() },
                                resolve: { try TextSelection.range(in: $0, text: "猫") },
                                write: { writes.append($0) })
        XCTAssertTrue(reads.isEmpty)
        XCTAssertEqual(writes, [NSRange(location: 2, length: 1)])
    }

    func testNoWriteWhenTextChangesTwiceOrQuoteDisappears() {
        for sample in [["x", "ax", "abx"], ["x", "a"]] {
            var reads = sample
            XCTAssertThrowsError(try TextSelection.apply(read: { reads.removeFirst() },
                                                         resolve: { try TextSelection.range(in: $0, text: "x") },
                                                         write: { _ in XCTFail("Unstable selection was written") }))
            XCTAssertTrue(reads.isEmpty)
        }
    }
}
