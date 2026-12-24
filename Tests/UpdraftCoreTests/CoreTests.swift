import XCTest
@testable import UpdraftCore

/// Scriptable fake executor.
final class FakeExecutor: Executor, @unchecked Sendable {
    let id: String
    let capabilities: ExecutorCaps
    var available = true
    var script: [ExecEvent]
    var stepDelayNs: UInt64 = 5_000_000
    private(set) var steered: [String] = []
    private(set) var cancelled: [TaskID] = []

    init(id: String, caps: ExecutorCaps = [.shell, .code], script: [ExecEvent]) {
        self.id = id; self.capabilities = caps; self.script = script
    }
    func isAvailable() async -> Bool { available }
    func start(_ taskID: TaskID, _ spec: TaskSpec) -> AsyncThrowingStream<ExecEvent, Error> {
        let script = self.script, delay = stepDelayNs
        return AsyncThrowingStream { cont in
            let t = Task {
                for e in script {
                    try? await Task.sleep(nanoseconds: delay)
                    if Task.isCancelled { break }
                    cont.yield(e)
                }
                cont.finish()
            }
            cont.onTermination = { _ in t.cancel() }
        }
    }
    func steer(_ taskID: TaskID, _ message: String) async throws { steered.append(message) }
    func cancel(_ taskID: TaskID) async { cancelled.append(taskID) }
    private(set) var decisions: [ConfirmDecision] = []
    func resolveConfirmation(_ taskID: TaskID, decision: ConfirmDecision) async throws {
        decisions.append(decision)
        try await resolveConfirmation(taskID, approved: decision != .deny)
    }
}

func waitFor(_ timeout: TimeInterval = 2, _ cond: @escaping () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if await cond() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return false
}

final class TaskHubTests: XCTestCase {
    func testDelegateRunsToSuccess() async throws {
        let hub = TaskHub()
        await hub.register(FakeExecutor(id: "fake", script: [.started(sessionRef: nil), .progress("step 1"), .done(summary: "ok")]))
        let id = try await hub.delegate(TaskSpec(goal: "do it"))
        let ok = await waitFor { await hub.snapshot(id)?.state == .succeeded(summary: "ok") }
        XCTAssertTrue(ok)
        let snap = await hub.snapshot(id)
        XCTAssertEqual(snap?.lastProgress, "step 1")
    }

    func testGUITaskSkipsNonGUIExecutor() async throws {
        let hub = TaskHub()
        await hub.register(FakeExecutor(id: "shell", caps: [.shell], script: [.done(summary: "s")]))
        await hub.register(FakeExecutor(id: "gui", caps: [.gui], script: [.done(summary: "g")]))
        let id = try await hub.delegate(TaskSpec(goal: "click", needsGUI: true))
        let snap = await hub.snapshot(id)
        XCTAssertEqual(snap?.executorID, "gui")
    }

    func testHintAndUnavailable() async throws {
        let hub = TaskHub()
        let a = FakeExecutor(id: "a", script: [.done(summary: "a")])
        let b = FakeExecutor(id: "b", script: [.done(summary: "b")])
        b.available = false
        await hub.register(a); await hub.register(b)
        let id = try await hub.delegate(TaskSpec(goal: "x", executorHint: "b"))
        let exec = await hub.snapshot(id)?.executorID
        XCTAssertEqual(exec, "a", "falls back when hinted executor is unavailable")

        a.available = false
        do { _ = try await hub.delegate(TaskSpec(goal: "y")); XCTFail("expected throw") }
        catch { XCTAssertEqual(error as? TaskHubError, .noExecutorAvailable("any")) }
    }

    func testAlwaysReachesTheExecutorOnlyWhenOffered() async throws {
        let hub = TaskHub()
        let ex = FakeExecutor(id: "f", script: [.needsConfirmation(prompt: "用 Chrome？", allowAlways: true),
                                               .needsConfirmation(prompt: "发送吗？"), .done(summary: "ok")])
        await hub.register(ex)
        let id = try await hub.delegate(TaskSpec(goal: "go"))
        var ok = await waitFor { await hub.snapshot(id)?.state == .waitingConfirmation(prompt: "用 Chrome？") }
        XCTAssertTrue(ok)
        try await hub.confirm(id, decision: .always)
        ok = await waitFor { await hub.snapshot(id)?.state == .waitingConfirmation(prompt: "发送吗？") }
        XCTAssertTrue(ok)
        try await hub.confirm(id, decision: .always)   // not offered → downgraded to once
        ok = await waitFor { await hub.snapshot(id)?.state == .succeeded(summary: "ok") }
        XCTAssertTrue(ok)
        XCTAssertEqual(ex.decisions, [.always, .once])
    }

    func testConfirmationApproveAndReject() async throws {
        let hub = TaskHub()
        let ex = FakeExecutor(id: "f", script: [.needsConfirmation(prompt: "发送吗？"), .done(summary: "sent")])
        await hub.register(ex)

        let id1 = try await hub.delegate(TaskSpec(goal: "send"))
        var ok = await waitFor { await hub.snapshot(id1)?.state == .waitingConfirmation(prompt: "发送吗？") }
        XCTAssertTrue(ok)
        try await hub.confirm(id1, approved: true)
        ok = await waitFor { await hub.snapshot(id1)?.state == .succeeded(summary: "sent") }
        XCTAssertTrue(ok)
        XCTAssertEqual(ex.steered.count, 1)

        let id2 = try await hub.delegate(TaskSpec(goal: "send again"))
        ok = await waitFor { if case .waitingConfirmation = await hub.snapshot(id2)?.state { return true }; return false }
        XCTAssertTrue(ok)
        try await hub.confirm(id2, approved: false)
        ok = await waitFor { await hub.snapshot(id2)?.state == .cancelled }
        XCTAssertTrue(ok)
        XCTAssertTrue(ex.cancelled.contains(id2))
    }

    func testCancelIsTerminalAndSticky() async throws {
        let hub = TaskHub()
        let ex = FakeExecutor(id: "slow", script: [.progress("1"), .progress("2"), .done(summary: "late")])
        ex.stepDelayNs = 100_000_000
        await hub.register(ex)
        let id = try await hub.delegate(TaskSpec(goal: "slow"))
        await hub.cancel(id)
        try? await Task.sleep(nanoseconds: 400_000_000)
        let state = await hub.snapshot(id)?.state
        XCTAssertEqual(state, .cancelled)
        let active = await hub.list()
        XCTAssertTrue(active.isEmpty)
    }

    func testEventsBroadcast() async throws {
        let hub = TaskHub()
        await hub.register(FakeExecutor(id: "f", script: [.progress("p"), .done(summary: "d")]))
        let stream = hub.events.subscribe()
        let collector = Task { () -> [String] in
            var seen: [String] = []
            for await e in stream {
                switch e {
                case .progress(_, let t): seen.append("progress:\(t)")
                case .taskChanged(let s): if case .succeeded = s.state { seen.append("done"); return seen }
                case .needsConfirmation: seen.append("confirm")
                }
            }
            return seen
        }
        _ = try await hub.delegate(TaskSpec(goal: "g"))
        let seen = await collector.value
        XCTAssertEqual(seen, ["progress:p", "done"])
    }
}

final class PolicyTests: XCTestCase {
    func testNoticeDecisions() {
        XCTAssertEqual(NoticePolicy.decide(.ambient, .init(mode: .active)), .hudOnly)
        XCTAssertEqual(NoticePolicy.decide(.normal, .init(mode: .active)), .speakNow)
        XCTAssertEqual(NoticePolicy.decide(.normal, .init(mode: .active, userSpeaking: true)), .speakWhenIdle)
        XCTAssertEqual(NoticePolicy.decide(.normal, .init(mode: .standby)), .hudOnly)
        XCTAssertEqual(NoticePolicy.decide(.normal, .init(mode: .standby, recentlyActive: true)), .wakeAndSpeak)
        XCTAssertEqual(NoticePolicy.decide(.normal, .init(mode: .standby, allowTaskWake: false, recentlyActive: true)), .hudOnly)
        XCTAssertEqual(NoticePolicy.decide(.urgent, .init(mode: .standby)), .wakeAndSpeak)
        XCTAssertEqual(NoticePolicy.decide(.urgent, .init(mode: .standby, allowTaskWake: false)), .hudOnly)
        XCTAssertEqual(NoticePolicy.decide(.urgent, .init(mode: .active, assistantSpeaking: true)), .speakNow)
    }

    func testSafetyGate() {
        let g = SafetyGate()
        XCTAssertEqual(g.check(.init(kind: "click", targetLabel: "Open")), .allow)
        if case .confirm = g.check(.init(kind: "click", targetLabel: "发送")) {} else { XCTFail() }
        if case .confirm = g.check(.init(kind: "click", targetLabel: "Delete Forever")) {} else { XCTFail() }
        if case .deny = g.check(.init(kind: "click", appBundleID: "com.1password.1password")) {} else { XCTFail() }
        if case .confirm = g.check(.init(kind: "press_key", appBundleID: "com.tencent.xinWeChat", text: "Return")) {} else { XCTFail() }
        XCTAssertEqual(g.check(.init(kind: "press_key", appBundleID: "com.apple.TextEdit", text: "Return")), .allow)
        if case .confirm = g.check(.init(kind: "press_key", text: "cmd+q")) {} else { XCTFail() }
    }

    func testContextPackSummary() {
        let t0 = Date(timeIntervalSince1970: 0)
        let pack = ContextPack(wakeSource: .hotkey, timeline: [
            .init(kind: .appActivated, at: t0, app: "Excel", detail: "Q4预算.xlsx"),
            .init(kind: .selection, at: t0.addingTimeInterval(2), app: "Excel", detail: "B2:B9"),
        ])
        let s = pack.timelineSummary()
        XCTAssertTrue(s.contains("appActivated @Excel: Q4预算.xlsx"))
        XCTAssertEqual(s.split(separator: "\n").count, 2)
    }
}

final class InputLeaseTests: XCTestCase {
    func testRules() async {
        let m = InputLeaseManager(userGrace: 1)
        let t = TaskID("t1")
        let now = Date()
        let l1 = await m.acquire(.executor(t), now: now)
        XCTAssertNotNil(l1)
        // another executor cannot preempt
        let l2 = await m.acquire(.executor(TaskID("t2")), now: now)
        XCTAssertNil(l2)
        // quick path preempts executor
        let q = await m.acquire(.quickPath, now: now)
        XCTAssertNotNil(q)
        let v1 = await m.isValid(l1!)
        XCTAssertFalse(v1)
        // user activity revokes and blocks for grace period
        await m.userActivity(now: now)
        let cur = await m.current
        XCTAssertNil(cur)
        let blocked = await m.acquire(.quickPath, now: now.addingTimeInterval(0.5))
        XCTAssertNil(blocked)
        let after = await m.acquire(.quickPath, now: now.addingTimeInterval(1.1))
        XCTAssertNotNil(after)
    }
}
