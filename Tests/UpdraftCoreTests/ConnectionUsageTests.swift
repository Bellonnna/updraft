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

final class HistoryBoardTests: XCTestCase {
    func testRecentExchangesReadOldestFirstWithoutInternalTags() {
        let t0 = Date()
        let newestFirst: [ContextLedger.Turn] = [
            .init(role: "assistant", text: "是权限问题，第二行说没有写入权限。", at: t0.addingTimeInterval(3)),
            .init(role: "user", text: "【打字输入，回答会显示成文字，不会出声】【用户在 终端 里选中的文字】\nPermission denied\n【问题】这是什么意思", at: t0.addingTimeInterval(2)),
            .init(role: "task", text: "内部记录", at: t0.addingTimeInterval(1)),
            .init(role: "user", text: "你好", at: t0),
        ]
        let board = ContextLedger.historyBoard(newestFirst)
        XCTAssertEqual(board, """
            - **你**：你好
            - **你**：这是什么意思（附了选中的文字：用户在 终端 里选中的文字）
            - **Updraft**：是权限问题，第二行说没有写入权限。
            """)
        XCTAssertEqual(ContextLedger.historyBoard([]), "还没有对话。")
        let many = (0..<50).map { ContextLedger.Turn(role: "user", text: "第 \($0) 句" + String(repeating: "长", count: 60), at: t0) }
        let cut = ContextLedger.historyBoard(many, maxChars: 400)
        XCTAssertLessThanOrEqual(cut.count, 400)
        XCTAssertTrue(cut.hasSuffix("长"), "the newest line survives the cut")
        XCTAssertTrue(cut.contains("第 0 句"))
    }
}

final class LeaseAfterApprovalTests: XCTestCase {
    func testTheApprovingClickRevokesAndAFreshLeaseFollowsTheGrace() async {
        let m = InputLeaseManager(userGrace: 0.2)
        let first = await m.acquire(.quickPath)
        XCTAssertNotNil(first)
        await m.userActivity()   // the click on 允许
        let stale = await m.isValid(first!)
        XCTAssertFalse(stale)
        let immediate = await m.acquire(.quickPath)
        XCTAssertNil(immediate, "inside the grace period")
        let started = Date()
        let fresh = await m.acquireAfterGrace(.quickPath, within: 2)
        XCTAssertNotNil(fresh)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.15)
        await m.userActivity()
        let gaveUp = await m.acquireAfterGrace(.quickPath, within: 0.05)
        XCTAssertNil(gaveUp, "a short budget gives up instead of waiting out the grace")
    }
}
