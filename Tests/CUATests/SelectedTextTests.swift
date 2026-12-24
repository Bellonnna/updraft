import XCTest
@testable import CUA

final class SelectedTextTests: XCTestCase {
    func testSelectionsAreTrimmedCutAndNeverSecure() {
        XCTAssertNil(SelectedText.clip("  \n ", app: "备忘录", maxCharacters: 10))
        XCTAssertEqual(SelectedText.clip(" 金价 ", app: "备忘录", maxCharacters: 10),
                       .init(app: "备忘录", text: "金价", truncated: false))
        let long = SelectedText.clip(String(repeating: "字", count: 12), app: "Safari", maxCharacters: 10)
        XCTAssertEqual(long?.text.count, 10)
        XCTAssertEqual(long?.truncated, true)
        XCTAssertTrue(SelectedText.isSecure(role: "AXSecureTextField", subrole: nil))
        XCTAssertTrue(SelectedText.isSecure(role: "AXTextField", subrole: "AXSecureTextField"))
        XCTAssertFalse(SelectedText.isSecure(role: "AXTextArea", subrole: nil))
    }
}
