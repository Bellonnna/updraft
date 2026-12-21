import XCTest
@testable import Interaction
@testable import UpdraftCore

final class RecordingHUD: HUDSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _notices: [(String, Bool)] = []
    private var _clicks: [@Sendable () -> Void] = []
    private var _toasts: [String] = []
    private var _clears = 0
    var notices: [(text: String, sound: Bool)] { lock.withLock { _notices.map { ($0.0, $0.1) } } }
    var toasts: [String] { lock.withLock { _toasts } }
    var clears: Int { lock.withLock { _clears } }
    func setState(_ s: HUDState) async {}
    func toast(_ text: String) async { lock.withLock { _toasts.append(text) } }
    func clearNotice() async { lock.withLock { _clears += 1 } }
    func showTasks(_ tasks: [TaskSnapshot]) async {}
    func notice(_ text: String, sound: Bool, onClick: @escaping @Sendable () -> Void) async {
        lock.withLock { _notices.append((text, sound)); _clicks.append(onClick) }
    }
    func click(_ i: Int) { lock.withLock { _clicks[i] }() }
}

/// Delegated work reaches the user the way their situation allows: a quiet card while they work in another app,
/// held while they are away, silent during a call; clicking the card wakes us to say it.
final class PresenceDeliveryTests: XCTestCase {
    func make(_ tweak: (inout InteractionController.Settings) -> Void = { _ in })
        async -> (FakeProvider, TaskHub, InteractionController, RecordingHUD) {
        let p = FakeProvider(); let hub = TaskHub(); let hud = RecordingHUD()
        await hub.register(OneShotExecutor())
        var settings = InteractionController.Settings()
        tweak(&settings)
        let ic = InteractionController(provider: p, hub: hub, hud: hud, settings: settings)
        await ic.start()
        return (p, hub, ic, hud)
    }

    func testBusyInFullscreenGetsOneQuietCardAndClickWakes() async throws {
        let (p, hub, ic, hud) = await make()
        await ic.updatePresence(PresenceSignals(idleSeconds: 1, frontBundleID: "com.apple.Keynote", frontIsFullscreen: true))
        let presence = await ic.presence
        XCTAssertEqual(presence, .busy(fullscreen: true))
        _ = try await hub.delegate(TaskSpec(goal: "汇总表格"))
        var shown = await eventually { hud.notices.count == 1 }
        XCTAssertTrue(shown)
        XCTAssertEqual(hud.notices.first?.text, "表格已汇总", "the card says the result, not the process")
        XCTAssertEqual(hud.notices.first?.sound, true)
        XCTAssertFalse(p.log.contains { $0.hasPrefix("connect") }, "a busy user is not spoken to unasked")
        hud.click(0)
        shown = await eventually { p.log.contains { $0.hasPrefix("notice:") && $0.contains("表格已汇总") } }
        XCTAssertTrue(shown, "clicking the card wakes us and the result is said")
        XCTAssertGreaterThanOrEqual(hud.clears, 1, "once said, the card goes away")
    }

    func testClickUsesTheAppsWakePath() async throws {
        let (_, hub, ic, hud) = await make()
        let woke = WakeLog()
        await ic.setWakeRequester { woke.add($0) }
        await ic.updatePresence(PresenceSignals(idleSeconds: 1, frontIsFullscreen: true))
        _ = try await hub.delegate(TaskSpec(goal: "g"))
        _ = await eventually { hud.notices.count == 1 }
        hud.click(0)
        let ok = await eventually { woke.sources == [.click] }
        XCTAssertTrue(ok)
    }

    func testNoProgressToastsOverABusyUser() async throws {
        let (_, _, ic, hud) = await make()
        await ic.updatePresence(PresenceSignals(idleSeconds: 1, frontIsFullscreen: true))
        await ic.onHub(.progress(TaskID("t9"), "调用工具：读文件"))
        XCTAssertTrue(hud.toasts.isEmpty)
        try await ic.wake(.hotkey)
        await ic.onHub(.progress(TaskID("t9"), "调用工具：写文件"))
        XCTAssertEqual(hud.toasts.count, 1, "while talking with us, progress may show")
    }

    func testStayingInTheSameAppAfterDelegatingIsStillTogether() async throws {
        let (p, hub, ic, hud) = await make()
        await ic.updatePresence(PresenceSignals(idleSeconds: 1, frontBundleID: "com.apple.dt.Xcode"))
        try await ic.wake(.hotkey)
        await ic.onProvider(.userStartedSpeaking)
        await ic.onProvider(.userStoppedSpeaking)
        await ic.goStandby()
        _ = try await hub.delegate(TaskSpec(goal: "g"))
        let spoken = await eventually { p.log.contains { $0.hasPrefix("notice:") && $0.contains("表格已汇总") } }
        XCTAssertTrue(spoken, "they are still here waiting: say it")
        XCTAssertTrue(hud.notices.isEmpty)
    }

    func testStandbyClosesTheConnectionButNotOneBeingUsed() async throws {
        let (p, _, ic, _) = await make { $0.standbyDisconnectAfter = 0.3 }
        try await ic.wake(.hotkey)
        await ic.goStandby()
        let closed = await eventually(4) { p.log.filter { $0 == "close" }.count == 1 }
        XCTAssertTrue(closed, "idle standby drops the connection")
        try await ic.wake(.hotkey)                  // reconnects
        try await Task.sleep(nanoseconds: 1_500_000_000)
        XCTAssertEqual(p.log.filter { $0 == "close" }.count, 1, "an active session is never closed by the standby timer")
        let mode = await ic.mode
        XCTAssertEqual(mode, .active)
    }

    func testAwayHoldsNewsUntilReturn() async throws {
        let (p, hub, ic, hud) = await make()
        await ic.updatePresence(PresenceSignals(idleSeconds: 900))
        _ = try await hub.delegate(TaskSpec(goal: "g"))
        let held = await eventually { await ic.heldNoticeCount == 1 }
        XCTAssertTrue(held)
        XCTAssertTrue(hud.notices.isEmpty)
        XCTAssertFalse(p.log.contains { $0.hasPrefix("connect") })
        // Locked is still absent: nothing shown yet.
        await ic.updatePresence(PresenceSignals(idleSeconds: 950, screenLocked: true))
        XCTAssertTrue(hud.notices.isEmpty)
        // Back at the computer: one quiet card.
        await ic.updatePresence(PresenceSignals(idleSeconds: 0.5))
        let back = await eventually { hud.notices.count == 1 }
        XCTAssertTrue(back)
        XCTAssertEqual(hud.notices.first?.sound, false, "no chime right as they sit down")
        let count = await ic.heldNoticeCount
        XCTAssertEqual(count, 0)
    }

    func testShortMicBlipIsNotACall() async throws {
        let (_, _, ic, _) = await make()
        await ic.updatePresence(PresenceSignals(idleSeconds: 2, micInUseByOthers: true))
        let p = await ic.presence
        XCTAssertEqual(p, .busy(fullscreen: false), "a call needs the mic held for a few seconds")
    }

    func testCallGetsSilentCard() async throws {
        let (_, hub, ic, hud) = await make { $0.presenceThresholds.callAfter = 0 }
        await ic.updatePresence(PresenceSignals(idleSeconds: 2, micInUseByOthers: true))
        _ = try await hub.delegate(TaskSpec(goal: "g"))
        let shown = await eventually { hud.notices.count == 1 }
        XCTAssertTrue(shown)
        XCTAssertEqual(hud.notices.first?.sound, false)
    }

    func testTalkingWithUsStillUsesVoice() async throws {
        let (p, hub, ic, hud) = await make()
        await ic.updatePresence(PresenceSignals(idleSeconds: 1, frontIsFullscreen: true))
        try await ic.wake(.hotkey)
        let engaged = await ic.presence
        XCTAssertEqual(engaged, .engaged)
        _ = try await hub.delegate(TaskSpec(goal: "g"))
        let spoken = await eventually { p.log.contains { $0.hasPrefix("notice:") && $0.contains("表格已汇总") } }
        XCTAssertTrue(spoken)
        XCTAssertTrue(hud.notices.isEmpty)
    }

    final class WakeLog: @unchecked Sendable {
        private let lock = NSLock(); private var s: [WakeSource] = []
        func add(_ w: WakeSource) { lock.withLock { s.append(w) } }
        var sources: [WakeSource] { lock.withLock { s } }
    }

    func testNoticeLineIsOneSentenceAboutTheResult() {
        let spec = TaskSpec(goal: "整理下载文件夹")
        func snap(_ s: TaskState) -> HubEvent {
            .taskChanged(TaskSnapshot(id: TaskID("t1"), spec: spec, executorID: "x", state: s, lastProgress: nil, createdAt: Date(), updatedAt: Date()))
        }
        XCTAssertEqual(InteractionController.noticeLine(snap(.succeeded(summary: "下载文件夹已按类型分好"))), "下载文件夹已按类型分好")
        XCTAssertEqual(InteractionController.noticeLine(snap(.succeeded(summary: ""))), "「整理下载文件夹」做好了")
        XCTAssertEqual(InteractionController.noticeLine(snap(.failed(message: "磁盘已满"))), "「整理下载文件夹」没做成：磁盘已满")
        XCTAssertNil(InteractionController.noticeLine(.progress(TaskID("t1"), "50%")))
        let long = InteractionController.noticeLine(snap(.succeeded(summary: String(repeating: "很", count: 300))))
        XCTAssertEqual(long?.count, 120)
    }
}
