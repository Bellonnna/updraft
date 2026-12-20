import XCTest
@testable import Interaction
import UpdraftCore

final class LedgerIntegrationTests: XCTestCase {
    func testReconnectInjectsRecapButFirstSessionOnlyNotes() async throws {
        let p = FakeProvider()
        let ledger = ContextLedger()
        try await ledger.writeNote(key: "偏好", text: "回答要短")
        let ic = InteractionController(provider: p, hub: TaskHub(), ledger: ledger)
        await ic.start()
        try await ic.wake(.hotkey)
        await ic.onProvider(.userTranscript(text: "帮我看看这个报错", final: true))
        await ic.onProvider(.assistantTranscript(text: "是空指针", final: true))
        var notices = p.log.filter { $0.hasPrefix("notice:") }
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains("回答要短") && !notices[0].contains("报错"))

        await ic.onProvider(.disconnected(reason: "60 min limit"))
        try await ic.wake(.hotkey)
        notices = p.log.filter { $0.hasPrefix("notice:") }
        XCTAssertEqual(notices.count, 2)
        XCTAssertTrue(notices[1].contains("实时连接已重建") && notices[1].contains("帮我看看这个报错") && notices[1].contains("是空指针"))
        await ic.stop()
    }

    func testMemoryToolsRoundTrip() async throws {
        let p = FakeProvider()
        let ledger = ContextLedger()
        let ic = InteractionController(provider: p, hub: TaskHub(), ledger: ledger)
        try await ic.wake(.hotkey)
        await ic.onProvider(.userTranscript(text: "下周三交周报", final: true))
        let saved = await ic.handleTool(name: "remember", argumentsJSON: #"{"key":"截止","text":"周三交周报"}"#)
        XCTAssertTrue(saved.contains("saved"))
        let recall = await ic.handleTool(name: "recall_history", argumentsJSON: #"{"query":"周报"}"#)
        XCTAssertTrue(recall.contains("下周三交周报"))
        let tools = await ic.allTools.map(\.name)
        XCTAssertTrue(tools.contains("recall_history") && tools.contains("remember"))
        let plain = InteractionController(provider: FakeProvider(), hub: TaskHub())
        let plainTools = await plain.allTools.map(\.name)
        XCTAssertFalse(plainTools.contains("remember"))
        await ic.stop()
    }

    func testPrewarmConnectsWithoutActivatingAndExpires() async throws {
        let p = FakeProvider()
        var settings = InteractionController.Settings()
        settings.prewarmTTL = 0.5
        let ic = InteractionController(provider: p, hub: TaskHub(), settings: settings)
        await ic.start()
        await ic.prewarm()
        let mode = await ic.mode
        XCTAssertEqual(mode, .standby)
        XCTAssertEqual(p.log.filter { $0.hasPrefix("connect") }.count, 1)
        XCTAssertFalse(p.log.contains { $0.hasPrefix("audio") })
        try await Task.sleep(nanoseconds: 2_200_000_000)   // idle tick runs every 1 s
        XCTAssertTrue(p.log.contains("close"))
        // A wake after expiry reconnects.
        try await ic.wake(.hotkey)
        XCTAssertEqual(p.log.filter { $0.hasPrefix("connect") }.count, 2)
        await ic.stop()
    }

    func testWakeReusesPrewarmedConnection() async throws {
        let p = FakeProvider()
        let ic = InteractionController(provider: p, hub: TaskHub())
        await ic.prewarm()
        try await ic.wake(.wakeWord)
        XCTAssertEqual(p.log.filter { $0.hasPrefix("connect") }.count, 1)
        let mode = await ic.mode
        XCTAssertEqual(mode, .active)
        await ic.stop()
    }
}
