import XCTest
@testable import UpdraftCore

final class ActionLogTests: XCTestCase {
    func testBoardIsOldestFirstAndMarksFailures() async {
        let ledger = ContextLedger()
        let t0 = Date(timeIntervalSince1970: 1_798_097_400)   // 2026-12-24 07:30 UTC
        await ledger.recordAction("打开 github.com", ok: true, at: t0)
        await ledger.recordAction("操作 Safari：点击、输入「updraft」", ok: true, at: t0.addingTimeInterval(60))
        await ledger.recordAction("操作 Mail：点击（第 1 步失败：用户没有允许）", ok: false, at: t0.addingTimeInterval(120))
        let recent = await ledger.recentActions(limit: 2)
        XCTAssertEqual(recent.map(\.ok), [false, true], "newest first")
        let board = ContextLedger.actionsBoard(await ledger.recentActions(), timeZone: TimeZone(identifier: "UTC")!)
        XCTAssertEqual(board, """
        - 07:30 打开 github.com
        - 07:31 操作 Safari：点击、输入「updraft」
        - 07:32 **没成功** 操作 Mail：点击（第 1 步失败：用户没有允许）
        """)
    }

    func testLogIsBoundedAndEmptyBoardSaysSo() async {
        let ledger = ContextLedger()
        for i in 0..<130 { await ledger.recordAction("step \(i)", ok: true) }
        let all = await ledger.recentActions(limit: 500)
        XCTAssertEqual(all.count, ContextLedger.maxActions)
        XCTAssertEqual(all.first?.text, "step 129")
        XCTAssertEqual(ContextLedger.actionsBoard([]), "这次还没有替你操作过界面。")
    }
}
