import XCTest
@testable import Interaction
import UpdraftCore

final class FakeProvider: RealtimeProvider, @unchecked Sendable {
    let id = "fake"
    let acceptsFasterThanRealtimeAudio = true
    let events: AsyncStream<RealtimeEvent>
    let cont: AsyncStream<RealtimeEvent>.Continuation
    private let lock = NSLock()
    private var _log: [String] = []
    var log: [String] { lock.withLock { _log } }
    func record(_ s: String) { lock.withLock { _log.append(s) } }
    init() { (events, cont) = AsyncStream.makeStream(of: RealtimeEvent.self) }
    func connect(_ config: RealtimeSessionConfig) async throws { record("connect:\(config.tools.count)") }
    func sendAudio(_ pcm16k: Data) { record("audio:\(pcm16k.count)") }
    func sendFrame(_ frame: EncodedFrame) {}
    func injectContext(_ pack: ContextPack) async { record("context:\(pack.preRollTranscript ?? "")") }
    func injectNotice(_ text: String, priority: NoticePriority) async { record("notice:\(priority.rawValue):\(text)") }
    func sendToolResult(callID: String, outputJSON: String) async { record("result:\(callID):\(outputJSON)") }
    func interrupt() {}
    func close() async { record("close") }
}

struct FakeContext: ContextSource {
    func snapshot(for source: WakeSource) async -> ContextPack {
        ContextPack(wakeSource: source, preRollAudio: Data(count: 32), preRollTranscript: "把这个表格")
    }
    func liveFrames() -> AsyncStream<EncodedFrame> { AsyncStream { $0.finish() } }
}

final class OneShotExecutor: Executor, @unchecked Sendable {
    let id = "x"; let capabilities: ExecutorCaps = [.shell]
    func isAvailable() async -> Bool { true }
    func start(_ taskID: TaskID, _ spec: TaskSpec) -> AsyncThrowingStream<ExecEvent, Error> {
        AsyncThrowingStream { c in
            Task { try? await Task.sleep(nanoseconds: 30_000_000); c.yield(.done(summary: "表格已汇总")); c.finish() }
        }
    }
    func steer(_ taskID: TaskID, _ message: String) async throws {}
    func cancel(_ taskID: TaskID) async {}
}

func eventually(_ timeout: TimeInterval = 2, _ cond: () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end { if await cond() { return true }; try? await Task.sleep(nanoseconds: 10_000_000) }
    return false
}

final class InteractionTests: XCTestCase {
    func testWakeInjectsPrerollAndDelegationLoop() async throws {
        let p = FakeProvider(); let hub = TaskHub()
        await hub.register(OneShotExecutor())
        let ic = InteractionController(provider: p, hub: hub, context: FakeContext())
        await ic.start()
        try await ic.wake(.hotkey)
        let mode = await ic.mode
        XCTAssertEqual(mode, .active)
        XCTAssertEqual(Array(p.log.prefix(3)), ["connect:9", "audio:32", "context:把这个表格"])

        // model delegates
        p.cont.yield(.toolCall(callID: "c1", name: "delegate_task", argumentsJSON: #"{"goal":"汇总表格"}"#))
        var ok = await eventually { p.log.contains { $0.hasPrefix("result:c1:") && $0.contains("task_id") } }
        XCTAssertTrue(ok)
        // completion is spoken (user not speaking)
        ok = await eventually { p.log.contains { $0.hasPrefix("notice:1:") && $0.contains("表格已汇总") } }
        XCTAssertTrue(ok)
    }

    func testNoticeWaitsWhileUserSpeaks() async throws {
        let p = FakeProvider(); let hub = TaskHub()
        await hub.register(OneShotExecutor())
        let ic = InteractionController(provider: p, hub: hub)
        await ic.start()
        try await ic.wake(.click)
        await ic.onProvider(.userStartedSpeaking)
        _ = try await hub.delegate(TaskSpec(goal: "g"))
        var queued = await eventually { await ic.pendingNoticeCount == 1 }
        XCTAssertTrue(queued)
        XCTAssertFalse(p.log.contains { $0.hasPrefix("notice:") })
        await ic.onProvider(.userStoppedSpeaking)
        queued = await eventually { p.log.contains { $0.hasPrefix("notice:") } }
        XCTAssertTrue(queued)
    }

    func testStandbyQueuesNormalNewsUntilWake() async throws {
        let p = FakeProvider(); let hub = TaskHub()
        await hub.register(OneShotExecutor())
        let ic = InteractionController(provider: p, hub: hub)
        await ic.start()
        _ = try await hub.delegate(TaskSpec(goal: "g"))
        let queued = await eventually { await ic.pendingNoticeCount == 1 }
        XCTAssertTrue(queued)
        XCTAssertFalse(p.log.contains { $0.hasPrefix("connect") }, "normal news must not wake from standby")
        try await ic.wake(.hotkey)
        let spoken = await eventually { p.log.contains { $0.hasPrefix("notice:") } }
        XCTAssertTrue(spoken)
    }

    func testUnknownToolAndBadArgs() async {
        let ic = InteractionController(provider: FakeProvider(), hub: TaskHub())
        let r1 = await ic.handleTool(name: "nope", argumentsJSON: "{}")
        XCTAssertTrue(r1.contains("未知工具"))
        let r2 = await ic.handleTool(name: "delegate_task", argumentsJSON: "{}")
        XCTAssertTrue(r2.contains("缺少 goal"))
        let r3 = await ic.handleTool(name: "delegate_task", argumentsJSON: #"{"goal":"x"}"#)
        XCTAssertTrue(r3.contains("无法派发"), "no executors registered")
    }
}
