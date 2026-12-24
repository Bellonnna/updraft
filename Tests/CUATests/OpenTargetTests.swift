import XCTest
@testable import CUA

final class OpenTargetTests: XCTestCase {
    func testSearchBuildsAnEncodedResultsPage() {
        XCTAssertEqual(OpenTarget.url(["search": "今日金价"]).url?.absoluteString,
                       "https://www.google.com/search?q=%E4%BB%8A%E6%97%A5%E9%87%91%E4%BB%B7")
        XCTAssertEqual(OpenTarget.url(["search": "a&b", "engine": "baidu"]).url?.absoluteString, "https://www.baidu.com/s?wd=a%26b")
        XCTAssertEqual(OpenTarget.url(["search": "x", "engine": "bing"]).url?.host, "www.bing.com")
    }

    func testOnlyWebAddressesOpen() {
        XCTAssertEqual(OpenTarget.url(["url": "play2048.co"]).url?.absoluteString, "https://play2048.co")
        XCTAssertEqual(OpenTarget.url(["url": "http://example.com/a"]).url?.scheme, "http")
        for bad in ["file:///etc/passwd", "x-apple.systempreferences:com.apple.preference.security", "javascript:alert(1)", "https://"] {
            XCTAssertNil(OpenTarget.url(["url": bad]).url, bad)
            XCTAssertNotNil(OpenTarget.url(["url": bad]).error, bad)
        }
        XCTAssertNil(OpenTarget.url(["app": "Safari"]).url)
        XCTAssertNil(OpenTarget.url(["app": "Safari"]).error)
    }
}
