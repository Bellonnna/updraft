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
    func wipe() { state.withLock { $0.callback = nil; $0.frames.removeAll() } }
    func latestRaw() -> RawFrame? { state.withLock { $0.frames.values.first } }
    func latestRawFrames() -> [UInt32: RawFrame] { state.withLock { $0.frames } }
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

    private func recorder(interval: Duration = .seconds(30)) -> PreRollRecorder {
        let recorder = PreRollRecorder(excluding: ["private"], audio: mic, screen: screen, monitor: timeline)
        recorder.screenRecovery = ScreenRecoveryMonitor(workspace: workspace, displays: displays, interval: interval)
        return recorder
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
        XCTAssertEqual(screen.state.withLock { $0.denied }, timeline.denied)
        let send = try XCTUnwrap(screen.state.withLock { $0.callback })
        send(try frame(5, age: 3))
        send(try frame(70, age: 2))
        send(try frame(71, age: 1))
        mic.send(1)
        mic.state.withLock { $0.voice }?(.speechStart)
        let speech = await voice.next()
        XCTAssertEqual(speech, .speechStart)
        let pack = await recorder.contextPack(wakeSource: .hotkey)
        XCTAssertEqual(pack.frames.compactMap { $0.jpeg.first }, [71, 70, 5])
        XCTAssertEqual(pack.timeline.first?.detail, "speechStart")
        XCTAssertEqual(pack.preRollAudio?.count, 640)
        try await recorder.start(mode: .active)
        mic.send(2)
        send(try frame(100))
        let chunk = await audio.next()
        let live = await video.next()
        XCTAssertEqual(chunk?.first, 2)
        XCTAssertEqual(live?.frame.jpeg.first, 100)
        XCTAssertEqual(live?.meta.layoutVersion, 22)
        try await recorder.start(mode: .standby)
        XCTAssertEqual(mic.state.withLock { $0.modes }, [false, true, false])
        XCTAssertEqual(recorder.recentFrames().count, 4)
        await recorder.stop()
    }

    func testLockDropsQueuedDataAndRejectsOldCallbacksAcrossRestart() async throws {
        let recorder = recorder()
        try await recorder.start(mode: .active)
        var audio = recorder.micStream().makeAsyncIterator()
        var video = recorder.liveFrames().makeAsyncIterator()
        let oldScreen = try XCTUnwrap(screen.state.withLock { $0.callback })
        let oldVoice = try XCTUnwrap(mic.state.withLock { $0.voice })
        let oldEvent = try XCTUnwrap(timeline.event)
        let lock = try XCTUnwrap(timeline.pause)
        mic.send(3)
        oldScreen(try frame(1))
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
        oldScreen(try frame(2))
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
        for request in [VisionRequest.display(), .window(pid: 42)] {
            do {
                _ = try await recorder.shot(request)
                XCTFail("Expected screenUnavailable")
            } catch VisionError.screenUnavailable {}
        }
        var region = recorder.watchRegion(CGRect(x: 0, y: 0, width: 20, height: 20)).makeAsyncIterator()
        let end = await region.next()
        XCTAssertNil(end)

        try await recorder.start(mode: .active)
        XCTAssertEqual(recorder.mode, .active)
        XCTAssertNotNil(recorder.screenError)
        var audio = recorder.micStream().makeAsyncIterator()
        mic.send(7)
        let chunk = await audio.next()
        XCTAssertEqual(chunk?.first, 7)
        var video = recorder.liveFrames().makeAsyncIterator()
        screen.state.withLock { $0.fail = false }
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        displays.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await waitUntil { recorder.screenError == nil }
        XCTAssertEqual(screen.state.withLock { $0.starts }, [false, true])
        XCTAssertEqual(screen.state.withLock { $0.denied }, ["private"])
        let send = try XCTUnwrap(screen.state.withLock { $0.callback })
        send(try frame(8))
        let live = await video.next()
        XCTAssertEqual(live?.frame.jpeg.first, 8)
        let after = await recorder.contextPack(wakeSource: .hotkey)
        XCTAssertEqual(after.frames.first?.jpeg.first, 8)
        XCTAssertEqual(after.preRollAudio?.count, 1280)
        XCTAssertEqual(mic.state.withLock { $0.modes }, [false, true])
        await recorder.stop()
    }

    func testDisplaySleepAndRuntimeFailureDiscardOnlyVideoAndFenceLateCallbacks() async throws {
        let recorder = recorder()
        try await recorder.start(mode: .standby)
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
        XCTAssertEqual(screen.state.withLock { $0.starts }, [false, false, true])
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
        XCTAssertTrue(recorder.screenError is GeometryError)
        XCTAssertEqual(recorder.mode, .standby)
        mic.send(5)
        let pack = await recorder.contextPack(wakeSource: .hotkey)
        XCTAssertEqual(pack.preRollAudio?.first, 5)
        XCTAssertTrue(pack.frames.isEmpty)
        await recorder.stop()
    }

    func testAudioFailureKeepsFramesAndPauseOrOffCancelsRetry() async throws {
        let recorder = PreRollRecorder(audio: mic, screen: screen, monitor: timeline,
                                       audioRetryInterval: .milliseconds(40))
        for pause in [true, false] {
            mic.state.withLock { $0.fail = true }
            try await recorder.start(mode: .standby)
            XCTAssertTrue(recorder.audioError is RecorderAudio.Failure)
            let send = try XCTUnwrap(screen.state.withLock { $0.callback })
            send(try frame(3))
            let pack = await recorder.contextPack(wakeSource: .hotkey)
            XCTAssertEqual(pack.frames.first?.jpeg.first, 3)
            XCTAssertNil(pack.preRollAudio)
            if pause { recorder.pause() } else { try await recorder.start(mode: .off) }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(mic.state.withLock { $0.modes.isEmpty })
            XCTAssertEqual(recorder.mode, .off)
        }
    }

    func testFailureOfBothSourcesRollsBackMonitorAndDoesNotRetry() async throws {
        let recorder = recorder()
        mic.state.withLock { $0.fail = true }
        screen.state.withLock { $0.fail = true }
        do {
            try await recorder.start(mode: .active)
            XCTFail("Expected startup failure")
        } catch RecorderAudio.Failure.missingMicrophone {}
        XCTAssertEqual(recorder.mode, .off)
        XCTAssertNil(timeline.event)
        XCTAssertNil(mic.state.withLock { $0.data })
        XCTAssertTrue(screen.state.withLock { $0.stopped })
        XCTAssertEqual(screen.state.withLock { $0.starts }, [true])
    }
}
