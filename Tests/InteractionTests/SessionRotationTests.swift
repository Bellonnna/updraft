import XCTest
@testable import Interaction
import UpdraftCore

/// A provider shaped like the real ones: `close()` echoes `.disconnected`. With `perConnectionStream` it behaves like
/// Cascade/Codex (a new events stream per connect, finished on close); without, like OpenAI/MOSS/GPT-Live (one stream
/// for its whole life).
final class EchoingProvider: RealtimeProvider, @unchecked Sendable {
    let id = "echo"
    let acceptsFasterThanRealtimeAudio = false
    private let lock = NSLock()
    private let perConnectionStream: Bool
    private var pair = AsyncStream.makeStream(of: RealtimeEvent.self)
    private var _log: [String] = []
    var log: [String] { lock.withLock { _log } }
    var connects: Int { log.filter { $0.hasPrefix("connect") }.count }
    var closes: Int { log.filter { $0 == "close" }.count }
    init(perConnectionStream: Bool) { self.perConnectionStream = perConnectionStream }
    private func record(_ s: String) { lock.withLock { _log.append(s) } }
    func yield(_ e: RealtimeEvent) { lock.withLock { pair.continuation }.yield(e) }

    var events: AsyncStream<RealtimeEvent> { lock.withLock { pair.stream } }
    func connect(_ config: RealtimeSessionConfig) async throws {
        if perConnectionStream { lock.withLock { pair = AsyncStream.makeStream(of: RealtimeEvent.self) } }
        record("connect")
    }
    func sendAudio(_ pcm16k: Data) {}
    func sendFrame(_ frame: EncodedFrame) {}
    func injectContext(_ pack: ContextPack) async {}
    func injectNotice(_ text: String, priority: NoticePriority) async { record("notice:\(text)") }
    func sendToolResult(callID: String, outputJSON: String) async { record("result:\(callID)") }
    func interrupt() {}
    func close() async {
        record("close")
        let c = lock.withLock { pair.continuation }
        c.yield(.disconnected(reason: "closed by client"))
        if perConnectionStream { c.finish() }
    }
}

final class SessionRotationTests: XCTestCase {
    private func settings(turns: Int = 2) -> InteractionController.Settings {
        var s = InteractionController.Settings()
        s.rotateAfterTurns = turns
        s.rotateQuietGap = 0
        s.idleToStandby = 3600
        return s
    }

    private func talk(_ ic: InteractionController, turns: Int) async {
        for _ in 0..<turns {
            await ic.onProvider(.userStartedSpeaking)
            await ic.onProvider(.userStoppedSpeaking)
            await ic.onProvider(.assistantTurnDone)
        }
    }

    func testRotatesAtQuietMomentAndKeepsServingEvents() async throws {
        for perConnection in [false, true] {
            let p = EchoingProvider(perConnectionStream: perConnection)
            let ledger = ContextLedger()
            await ledger.record(role: "user", text: "帮我整理一下周报")
            let ic = InteractionController(provider: p, hub: TaskHub(), ledger: ledger, settings: settings())
            await ic.start()
            try await ic.wake(.hotkey)
            await talk(ic, turns: 2)
            await ic.rotateIfDue()

            XCTAssertEqual(p.connects, 2, "perConnection=\(perConnection)")
            XCTAssertEqual(p.closes, 1)
            XCTAssertTrue(p.log.contains { $0.hasPrefix("notice:") && $0.contains("实时连接已重建") && $0.contains("周报") },
                          "the new session starts from the folded recap")
            // The close echo must not knock the fresh session into standby, and events of the new connection
            // must still reach the controller (no second consumer, no lost subscription).
            p.yield(.toolCall(callID: "after", name: "go_standby", argumentsJSON: "{}"))
            let served = await eventually { p.log.contains("result:after") }
            XCTAssertTrue(served, "perConnection=\(perConnection)")
            let stats = await ic.sessionStats
            XCTAssertEqual(stats.sessions, 2)
            await ic.stop()
        }
    }

    func testDoesNotRotateWhileReplyIsPendingOrUnderBudget() async throws {
        let p = EchoingProvider(perConnectionStream: false)
        let ic = InteractionController(provider: p, hub: TaskHub(), settings: settings(turns: 2))
        await ic.start()
        try await ic.wake(.hotkey)
        await talk(ic, turns: 1)
        await ic.rotateIfDue()
        XCTAssertEqual(p.closes, 0, "under budget")

        await ic.onProvider(.userStartedSpeaking)
        await ic.onProvider(.userStoppedSpeaking)   // budget reached, reply not in yet
        await ic.rotateIfDue()
        XCTAssertEqual(p.closes, 0, "a reply is still pending")

        await ic.onProvider(.assistantTurnDone)
        await ic.rotateIfDue()
        XCTAssertEqual(p.closes, 1)
        await ic.stop()
    }

    func testStandbyDropsAnOverBudgetSessionAndWakeStartsFresh() async throws {
        let p = EchoingProvider(perConnectionStream: false)
        let ic = InteractionController(provider: p, hub: TaskHub(), settings: settings(turns: 1))
        await ic.start()
        try await ic.wake(.hotkey)
        await talk(ic, turns: 1)
        await ic.goStandby()
        XCTAssertEqual(p.closes, 1)
        try await ic.wake(.hotkey)
        XCTAssertEqual(p.connects, 2)
        let mode = await ic.mode
        XCTAssertEqual(mode, .active)
        // Give the echo time to be processed: it must not drop the new session.
        try await Task.sleep(nanoseconds: 100_000_000)
        let still = await ic.mode
        XCTAssertEqual(still, .active)
        await ic.stop()
    }

    func testRealDropStillGoesToStandby() async throws {
        let p = EchoingProvider(perConnectionStream: false)
        let ic = InteractionController(provider: p, hub: TaskHub(), settings: settings(turns: 100))
        await ic.start()
        try await ic.wake(.hotkey)
        p.yield(.disconnected(reason: "server went away"))
        let standby = await eventually { await ic.mode == .standby }
        XCTAssertTrue(standby)
        try await ic.wake(.hotkey)   // reconnect must not add a second consumer to the same stream (that traps)
        p.yield(.toolCall(callID: "x", name: "go_standby", argumentsJSON: "{}"))
        let served = await eventually { p.log.contains("result:x") }
        XCTAssertTrue(served)
        await ic.stop()
    }
}

final class MicGateTests: XCTestCase {
    func testHeldAudioIsFlushedInOrderAfterTheSwap() {
        let g = MicGate(), p = FakeProvider()
        XCTAssertTrue(g.pass(Data(count: 1)))
        g.hold()
        XCTAssertFalse(g.pass(Data(count: 2)))
        XCTAssertFalse(g.pass(Data(count: 3)))
        g.release(to: p)
        XCTAssertEqual(p.log, ["audio:2", "audio:3"])
        XCTAssertTrue(g.pass(Data(count: 4)))
    }
}

final class TurnTimingTests: XCTestCase {
    final class Sink: @unchecked Sendable {
        private let lock = NSLock(); private var items: [TurnTiming] = []
        func add(_ t: TurnTiming) { lock.withLock { items.append(t) } }
        var all: [TurnTiming] { lock.withLock { items } }
    }

    func testOneTimingPerTurnWithSegments() async throws {
        let p = FakeProvider(), sink = Sink()
        let ic = InteractionController(provider: p, hub: TaskHub())
        await ic.setTurnTimingSink { sink.add($0) }
        try await ic.wake(.hotkey)
        await ic.onProvider(.userStartedSpeaking)
        await ic.onProvider(.userStoppedSpeaking)
        try await Task.sleep(nanoseconds: 20_000_000)
        await ic.onProvider(.toolCall(callID: "t", name: "list_tasks", argumentsJSON: "{}"))
        await ic.onProvider(.audioOut(Data(count: 4), sampleRate: 24_000))
        await ic.onProvider(.assistantTurnDone)
        XCTAssertTrue(sink.all.isEmpty, "reported when the next turn starts, not at the first done")
        await ic.onProvider(.userStartedSpeaking)
        let t = try XCTUnwrap(sink.all.first)
        XCTAssertEqual(sink.all.count, 1)
        XCTAssertEqual(t.tools.map(\.name), ["list_tasks"])
        XCTAssertGreaterThanOrEqual(t.tools[0].startMs, 15)
        XCTAssertNotNil(t.firstAudioMs)
        XCTAssertNotNil(t.lastDoneMs)
        XCTAssertFalse(t.interrupted)
        XCTAssertTrue(t.description.contains("list_tasks"))

        // A turn cut off before any reply is marked interrupted; standby flushes the open turn.
        await ic.onProvider(.userStoppedSpeaking)
        await ic.onProvider(.userStartedSpeaking)
        XCTAssertEqual(sink.all.count, 2)
        XCTAssertTrue(sink.all[1].interrupted)
        await ic.onProvider(.userStoppedSpeaking)
        await ic.goStandby()
        XCTAssertEqual(sink.all.count, 3)
    }
}
