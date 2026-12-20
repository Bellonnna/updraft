import Capture
import Geometry
import Synchronization
import UpdraftCore
import XCTest

final class RecorderAudio: AudioCapturing {
    struct State {
        var bytes = Data()
        var data: (@Sendable (Data) -> Void)?
        var voice: (@Sendable (VoiceEvent) -> Void)?
        var modes: [Bool] = []
    }
    let state = Mutex(State())

    func start(active: Bool, onAudio: @escaping @Sendable (Data) -> Void,
               onVoice: @escaping @Sendable (VoiceEvent) -> Void) throws {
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
        var callback: (@Sendable (CapturedFrame) -> Void)?
        var denied = Set<String>()
        var fail = false
        var stopped = false
        var frames = [UInt32: RawFrame]()
    }
    let state = Mutex(State())

    func start(active: Bool, excluding: Set<String>,
               onFrame: @escaping @Sendable (CapturedFrame) -> Void) async throws {
        let fail = state.withLock {
            $0.callback = onFrame
            $0.denied = excluding
            $0.stopped = false
            return $0.fail
        }
        if fail { throw CancellationError() }
    }

    func setActive(_ active: Bool) async throws {}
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

    private func recorder() -> PreRollRecorder {
        PreRollRecorder(excluding: ["private"], audio: mic, screen: screen, monitor: timeline)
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

    func testScreenFailureRollsBackAudioAndMonitor() async throws {
        let recorder = recorder()
        screen.state.withLock { $0.fail = true }
        do {
            try await recorder.start(mode: .active)
            XCTFail("Expected startup failure")
        } catch is CancellationError {}
        XCTAssertEqual(recorder.mode, .off)
        XCTAssertNil(timeline.event)
        XCTAssertNil(mic.state.withLock { $0.data })
        XCTAssertTrue(screen.state.withLock { $0.stopped })
    }
}
