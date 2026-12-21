import CoreGraphics
import Foundation
import Triggers
import UpdraftCore
import XCTest

private final class FakePresenceProbe: PresenceProbe, @unchecked Sendable {
    struct State: Sendable {
        var idleSeconds: Double = 0
        var screenLocked = false
        var frontmost: (pid: pid_t, bundleID: String?)? = (pid: 42, bundleID: "com.apple.Safari")
        var windowsByPID: [pid_t: [CGRect]] = [:]
        var displays: [CGRect] = [CGRect(x: 0, y: 0, width: 1440, height: 900)]
        var capturingPIDs: [pid_t]? = []
        var displayHolders: [pid_t]? = []
        var paths: [pid_t: String] = [:]
        var bundles: [pid_t: String] = [:]
    }

    private let lock = NSLock()
    private var state: State
    private var _windowCalls = 0
    private var _idleCalls = 0

    init(_ state: State = State()) {
        self.state = state
    }

    var windowCalls: Int { lock.withLock { _windowCalls } }
    var idleCalls: Int { lock.withLock { _idleCalls } }

    func update(_ body: (inout State) -> Void) {
        lock.withLock { body(&state) }
    }

    func hidIdleSeconds() -> Double {
        lock.withLock {
            _idleCalls += 1
            return state.idleSeconds
        }
    }

    func screenLocked() -> Bool {
        lock.withLock { state.screenLocked }
    }

    func frontmost() -> (pid: pid_t, bundleID: String?)? {
        lock.withLock { state.frontmost }
    }

    func windowBounds(pid: pid_t) -> [CGRect] {
        lock.withLock {
            _windowCalls += 1
            return state.windowsByPID[pid] ?? []
        }
    }

    func displayBounds() -> [CGRect] {
        lock.withLock { state.displays }
    }

    func displayAwakeHolders() -> [pid_t]? { lock.withLock { state.displayHolders } }
    func executablePath(pid: pid_t) -> String? { lock.withLock { state.paths[pid] } }
    func bundlePath(pid: pid_t) -> String? { lock.withLock { state.bundles[pid] } }

    func processesCapturingInput() -> [pid_t]? {
        lock.withLock { state.capturingPIDs }
    }
}

private actor SignalCollector {
    private(set) var items: [PresenceSignals] = []
    func append(_ s: PresenceSignals) { items.append(s) }
}

final class PresenceMonitorTests: XCTestCase {
    func testFullscreenMath() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let secondary = CGRect(x: 1440, y: 0, width: 1920, height: 1080)

        XCTAssertTrue(PresenceMonitor.isFullscreen(window: [primary], displays: [primary]))
        XCTAssertTrue(PresenceMonitor.isFullscreen(
            window: [CGRect(x: 1, y: 1, width: 1438, height: 898)],
            displays: [primary]
        ))
        XCTAssertTrue(PresenceMonitor.isFullscreen(
            window: [CGRect(x: -2, y: 2, width: 1444, height: 896)],
            displays: [primary]
        ))
        XCTAssertFalse(PresenceMonitor.isFullscreen(
            window: [CGRect(x: 3, y: 0, width: 1437, height: 900)],
            displays: [primary]
        ))
        XCTAssertFalse(PresenceMonitor.isFullscreen(
            window: [CGRect(x: 0, y: 0, width: 720, height: 900)],
            displays: [primary]
        ))
        XCTAssertFalse(PresenceMonitor.isFullscreen(
            window: [CGRect(x: 0, y: 0, width: 1440, height: 38)],
            displays: [primary]
        ))
        XCTAssertFalse(PresenceMonitor.isFullscreen(
            window: [CGRect(x: 0, y: 0, width: 40, height: 40)],
            displays: [CGRect(x: 0, y: 0, width: 40, height: 40)]
        ))
        XCTAssertTrue(PresenceMonitor.isFullscreen(
            window: [CGRect(x: 100, y: 100, width: 500, height: 400), secondary],
            displays: [primary, secondary]
        ))
        XCTAssertFalse(PresenceMonitor.isFullscreen(window: [], displays: [primary]))
        XCTAssertFalse(PresenceMonitor.isFullscreen(window: [primary], displays: []))
        XCTAssertFalse(PresenceMonitor.isFullscreen(window: [], displays: []))
    }

    func testMicExcludesOwnPIDsAndHandlesNil() {
        let probe = FakePresenceProbe()
        let monitor = PresenceMonitor(probe: probe, ownPIDs: { [100, 101] })

        probe.update { $0.capturingPIDs = [100, 101] }
        XCTAssertFalse(monitor.sample().micInUseByOthers)

        probe.update { $0.capturingPIDs = [100, 202] }
        XCTAssertTrue(monitor.sample().micInUseByOthers)

        probe.update { $0.capturingPIDs = [] }
        XCTAssertFalse(monitor.sample().micInUseByOthers)

        probe.update { $0.capturingPIDs = nil }
        XCTAssertFalse(monitor.sample().micInUseByOthers)
    }

    func testSampleSkipsWindowQueryWhenNoFrontmostApp() {
        let probe = FakePresenceProbe()
        probe.update { $0.frontmost = nil }
        let monitor = PresenceMonitor(probe: probe)

        let sampled = monitor.sample()
        XCTAssertNil(sampled.frontBundleID)
        XCTAssertFalse(sampled.frontIsFullscreen)
        XCTAssertEqual(probe.windowCalls, 0)
    }

    func testChangesYieldsOnlyOnCoarseTransitions() async throws {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let probe = FakePresenceProbe(.init(
            idleSeconds: 1,
            screenLocked: false,
            frontmost: (pid: 42, bundleID: "com.apple.Safari"),
            windowsByPID: [42: [CGRect(x: 0, y: 0, width: 800, height: 600)]],
            displays: [display],
            capturingPIDs: []
        ))
        let monitor = PresenceMonitor(probe: probe, ownPIDs: { [100] }, fullscreenTTL: 0)
        let collector = SignalCollector()

        let consumer = Task {
            for await signal in monitor.changes(every: .milliseconds(10)) {
                await collector.append(signal)
            }
        }
        defer { consumer.cancel() }

        func waitForCount(_ expected: Int, timeout: Duration = .milliseconds(300)) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while await collector.items.count < expected {
                if clock.now >= deadline {
                    let actual = await collector.items.count
                    XCTFail("Timed out waiting for \(expected) signals; got \(actual)")
                    return
                }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        try await waitForCount(1)

        // Idle changes within the same (<5 s) bucket must not emit.
        probe.update { $0.idleSeconds = 2.5 }
        try await Task.sleep(for: .milliseconds(35))
        probe.update { $0.idleSeconds = 4.9 }
        try await Task.sleep(for: .milliseconds(35))
        let countAfterSameBucket = await collector.items.count
        XCTAssertEqual(countAfterSameBucket, 1)

        // Crossing into the <60 s bucket emits.
        probe.update { $0.idleSeconds = 5.0 }
        try await waitForCount(2)

        // Moving within <60 s must not emit.
        probe.update { $0.idleSeconds = 59.9 }
        try await Task.sleep(for: .milliseconds(35))
        let countStillBrief = await collector.items.count
        XCTAssertEqual(countStillBrief, 2)

        // Crossing into <300 s and >=300 s emits each time.
        probe.update { $0.idleSeconds = 60.0 }
        try await waitForCount(3)
        probe.update { $0.idleSeconds = 300.0 }
        try await waitForCount(4)

        // Lock, front app, fullscreen, and mic changes each emit.
        probe.update { $0.screenLocked = true }
        try await waitForCount(5)

        probe.update { $0.frontmost = (pid: 77, bundleID: "com.apple.Terminal") }
        try await waitForCount(6)

        probe.update { $0.windowsByPID[77] = [display] }
        try await waitForCount(7)

        probe.update { $0.capturingPIDs = [555] }
        try await waitForCount(8)

        let items = await collector.items
        XCTAssertEqual(items.count, 8)
        XCTAssertEqual(items[0].frontBundleID, "com.apple.Safari")
        XCTAssertEqual(items[4].screenLocked, true)
        XCTAssertEqual(items[5].frontBundleID, "com.apple.Terminal")
        XCTAssertEqual(items[6].frontIsFullscreen, true)
        XCTAssertEqual(items[7].micInUseByOthers, true)

        // Cancelling the consumer stops the polling task.
        consumer.cancel()
        try await Task.sleep(for: .milliseconds(30))
        let callsAfterCancel = probe.idleCalls
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(probe.idleCalls, callsAfterCancel)
    }

    func testLivePresenceProbeSmoke() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["UPDRAFT_LIVE_PRESENCE"] == "1",
            "Set UPDRAFT_LIVE_PRESENCE=1 to run live probe smoke test"
        )
        let probe = LivePresenceProbe()
        let monitor = PresenceMonitor(probe: probe)
        let sampled = monitor.sample()
        XCTAssertTrue(sampled.idleSeconds.isFinite)
        XCTAssertGreaterThanOrEqual(sampled.idleSeconds, 0)
        XCTAssertGreaterThanOrEqual(probe.displayBounds().count, 0)
    }
}


final class PresenceMonitorReviewTests: XCTestCase {
    func testOwnPostedInputDoesNotLookLikeTheUserComingBack() {
        let probe = FakePresenceProbe(.init(idleSeconds: 400))
        let windows = AgentInputWindows()
        let monitor = PresenceMonitor(probe: probe, agentInput: windows)
        let t0 = Date()
        XCTAssertEqual(monitor.sample(now: t0).idleSeconds, 400, accuracy: 0.01)
        // We drag a slider at t0+10…t0+11: the HID idle timer resets to ~0.
        windows.add(t0.addingTimeInterval(10)...t0.addingTimeInterval(11))
        probe.update { $0.idleSeconds = 1 }
        let during = monitor.sample(now: t0.addingTimeInterval(12)).idleSeconds
        XCTAssertGreaterThanOrEqual(during, 400, "still away: that input was ours")
        // Then the user really touches the mouse.
        probe.update { $0.idleSeconds = 0.5 }
        XCTAssertEqual(monitor.sample(now: t0.addingTimeInterval(30)).idleSeconds, 0.5, accuracy: 0.01)
    }

    func testDisplayKeptAwakeByTheFrontAppOrItsHelper() {
        let probe = FakePresenceProbe(.init(idleSeconds: 120))
        probe.update {
            $0.frontmost = (pid: 42, bundleID: "com.google.Chrome")
            $0.bundles[42] = "/Applications/Google Chrome.app"
            $0.paths[77] = "/Applications/Google Chrome.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"
            $0.paths[88] = "/usr/bin/caffeinate"
            $0.displayHolders = [88]
        }
        XCTAssertFalse(PresenceMonitor(probe: probe).sample().frontKeepsDisplayAwake, "caffeinate is not the user watching")
        probe.update { $0.displayHolders = [88, 77] }
        XCTAssertTrue(PresenceMonitor(probe: probe).sample().frontKeepsDisplayAwake, "the browser's helper plays video")
        probe.update { $0.idleSeconds = 5 }
        XCTAssertFalse(PresenceMonitor(probe: probe).sample().frontKeepsDisplayAwake, "only checked once idle a while")
    }

    func testFullscreenWindowListIsCached() {
        let probe = FakePresenceProbe(.init(idleSeconds: 1))
        let monitor = PresenceMonitor(probe: probe)
        let t0 = Date()
        _ = monitor.sample(now: t0)
        _ = monitor.sample(now: t0.addingTimeInterval(1))
        _ = monitor.sample(now: t0.addingTimeInterval(2))
        XCTAssertEqual(probe.windowCalls, 1)
        _ = monitor.sample(now: t0.addingTimeInterval(6))
        XCTAssertEqual(probe.windowCalls, 2, "refreshed after a few seconds")
        probe.update { $0.frontmost = (pid: 7, bundleID: "com.apple.Keynote") }
        _ = monitor.sample(now: t0.addingTimeInterval(6.5))
        XCTAssertEqual(probe.windowCalls, 3, "and right away when the front app changes")
    }
}
