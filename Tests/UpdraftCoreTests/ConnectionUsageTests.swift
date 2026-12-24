import XCTest
@testable import UpdraftCore

final class ConnectionUsageTests: XCTestCase {
    func testCountsPerFamilyAndResetsAtPacificMidnight() throws {
        let d = try XCTUnwrap(UserDefaults(suiteName: "ConnectionUsageTests"))
        d.removePersistentDomain(forName: "ConnectionUsageTests")
        // 2026-12-24 15:30 in China is still the 23rd in California; 16:30 is the 24th.
        let before = Date(timeIntervalSince1970: 1_798_097_400)   // 2026-12-24 07:30 UTC
        let after = before.addingTimeInterval(3600)
        XCTAssertEqual(ConnectionUsage.day(before), "2026-12-23")
        XCTAssertEqual(ConnectionUsage.day(after), "2026-12-24")
        XCTAssertEqual(ConnectionUsage.record("gemini-live", on: before, defaults: d), 1)
        XCTAssertEqual(ConnectionUsage.record("gemini-live-2", on: before, defaults: d), 2, "one family, one quota")
        XCTAssertEqual(ConnectionUsage.record("gemini-live", on: after, defaults: d), 1, "a new Pacific day starts over")
        XCTAssertEqual(ConnectionUsage.count("gemini-live", on: before, defaults: d), 0, "only today is kept")
        XCTAssertEqual(ConnectionUsage.limit("gemini-live"), 20)
        XCTAssertNil(ConnectionUsage.limit("gpt-live"))
    }

    func testRateLimitErrorsSayWhenTheyReset() {
        struct E: Error, CustomStringConvertible {
            let description = "rate_limit_exceeded: Rate limit exceeded for model gemini-live-1 (limit: 20 requests per day on Free Tier). Please retry in 5h2m16s or upgrade your tier."
        }
        XCTAssertEqual(ConnectionUsage.describe(E()),
                       "今天的免费额度用完了（每天 20 次连接），约 5 小时 2 分钟后恢复。可以在设置里换一个模型（比如 ChatGPT 订阅）先用着。")
        XCTAssertEqual(ConnectionUsage.humanize("42m10s"), "约 42 分钟")
        XCTAssertEqual(ConnectionUsage.humanize("8s"), "不到 1 分钟")
        struct Other: LocalizedError { var errorDescription: String? { "网络断开" } }
        XCTAssertEqual(ConnectionUsage.describe(Other()), "连不上模型：网络断开")
    }
}
