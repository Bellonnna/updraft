import AppKit
@testable import Capture
import Geometry
import Synchronization
import UpdraftCore
import XCTest

final class RecorderAudio: AudioCapturing {
    enum Failure: Error { case missingMicrophone }
    struct State {
        var fail = false
        var bytes = Data()
        var data: (@Sendable (Data) -> Void)?
        var voice: (@Sendable (VoiceEvent) -> Void)?
        var modes: [Bool] = []
    }
    let state = Mutex(State())

    func start(active: Bool, onAudio: @escaping @Sendable (Data) -> Void,
               onVoice: @escaping @Sendable (VoiceEvent) -> Void) throws {
        if state.withLock({ $0.fail }) { throw Failure.missingMicrophone }
        state.withLock {
            $0.data = onAudio
            $0.voice = onVoice
            $0.modes.append(active)
        }
    }

    func send(_ byte: UInt8) {
        let block = Data(repeating: byte, count: 640)
        let callback = state.withLock { s in
            s.bytes.append(block)
            return s.data
        }
        callback?(block)
    }

    func setActive(_ active: Bool) { state.withLock { $0.modes.append(active) } }
    func stop() { state.withLock { $0 = State() } }
    func snapshot(lastSeconds: Double) -> Data { state.withLock { $0.bytes } }
}

final class RecorderScreen: ScreenCapturing {
    struct State {
        var failure: (@Sendable (Error) -> Void)?
        var starts = [Bool]()
        var modeChanges = [Bool]()
        var failModeChange = false
        var opening: (@Sendable () async -> Void)?
        var callback: (@Sendable (CapturedFrame) -> Void)?
        var denied = Set<String>()
        var fail = false
        var stopped = false
        var frames = [UInt32: RawFrame]()
    }
    let state = Mutex(State())

    func setFailureHandler(_ handler: (@Sendable (Error) -> Void)?) {
        state.withLock { $0.failure = handler }
    }

    func start(active: Bool, excluding: Set<String>,
               onFrame: @escaping @Sendable (CapturedFrame) -> Void) async throws {
        let fail = state.withLock {
            $0.starts.append(active)
            $0.callback = onFrame
            $0.denied = excluding
            $0.stopped = false
            return $0.fail
        }
        if fail { throw ScreenError.missingDisplay }
        let opening = state.withLock { $0.opening }
        await opening?()
    }

    func setActive(_ active: Bool) async throws {
        try state.withLock {
            $0.modeChanges.append(active)
            if $0.failModeChange { throw ScreenError.notRunning }
        }
    }
    func stop() async { state.withLock { $0.stopped = true } }
    let feed = MediaStream<RawFrame>(capacity: 4)
    func rawFrames() -> AsyncStream<RawFrame> { feed.stream() }
    func wipe() {
        state.withLock { $0.callback = nil; $0.frames.removeAll() }
        feed.finish()
    }
    func latestRaw() -> RawFrame? { state.withLock { $0.frames.values.first } }
    func latestRawFrames() -> [UInt32: RawFrame] { state.withLock { $0.frames } }
}

private final class RecorderWindows: WindowCaptureSource {
    let requests = Mutex([pid_t]())
    let level = Mutex<CGFloat?>(nil)
    let frame = CGRect(x: 15, y: 20, width: 96, height: 80)
    let gate = Mutex<(@Sendable () async -> Void)?>(nil)

    func windows(pid: Int32) async throws -> [CaptureWindow] {
        requests.withLock { $0.append(pid) }
        guard let value = level.withLock({ $0 }) else { return [] }
        return [CaptureWindow(pid: pid, bundleID: "editor", layer: 0, frame: frame, isOnScreen: true) {
            [self] _ in
            let wait = gate.withLock { $0 }
            await wait?()
            let ctx = try XCTUnwrap(CGContext(data: nil, width: 96, height: 80, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            ctx.setFillColor(gray: value, alpha: 1)
            ctx.fill(CGRect(origin: .zero, size: frame.size))
            return try XCTUnwrap(ctx.makeImage())
        }]
    }
}

@MainActor
final class RecorderTimeline: TimelineMonitoring {
    var pause: (@MainActor () -> Void)?
    var event: (@MainActor (TimelineEvent) -> Void)?
    var denied = Set<String>()

    func start(excluding: Set<String>, event: @escaping @MainActor (TimelineEvent) -> Void,
               pause: @escaping @MainActor () -> Void) {
        self.denied = excluding
        self.event = event
        self.pause = pause
    }
    func stop() { event = nil; pause = nil }
}

@MainActor
final class PreRollRecorderTests: XCTestCase {
    private let mic = RecorderAudio()
    private let screen = RecorderScreen()
    private let timeline = RecorderTimeline()
    private let workspace = NotificationCenter()
    private let displays = NotificationCenter()
    private let shots = TestDisplays()
    private let windows = RecorderWindows()
    private var pid: pid_t? = 1_000_000
    private let region = CGRect(x: 0, y: 0, width: 20, height: 20)

    private func recorder(interval: Duration = .seconds(30), audioRetry: Duration = .seconds(30)) -> PreRollRecorder {
        let recorder = PreRollRecorder(excluding: ["private"], audio: mic, screen: screen, monitor: timeline,
                                       audioRetryInterval: audioRetry, windowSource: windows, displaySource: shots,
                                       frontmostPID: { self.pid },
                                       layout: { [shots] in try shots.layout() })
        recorder.screenRecovery = ScreenRecoveryMonitor(workspace: workspace, displays: displays, interval: interval)
        return recorder
    }

    private func watch(_ recorder: PreRollRecorder) async throws -> Task<Void, Never> {
        let stream = recorder.watchRegion(region)
        let task = Task { for await _ in stream {} }
        try await waitUntil { self.screen.state.withLock { !$0.starts.isEmpty } }
        try await waitUntil { self.screen.state.withLock { !$0.fail } || recorder.screenError != nil }
        return task
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    private func frame(_ byte: UInt8, age: Double = 0) throws -> CapturedFrame {
        let meta = try FrameMeta(pixelSize: CGSize(width: 64, height: 32),
                                 quartzRegion: CGRect(x: 0, y: 0, width: 64, height: 32),
                                 displayID: 1, layoutVersion: 22)
        let encoded = EncodedFrame(jpeg: Data([byte]), capturedAt: Date().addingTimeInterval(-age),
                                   displayID: 1, pixelWidth: 64, pixelHeight: 32, pointsPerPixel: 1)
        return CapturedFrame(frame: encoded, meta: meta, gray: Array(repeating: byte, count: 1024))
    }

    func testWakePackAndActiveStreams() async throws {
        let recorder = recorder()
        windows.level.withLock { $0 = 0 }
        try await recorder.start(mode: .standby)
        let timeout = Task {
            try await Task.sleep(for: .seconds(2))
            recorder.pause()
        }
        defer { timeout.cancel() }
        var audio = recorder.micStream().makeAsyncIterator()
        var video = recorder.liveFrames().makeAsyncIterator()
        var voice = recorder.voiceEvents().makeAsyncIterator()
        XCTAssertEqual(timeline.denied, ["private"])
        await recorder.setLiveFPS(5)
        XCTAssertTrue(windows.requests.withLock { $0.isEmpty })
        XCTAssertTrue(screen.state.withLock { $0.starts.isEmpty })
        pid = getpid()
        mic.send(1)
        mic.state.withLock { $0.voice }?(.speechStart)
        let speech = await voice.next()
        XCTAssertEqual(speech, .speechStart)
        let pack = await recorder.contextPack(wakeSource: .hotkey)
        XCTAssertEqual(pack.frames.map(\.pixelWidth), [96])
        XCTAssertEqual(windows.requests.withLock { $0 }, [1_000_000])
        XCTAssertTrue(shots.requests.withLock { $0.isEmpty })
        XCTAssertEqual(pack.timeline.first?.detail, "speechStart")
        XCTAssertEqual(pack.preRollAudio?.count, 640)
        try await recorder.start(mode: .active)
        mic.send(2)
        windows.level.withLock { $0 = 1 }
        await recorder.setLiveFPS(5)
        let chunk = await audio.next()
        let live = await video.next()
        XCTAssertEqual(chunk?.first, 2)
        XCTAssertEqual(live?.gray, [UInt8](repeating: 255, count: 1024))
        XCTAssertEqual(live?.meta.layoutVersion, try shots.layout().layoutVersion)
        XCTAssertEqual(live?.meta.quartzRegion, windows.frame)
        XCTAssertTrue(screen.state.withLock { $0.starts.isEmpty })
        XCTAssertNil(recorder.latestRaw())
        windows.level.withLock { $0 = 0 }
        let fresh = await recorder.contextPack(wakeSource: .click)
        XCTAssertEqual(fresh.frames.map(\.jpeg), pack.frames.map(\.jpeg))
        try await recorder.start(mode: .standby)
        XCTAssertEqual(mic.state.withLock { $0.modes }, [false, true, false])
        XCTAssertTrue(recorder.recentFrames().isEmpty)
        await recorder.stop()
    }

    func testLiveSuppressesUnchangedFramesAndStopsOnZeroOrStandby() async throws {
        let recorder = recorder()
        windows.level.withLock { $0 = 0 }
        try await recorder.start(mode: .active)
        let timeout = Task { try await Task.sleep(for: .seconds(4)); recorder.pause() }
        defer { timeout.cancel(); recorder.pause() }
        var video = recorder.liveFrames().makeAsyncIterator()
        for standby in [false, true] {
            windows.level.withLock { $0 = 0 }
            await recorder.setLiveFPS(100)
            let first = await video.next()
            XCTAssertEqual(first?.gray.first, 0)
            let count = windows.requests.withLock { $0.count }
            try await waitUntil { self.windows.requests.withLock { $0.count >= count + 2 } }
            XCTAssertEqual(recorder.recentFrames().count, 1)
            windows.level.withLock { $0 = 1 }
            let changed = await video.next()
            XCTAssertEqual(changed?.gray.first, 255)
            if standby {
                try await recorder.start(mode: .standby)
                await recorder.setLiveFPS(10)
                try await recorder.start(mode: .active)
            } else {
                await recorder.setLiveFPS(0)
            }
            let stopped = windows.requests.withLock { $0.count }
            try await Task.sleep(for: .milliseconds(160))
            XCTAssertEqual(windows.requests.withLock { $0.count }, stopped)
            XCTAssertTrue(recorder.recentFrames().isEmpty)
        }
        XCTAssertTrue(screen.state.withLock { $0.starts.isEmpty })
    }

    func testLockDuringWakeScreenshotDropsOldAudioAndImage() async throws {
        let recorder = recorder()
        windows.level.withLock { $0 = 1 }
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        windows.gate.withLock { $0 = { for await _ in gate.stream { break } } }
        try await recorder.start(mode: .standby)
        mic.send(1)
        let pending = Task { await recorder.contextPack(wakeSource: .hotkey) }
        try await waitUntil { !self.windows.requests.withLock { $0.isEmpty } }
        timeline.pause?()
        try await recorder.start(mode: .active)
        gate.continuation.finish()
        let pack = await pending.value
        XCTAssertTrue(pack.frames.isEmpty)
        XCTAssertNil(pack.preRollAudio)
        XCTAssertTrue(shots.requests.withLock { $0.isEmpty })
        await recorder.stop()
    }

    func testWatchersShareStreamUntilLastCancellation() async throws {
        let recorder = recorder()
        try await recorder.start(mode: .standby)
        try await recorder.start(mode: .active)
        var invalid = recorder.watchRegion(.zero).makeAsyncIterator()
        let end = await invalid.next()
        XCTAssertNil(end)
        XCTAssertTrue(screen.state.withLock { $0.starts.isEmpty })
        let first = try await watch(recorder)
        let second = try await watch(recorder)
        first.cancel()
        await first.value
        try await recorder.start(mode: .standby)
        XCTAssertEqual(screen.state.withLock { $0.starts }, [true])
        XCTAssertFalse(screen.state.withLock { $0.stopped })
        XCTAssertEqual(screen.state.withLock { $0.denied }, ["private"])
        second.cancel()
        await second.value
        try await waitUntil { self.screen.state.withLock { $0.stopped } }
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        await recorder.stop()
        XCTAssertEqual(screen.state.withLock { $0.starts }, [true])
    }

    func testWakeAndLiveUsePointerDisplayWhenWindowUnavailable() async throws {
        let recorder = recorder()
        shots.pointer.withLock { $0 = CGPoint(x: -50, y: 0) }
        let raw = try shots.frames()
        shots.snapshots.withLock { $0 = raw }
        try await recorder.start(mode: .active)
        let pack = await recorder.contextPack(wakeSource: .hotkey)
        XCTAssertEqual(pack.frames.map(\.displayID), [2])
        await recorder.setLiveFPS(1)
        try await waitUntil { !recorder.recentFrames().isEmpty }
        XCTAssertEqual(recorder.recentFrames().first?.meta.quartzRegion, shots.left)
        XCTAssertEqual(shots.requests.withLock { $0 }, [[2], [2]])
        XCTAssertTrue(screen.state.withLock { $0.starts.isEmpty })
        await recorder.stop()
    }

    func testLockDropsQueuedDataAndRejectsOldCallbacksAcrossRestart() async throws {
        let recorder = recorder()
        try await recorder.start(mode: .active)
        var audio = recorder.micStream().makeAsyncIterator()
        var video = recorder.liveFrames().makeAsyncIterator()
        windows.level.withLock { $0 = 0 }
        await recorder.setLiveFPS(1)
        try await waitUntil { !recorder.recentFrames().isEmpty }
        let oldVoice = try XCTUnwrap(mic.state.withLock { $0.voice })
        let oldEvent = try XCTUnwrap(timeline.event)
        let lock = try XCTUnwrap(timeline.pause)
        mic.send(3)
        oldVoice(.speechStart)
        lock()
        XCTAssertEqual(recorder.mode, .off)
        XCTAssertTrue(mic.snapshot(lastSeconds: 10).isEmpty)
        XCTAssertTrue(recorder.recentFrames().isEmpty)
        let a = await audio.next()
        let v = await video.next()
        XCTAssertNil(a)
        XCTAssertNil(v)
        try await recorder.start(mode: .standby)
        windows.level.withLock { $0 = nil }
        oldVoice(.speechEnd)
        oldEvent(.init(kind: .windowTitle, at: Date(), detail: "stale"))
        lock()
        let pack = await recorder.contextPack(wakeSource: .click)
        XCTAssertEqual(recorder.mode, .standby)
        XCTAssertTrue(pack.timeline.isEmpty)
        XCTAssertTrue(pack.frames.isEmpty)
        XCTAssertNil(pack.preRollAudio)
        await recorder.stop()
    }

    func testMissingScreenKeepsAudioVoiceAndModesThenWakeRestoresFrames() async throws {
        let recorder = recorder()
        screen.state.withLock { $0.fail = true }
        try await recorder.start(mode: .standby)
        let listener = try await watch(recorder)
        defer { listener.cancel() }
        XCTAssertEqual(recorder.mode, .standby)
        XCTAssertNotNil(recorder.screenError)
        XCTAssertNotNil(timeline.event)
        mic.send(3)
        var voice = recorder.voiceEvents().makeAsyncIterator()
        let vad = try XCTUnwrap(mic.state.withLock { $0.voice })
        vad(.speechStart)
        let event = await voice.next()
        XCTAssertEqual(event, .speechStart)
        let before = await recorder.contextPack(wakeSource: .hotkey)
        XCTAssertEqual(before.preRollAudio?.first, 3)
        XCTAssertTrue(before.frames.isEmpty)
        XCTAssertEqual(before.timeline.first?.detail, "speechStart")
        try await recorder.start(mode: .active)
        XCTAssertEqual(recorder.mode, .active)
        XCTAssertNotNil(recorder.screenError)
        var audio = recorder.micStream().makeAsyncIterator()
        mic.send(7)
        let chunk = await audio.next()
        XCTAssertEqual(chunk?.first, 7)
        screen.state.withLock { $0.fail = false }
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        displays.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await waitUntil { recorder.screenError == nil }
        XCTAssertEqual(screen.state.withLock { $0.starts }, [false, true])
        XCTAssertEqual(screen.state.withLock { $0.denied }, ["private"])
        windows.level.withLock { $0 = 1 }
        let after = await recorder.contextPack(wakeSource: .hotkey)
        XCTAssertEqual(after.frames.first?.pixelWidth, 96)
        XCTAssertEqual(after.preRollAudio?.count, 1280)
        XCTAssertEqual(mic.state.withLock { $0.modes }, [false, true])
        await recorder.stop()
    }

    func testDisplaySleepAndRuntimeFailureDiscardOnlyVideoAndFenceLateCallbacks() async throws {
        let recorder = recorder()
        try await recorder.start(mode: .standby)
        let listener = try await watch(recorder)
        defer { listener.cancel() }
        let old = try XCTUnwrap(screen.state.withLock { $0.callback })
        let failure = try XCTUnwrap(screen.state.withLock { $0.failure })
        old(try frame(1))
        mic.send(2)
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        XCTAssertNotNil(recorder.screenError)
        XCTAssertEqual(recorder.mode, .standby)
        XCTAssertTrue(recorder.recentFrames().isEmpty)
        let pack = await recorder.contextPack(wakeSource: .hotkey)
        XCTAssertTrue(pack.frames.isEmpty)
        XCTAssertEqual(pack.preRollAudio?.first, 2)

        displays.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await waitUntil { recorder.screenError == nil }
        old(try frame(5))
        failure(ScreenError.notRunning)
        await Task.yield()
        XCTAssertNil(recorder.screenError)
        XCTAssertTrue(recorder.recentFrames().isEmpty)
        let current = try XCTUnwrap(screen.state.withLock { $0.failure })
        current(ScreenError.notRunning)
        try await waitUntil { recorder.screenError != nil }
        XCTAssertEqual(recorder.mode, .standby)
        XCTAssertNotNil(mic.state.withLock { $0.voice })
        await recorder.stop()
    }

    func testFPSFailureRecoversOnTimerWithoutRestartingAudio() async throws {
        let recorder = recorder(interval: .milliseconds(30))
        try await recorder.start(mode: .standby)
        let listener = try await watch(recorder)
        defer { listener.cancel() }
        screen.state.withLock { $0.failModeChange = true }
        try await recorder.start(mode: .active)
        XCTAssertEqual(recorder.mode, .active)
        XCTAssertNotNil(recorder.screenError)
        try await waitUntil { recorder.screenError == nil }
        XCTAssertEqual(screen.state.withLock { $0.starts }, [false, true])
        XCTAssertEqual(mic.state.withLock { $0.modes }, [false, true])
        await recorder.stop()
    }

    func testPauseAndOffCancelTimerAndNotificationRetries() async throws {
        let recorder = recorder(interval: .milliseconds(30))
        screen.state.withLock { $0.fail = true }
        for pause in [true, false] {
            try await recorder.start(mode: .standby)
            let listener = try await watch(recorder)
            defer { listener.cancel() }
            XCTAssertNotNil(recorder.screenError)
            if pause { recorder.pause() } else { try await recorder.start(mode: .off) }
            let count = screen.state.withLock { $0.starts.count }
            workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
            displays.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
            try await Task.sleep(for: .milliseconds(75))
            XCTAssertEqual(recorder.mode, .off)
            XCTAssertEqual(screen.state.withLock { $0.starts.count }, count)
        }
    }

    func testModeChangeDuringRetryUsesLatestMode() async throws {
        let recorder = recorder()
        screen.state.withLock { $0.fail = true }
        try await recorder.start(mode: .standby)
        let listener = try await watch(recorder)
        defer { listener.cancel() }
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        screen.state.withLock {
            $0.fail = false
            $0.opening = { for await _ in gate.stream { break } }
        }
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try await waitUntil { screen.state.withLock { $0.starts.count == 2 } }
        try await recorder.start(mode: .active)
        XCTAssertEqual(recorder.mode, .active)
        gate.continuation.finish()
        try await waitUntil { recorder.screenError == nil }
        XCTAssertEqual(screen.state.withLock { $0.modeChanges }, [true])
        await recorder.stop()
    }

    func testPauseWhileRetryOpensCannotReviveOldCapture() async throws {
        let recorder = recorder()
        screen.state.withLock { $0.fail = true }
        try await recorder.start(mode: .standby)
        let listener = try await watch(recorder)
        defer { listener.cancel() }
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        screen.state.withLock {
            $0.fail = false
            $0.opening = { for await _ in gate.stream { break } }
        }
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try await waitUntil { screen.state.withLock { $0.starts.count == 2 } }
        let stale = try XCTUnwrap(screen.state.withLock { $0.callback })
        let failure = try XCTUnwrap(screen.state.withLock { $0.failure })
        recorder.pause()
        gate.continuation.finish()
        await recorder.stop()
        XCTAssertTrue(screen.state.withLock { $0.stopped })
        XCTAssertEqual(recorder.mode, .off)
        screen.state.withLock { $0.opening = nil }
        try await recorder.start(mode: .active)
        stale(try frame(7))
        failure(ScreenError.missingDisplay)
        await Task.yield()
        XCTAssertNil(recorder.screenError)
        XCTAssertTrue(recorder.recentFrames().isEmpty)
        XCTAssertEqual(screen.state.withLock { $0.starts }, [false, false])
        await recorder.stop()
    }

    func testLayoutFailureDuringShotDegradesWithoutStoppingAudio() async throws {
        let recorder = PreRollRecorder(audio: mic, screen: screen, monitor: timeline,
                                       layout: { throw GeometryError.invalidLayout })
        try await recorder.start(mode: .standby)
        do {
            _ = try await recorder.shot(.display())
            XCTFail("Expected screenUnavailable")
        } catch VisionError.screenUnavailable {}
        XCTAssertNil(recorder.screenError)
        XCTAssertEqual(recorder.mode, .standby)
        mic.send(5)
        let pack = await recorder.contextPack(wakeSource: .hotkey)
        XCTAssertEqual(pack.preRollAudio?.first, 5)
        XCTAssertTrue(pack.frames.isEmpty)
        await recorder.stop()
    }

    func testAudioFailureKeepsFramesAndPauseOrOffCancelsRetry() async throws {
        let recorder = recorder(audioRetry: .milliseconds(40))
        windows.level.withLock { $0 = 1 }
        for pause in [true, false] {
            mic.state.withLock { $0.fail = true }
            try await recorder.start(mode: .standby)
            XCTAssertTrue(recorder.audioError is RecorderAudio.Failure)
            let pack = await recorder.contextPack(wakeSource: .hotkey)
            XCTAssertEqual(pack.frames.first?.pixelWidth, 96)
            XCTAssertNil(pack.preRollAudio)
            if pause { recorder.pause() } else { try await recorder.start(mode: .off) }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(mic.state.withLock { $0.modes.isEmpty })
            XCTAssertEqual(recorder.mode, .off)
        }
    }

    func testLastWatchCancelledDuringOutageCancelsRetries() async throws {
        let recorder = recorder(interval: .milliseconds(50))
        screen.state.withLock { $0.fail = true }
        try await recorder.start(mode: .active)
        let listener = try await watch(recorder)
        listener.cancel()
        await listener.value
        try await waitUntil { recorder.screenError == nil }
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        try await Task.sleep(for: .milliseconds(110))
        XCTAssertEqual(screen.state.withLock { $0.starts }, [true])
        await recorder.stop()
    }
}
