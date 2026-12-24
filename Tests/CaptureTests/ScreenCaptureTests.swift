import CoreVideo
import Geometry
import Synchronization
import UpdraftCore
import XCTest
@testable import Capture

private final class FakeScreen: ScreenSource {
    struct State {
        var exclusions: Set<String> = []
        var rates: [Int] = []
        var idle: (@Sendable (Date, UInt64) -> Void)?
        var callbacks: [@Sendable (RawFrame) -> Void] = []
        var failures: [@Sendable (Error) -> Void] = []
        var stops = 0
    }
    let state = Mutex(State())

    func start(displayID: UInt32?, fps: Int, excluding: Set<String>,
               failure: @escaping @Sendable (Error) -> Void,
               idle: @escaping @Sendable (Date, UInt64) -> Void,
               deliver: @escaping @Sendable (RawFrame) -> Void) async throws {
        state.withLock {
            $0.idle = idle
            $0.rates.append(fps)
            $0.exclusions = excluding
            $0.callbacks.append(deliver)
            $0.failures.append(failure)
        }
    }

    func setFPS(_ fps: Int) async throws { state.withLock { $0.rates.append(fps) } }
    func stop() async { state.withLock { $0.stops += 1 } }
}

private final class SlowJPEG: ScreenEncoding {
    let entered = Mutex(false)
    let resume = DispatchSemaphore(value: 0)

    func encode(_ raw: RawFrame) -> CapturedFrame? {
        if !entered.withLock({ old in defer { old = true }; return old }) {
            _ = resume.wait(timeout: .now() + 2)
        }
        let frame = EncodedFrame(jpeg: Data([1]), capturedAt: raw.capturedAt, displayID: 7, pixelWidth: 64,
                                 pixelHeight: 32, pointsPerPixel: 1)
        return CapturedFrame(frame: frame, meta: raw.meta, gray: Array(repeating: 0, count: 1024))
    }
}

@MainActor
final class ScreenCaptureTests: XCTestCase {
    private func frame(_ time: Double) throws -> RawFrame {
        var pixel: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 64, 32, kCVPixelFormatType_32BGRA, nil, &pixel)
        XCTAssertEqual(status, kCVReturnSuccess)
        let region = CGRect(x: -64, y: 0, width: 64, height: 32)
        let meta = try FrameMeta(pixelSize: region.size, quartzRegion: region, displayID: 7, layoutVersion: 42)
        return RawFrame(buffer: try XCTUnwrap(pixel), meta: meta, capturedAt: Date(timeIntervalSince1970: time))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    func testPointerSwitchesRatesWithoutLosingSecondaryRawFrame() async throws {
        let main = FakeScreen(), left = FakeScreen(), encoder = SlowJPEG()
        encoder.resume.signal()
        let pointer = Mutex(CGPoint(x: 10, y: 10))
        let connected = Mutex(true)
        let fence = DisplayFrameFence()
        let layout: @Sendable () throws -> DisplayLayout = {
            var screens: [(UInt32, CGRect, CGFloat)] = [(1, CGRect(x: 0, y: 0, width: 64, height: 32), 1)]
            if connected.withLock({ $0 }) {
                screens.append((7, CGRect(x: -64, y: 0, width: 64, height: 32), 1))
            }
            return try DisplayLayout(primaryID: 1, screens: screens, pointer: pointer.withLock { $0 }, fence: fence)
        }
        let capture = ScreenCapture(layout: layout, factory: { $0 == 1 ? main : left }, encoder: encoder)
        try await capture.start(active: false, excluding: ["secret"]) { _ in }
        XCTAssertEqual(main.state.withLock { $0.rates }, [2])
        XCTAssertEqual(left.state.withLock { $0.rates }, [1])
        XCTAssertEqual(left.state.withLock { $0.exclusions }, ["secret"])
        let displays = try layout().displays
        let raw = try frame(1)
        for (display, source) in zip(displays, [main, left]) {
            let meta = try FrameMeta(pixelSize: display.frame.size, quartzRegion: display.frame,
                                     displayID: display.displayID, layoutVersion: display.layoutVersion)
            let push = source.state.withLock { $0.callbacks[0] }
            push(RawFrame(buffer: raw.buffer, meta: meta, capturedAt: raw.capturedAt))
        }
        XCTAssertEqual(capture.latestRawFrames().count, 2)
        XCTAssertEqual(capture.latestRaw()?.meta.displayID, 1)
        pointer.withLock { $0.x = -1 }
        try await waitUntil { main.state.withLock { $0.rates.last == 1 } }
        XCTAssertEqual(left.state.withLock { $0.rates }, [1, 2])
        XCTAssertEqual(capture.latestRaw()?.meta.displayID, 7)
        try await capture.setActive(true)
        XCTAssertEqual(main.state.withLock { $0.rates }, [2, 1])
        XCTAssertEqual(left.state.withLock { $0.rates }, [1, 2, 5])
        connected.withLock { $0 = false }
        try await waitUntil { main.state.withLock { $0.callbacks.count == 2 } }
        XCTAssertEqual(left.state.withLock { $0.stops }, 1)
        XCTAssertTrue(capture.latestRawFrames().isEmpty)
        await capture.stop()
    }

    func testOnlyCurrentScreenSourceCanReportRuntimeLoss() async throws {
        let source = FakeScreen(), failures = Mutex(0)
        let scale = Mutex<CGFloat>(1)
        let fence = DisplayFrameFence()
        let capture = ScreenCapture(layout: {
            let rect = CGRect(x: 0, y: 0, width: 64, height: 32)
            return try DisplayLayout(primaryID: 1, screens: [(1, rect, scale.withLock { $0 })], fence: fence)
        }, factory: { _ in source }, encoder: SlowJPEG())
        let handler: @Sendable (Error) -> Void = { _ in failures.withLock { $0 += 1 } }
        capture.setFailureHandler(handler)
        try await capture.start(active: false, excluding: []) { _ in }
        let original = source.state.withLock { $0.failures[0] }
        scale.withLock { $0 = 2 }
        try await capture.setActive(true)
        let replacement = source.state.withLock { $0.failures[1] }
        original(ScreenError.missingDisplay)
        XCTAssertEqual(failures.withLock { $0 }, 0)
        replacement(ScreenError.missingDisplay)
        XCTAssertEqual(failures.withLock { $0 }, 1)
        await capture.stop()
        capture.setFailureHandler(handler)
        try await capture.start(active: false, excluding: []) { _ in }
        replacement(ScreenError.missingDisplay)
        XCTAssertEqual(failures.withLock { $0 }, 1)
        await capture.stop()
    }

    func testRegionWatchReceivesRawChangesAcrossScreenRecovery() async throws {
        let source = FakeScreen(), encoder = SlowJPEG()
        let recorder = PreRollRecorder(audio: RecorderAudio(), screen: ScreenCapture(source: source, encoder: encoder),
                                       monitor: RecorderTimeline(), frontmostPID: { nil })
        let center = NotificationCenter()
        recorder.screenRecovery = ScreenRecoveryMonitor(workspace: center, displays: center,
                                                        interval: .milliseconds(30))
        try await recorder.start(mode: .active)
        let dark = try frame(1), light = try frame(2)
        for (raw, byte) in [(dark, Int32(0)), (light, Int32(255))] {
            XCTAssertEqual(CVPixelBufferLockBaseAddress(raw.buffer, []), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(raw.buffer, []) }
            memset(try XCTUnwrap(CVPixelBufferGetBaseAddress(raw.buffer)), byte,
                   CVPixelBufferGetBytesPerRow(raw.buffer) * CVPixelBufferGetHeight(raw.buffer))
        }
        let changes = recorder.watchRegion(dark.meta.quartzRegion, minInterval: .zero)
        let timeout = Task { try await Task.sleep(for: .seconds(2)); recorder.pause() }
        defer { encoder.resume.signal(); timeout.cancel(); recorder.pause() }
        var events = changes.makeAsyncIterator()
        for attempt in 0...1 {
            try await waitUntil { source.state.withLock { $0.callbacks.count > attempt } }
            let push = try XCTUnwrap(source.state.withLock { $0.callbacks.last })
            push(dark)
            push(light)
            let change = await events.next()
            XCTAssertEqual(change?.score, 1)
            if attempt == 0 {
                let fail = try XCTUnwrap(source.state.withLock { $0.failures.first })
                fail(ScreenError.missingDisplay)
            }
        }
        XCTAssertTrue(recorder.recentFrames().isEmpty)
        await recorder.stop()
        XCTAssertEqual(source.state.withLock { $0.stops }, 2)
    }

    func testQueueKeepsNewestAndRawBypassesBlockedJPEG() async throws {
        let source = FakeScreen(), encoder = SlowJPEG()
        let capture = ScreenCapture(source: source, encoder: encoder)
        let seen = Mutex<[Date]>([])
        try await capture.start(active: false, excluding: ["secret"]) { frame in
            seen.withLock { $0.append(frame.frame.capturedAt) }
        }
        try await capture.setActive(true)
        XCTAssertEqual(source.state.withLock { $0.exclusions }, ["secret"])
        XCTAssertEqual(source.state.withLock { $0.rates }, [2, 5])
        let push = source.state.withLock { $0.callbacks[0] }
        let first = try frame(1), last = try frame(3)
        push(first)
        try await waitUntil { encoder.entered.withLock { $0 } }
        push(try frame(2))
        push(last)
        XCTAssertEqual(capture.latestRaw()?.meta, last.meta)
        XCTAssertEqual(capture.latestRaw()?.capturedAt, last.capturedAt)
        encoder.resume.signal()
        try await waitUntil { seen.withLock { $0.count == 2 } }
        XCTAssertEqual(seen.withLock { $0 }, [first.capturedAt, last.capturedAt])
        await capture.stop()
        XCTAssertNil(capture.latestRaw())
    }

    func testWipeRejectsInFlightAndLateFramesAfterRestart() async throws {
        let source = FakeScreen(), encoder = SlowJPEG()
        let capture = ScreenCapture(source: source, encoder: encoder)
        let seen = Mutex<[Date]>([])
        let record: @Sendable (CapturedFrame) -> Void = { frame in
            seen.withLock { $0.append(frame.frame.capturedAt) }
        }
        try await capture.start(active: true, excluding: [], onFrame: record)
        let old = source.state.withLock { $0.callbacks[0] }
        old(try frame(1))
        try await waitUntil { encoder.entered.withLock { $0 } }
        capture.wipe()
        old(try frame(2))
        XCTAssertNil(capture.latestRaw())
        await capture.stop()
        try await capture.start(active: false, excluding: [], onFrame: record)
        old(try frame(3))
        XCTAssertNil(capture.latestRaw())
        let fresh = try frame(4)
        source.state.withLock { $0.callbacks[1] }(fresh)
        encoder.resume.signal()
        try await waitUntil { seen.withLock { !$0.isEmpty } }
        XCTAssertEqual(seen.withLock { $0 }, [fresh.capturedAt])
        await capture.stop()
    }

    func testIdleReusesOnlyCurrentLayoutAndSession() async throws {
        let source = FakeScreen(), encoder = SlowJPEG()
        encoder.resume.signal()
        let capture = ScreenCapture(source: source, encoder: encoder)
        let seen = Mutex<[Date]>([])
        try await capture.start(active: false, excluding: []) { frame in
            seen.withLock { $0.append(frame.frame.capturedAt) }
        }
        let idle = try XCTUnwrap(source.state.withLock { $0.idle })
        let first = try frame(1)
        let later = first.capturedAt.addingTimeInterval(1)
        idle(first.capturedAt, 42)
        source.state.withLock { $0.callbacks[0] }(first)
        try await waitUntil { seen.withLock { $0.count == 1 } }
        idle(later, 43)
        try await waitUntil {
            if seen.withLock({ $0.count == 1 }) { idle(later, 42) }
            return seen.withLock { $0.count == 2 }
        }
        await capture.stop()
        idle(later, 42)
        XCTAssertEqual(seen.withLock { $0 }, [first.capturedAt, later])
    }

    func testPolicyExcludesOverlaySensitiveAndUnknownProcesses() {
        let policy = ScreenPolicy(excluded: ["secret"], ownPID: 12)
        XCTAssertFalse(policy.allows(pid: 12, bundle: "overlay"))
        XCTAssertFalse(policy.allows(pid: 13, bundle: "secret"))
        XCTAssertFalse(policy.allows(pid: 14, bundle: ""))
        XCTAssertTrue(policy.allows(pid: 15, bundle: "allowed"))
        let display = DisplayInfo(displayID: 7, frame: CGRect(x: -900, y: 0, width: 900, height: 1440),
                                  backingScale: 2, layoutVersion: 1)
        XCTAssertEqual(ScreenPolicy.size(for: display), CGSize(width: 800, height: 1280))
    }
}
