import XCTest
@testable import UpdraftCore

final class ContextLedgerTests: XCTestCase {
    func testRecordDedupesAndSummaryKeepsNewestWithinBudget() async {
        let l = ContextLedger()
        for i in 0..<50 { await l.record(role: i % 2 == 0 ? "user" : "assistant", text: "第\(i)句 " + String(repeating: "啊", count: 30)) }
        await l.record(role: "assistant", text: "第49句 " + String(repeating: "啊", count: 30))   // duplicate final
        let n = await l.turnCount
        XCTAssertEqual(n, 50)
        let s = await l.summary(maxChars: 400)
        XCTAssertLessThanOrEqual(s.count, 400)
        XCTAssertTrue(s.contains("第49句"))
        XCTAssertFalse(s.contains("第0句"))
        let noTurns = await l.summary(includeTurns: false)
        XCTAssertEqual(noTurns, "")
    }

    func testHistoryPagingAndQuery() async {
        let l = ContextLedger()
        for i in 0..<25 { await l.record(role: "user", text: i == 3 ? "周报模板放在桌面" : "闲聊\(i)") }
        let p0 = await l.history(page: 0)
        XCTAssertEqual(p0.items.first?.text, "闲聊24")
        XCTAssertTrue(p0.hasMore)
        let p2 = await l.history(page: 2)
        XCTAssertEqual(p2.items.count, 5)
        XCTAssertFalse(p2.hasMore)
        let q = await l.history(query: "周报")
        XCTAssertEqual(q.items.map(\.text), ["周报模板放在桌面"])
    }

    func testNotesPersistPrivatelyAndAppearInSummary() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = dir.appendingPathComponent("notes.json")
        let l = ContextLedger(notesURL: url)
        try await l.writeNote(key: "称呼", text: "叫我小林")
        try await l.writeNote(key: "称呼", text: "不要用敬语", append: true)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let reloaded = ContextLedger(notesURL: url)
        let notes = await reloaded.allNotes()
        XCTAssertEqual(notes.first?.text, "叫我小林\n不要用敬语")
        let s = await reloaded.summary(includeTurns: false)
        XCTAssertTrue(s.contains("【记住的事】") && s.contains("小林"))
        try await reloaded.writeNote(key: "称呼", text: "")
        let after = await reloaded.allNotes()
        XCTAssertTrue(after.isEmpty)
    }

    func testActiveTasksInSummary() async {
        let l = ContextLedger()
        let id = TaskID("t1")
        await l.recordTask(TaskSnapshot(id: id, spec: TaskSpec(goal: "整理下载文件夹"), executorID: "codex",
                                        state: .running, lastProgress: nil, createdAt: Date(), updatedAt: Date()))
        let s = await l.summary(includeTurns: false)
        XCTAssertTrue(s.contains("整理下载文件夹"))
        await l.recordTask(TaskSnapshot(id: id, spec: TaskSpec(goal: "整理下载文件夹"), executorID: "codex",
                                        state: .succeeded(summary: "ok"), lastProgress: nil, createdAt: Date(), updatedAt: Date()))
        let done = await l.summary(includeTurns: false)
        XCTAssertFalse(done.contains("整理下载文件夹"))
    }
}
