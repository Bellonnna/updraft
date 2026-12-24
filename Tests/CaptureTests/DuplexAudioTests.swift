import AVFAudio
import AudioToolbox
import Foundation
import Synchronization
import XCTest
@testable import Capture

/// Records graph operations without creating any system audio device.
private final class FakeDuplex: DuplexAudioDevice {
    enum Failure: Error { case unsupported }
    struct State {
        var starts = [Bool]()
        var taps = [@Sendable (AVAudioPCMBuffer) -> Void]()
        var processingFailure: Error?
        var onStart: (@Sendable () -> Void)?
        var onSchedule: (@Sendable () -> Void)?
        var stops = 0
        var flushes = 0
        var output = [Float]()
        var rates = Set<Double>()
    }
    let state = Mutex(State())

    func start(voiceProcessing: Bool, receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Double {
        try state.withLock {
            $0.starts.append(voiceProcessing)
            $0.taps.append(receive)
            if voiceProcessing, let error = $0.processingFailure { throw error }
        }
        state.withLock { $0.onStart }?()
        return voiceProcessing ? 48_000 : 16_000
    }

    func feed(tap: Int, rate: Double, frames: Int, levels: [Float]) throws {
        let tag = kAudioChannelLayoutTag_DiscreteInOrder | UInt32(levels.count)
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channelLayout: layout)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(frames)))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for (i, level) in levels.enumerated() {
            channels[i].update(repeating: level, count: frames)
        }
        let callback = state.withLock { $0.taps.indices.contains(tap) ? $0.taps[tap] : nil }
        try XCTUnwrap(callback)(buffer)
    }

    func schedule(_ buffer: AVAudioPCMBuffer) throws {
        state.withLock { $0.onSchedule }?()
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        state.withLock {
            $0.output += UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength))
            $0.rates.insert(buffer.format.sampleRate)
        }
    }

    func flush() {
        state.withLock {
            $0.output.removeAll()
            $0.flushes += 1
        }
    }

    func stop() {
        state.withLock {
            $0.stops += 1
            $0.output.removeAll()
        }
    }
}

@MainActor
final class DuplexAudioTests: XCTestCase {
    private func pcm(_ sample: Int16, frames: Int) -> Data {
        [Int16](repeating: sample.littleEndian, count: frames).withUnsafeBytes { Data($0) }
    }

    private func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    func testOffModePlaybackNeverStartsMicEvenAfterRecorderStop() async throws {
        let io = FakeDuplex()
        let capture = AudioCapture(input: io, isScreenLocked: { false })
        let recorder = PreRollRecorder(audio: capture, screen: RecorderScreen(), monitor: RecorderTimeline())
        let speaker = recorder.playback
        speaker.play(pcm(4096, frames: 960), sampleRate: 48_000)
        try await eventually { io.state.withLock { $0.output.count == 960 } }
        XCTAssertEqual(recorder.mode, .off)
        XCTAssertTrue(io.state.withLock { $0.starts.isEmpty })
        XCTAssertTrue(capture.snapshot().isEmpty)
        try await recorder.start(mode: .standby)
        await recorder.stop()
        speaker.play(pcm(8192, frames: 960), sampleRate: 48_000)
        try await eventually { io.state.withLock { $0.output.count == 960 } }
        XCTAssertEqual(io.state.withLock { $0.starts }, [true])
        speaker.flush()
        XCTAssertTrue(io.state.withLock { $0.output.isEmpty })
    }

    func testDuplexRateChangesDoNotRestartMultichannelInput() async throws {
        let io = FakeDuplex()
        let capture = AudioCapture(input: io, isScreenLocked: { false })
        defer { capture.stop() }
        let blocks = Mutex([Data]())
        try capture.start(active: true, onAudio: { block in blocks.withLock { $0.append(block) } })
        capture.play(pcm(4096, frames: 1600), sampleRate: 16_000)
        capture.play(pcm(-4096, frames: 2400), sampleRate: 24_000)
        try io.feed(tap: 0, rate: 48_000, frames: 9600, levels: [0.4, 0.2, 0.4, 0.2])
        try await eventually { io.state.withLock { $0.output.count >= 9500 } && blocks.withLock { $0.count >= 9 } }
        XCTAssertNil(capture.voiceProcessingError)
        XCTAssertEqual(io.state.withLock { $0.starts }, [true])
        XCTAssertEqual(io.state.withLock { $0.rates }, [48_000])
        XCTAssertEqual(io.state.withLock { $0.stops }, 0)
        XCTAssertTrue(blocks.withLock { $0.allSatisfy { $0.count == 640 } })
        XCTAssertEqual(capture.snapshot().count, 6400, accuracy: 128)
        let out = io.state.withLock { $0.output }
        XCTAssertEqual(try XCTUnwrap(out.dropFirst(2400).first), 0.125, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(out.dropFirst(7200).first), -0.125, accuracy: 0.01)
    }

    func testSevenChannelVPResamplesOnlyProcessedVoiceAt16k() async throws {
        let io = FakeDuplex()
        let capture = AudioCapture(input: io, isScreenLocked: { false })
        defer { capture.stop() }
        let blocks = Mutex([Data]())
        try capture.start(active: true, onAudio: { block in blocks.withLock { $0.append(block) } })
        // The other six channels would reverse the sign if averaged in.
        try io.feed(tap: 0, rate: 48_000, frames: 9_600, levels: [0.25, -1, -1, -1, -1, -1, -1])
        try await eventually { blocks.withLock { $0.count >= 9 } }
        XCTAssertEqual(io.state.withLock { $0.starts }, [true])
        let pcm = capture.snapshot()
        XCTAssertEqual(pcm.count, 3200 * 2, accuracy: 128)
        let block = try XCTUnwrap(blocks.withLock { $0.last })
        XCTAssertEqual(block.count, 640)
        let sample = block.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 320, as: Int16.self) }
        XCTAssertEqual(Int(sample), 8192, accuracy: 8)
    }

    func testVoiceRoutesStopAtFirstSuccessAndNeverRetryCancellationOrPermission() throws {
        var tried = [VoiceProcessingRoute]()
        let selected = try VoiceProcessingRoute.firstWorking { route in
            tried.append(route)
            guard route == .explicitMixer else { throw AudioCaptureError.format }
            return route
        }
        XCTAssertEqual(selected, .explicitMixer)
        XCTAssertEqual(tried, [.outputFirst, .mixerFirst, .bothNodes, .explicitMixer])
        for error in [CancellationError(), AudioCaptureError.permission] as [Error] {
            tried.removeAll()
            XCTAssertThrowsError(try VoiceProcessingRoute.firstWorking { route -> Void in
                tried.append(route)
                throw error
            })
            XCTAssertEqual(tried, [.outputFirst])
        }
        tried.removeAll()
        XCTAssertThrowsError(try VoiceProcessingRoute.firstWorking { route -> Void in
            tried.append(route)
            throw AudioCaptureError.format
        }) { error in
            XCTAssertTrue(tried.allSatisfy { error.localizedDescription.contains($0.rawValue) })
        }
        XCTAssertEqual(tried, [.outputFirst, .mixerFirst, .bothNodes, .explicitMixer, .hardwarePlayer])
    }

    func testHardwarePlayerUsesTargetRateAndChannels() throws {
        let stereo = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let converter = PlaybackConverter(target: stereo)
        var frames = 0
        converter.convert(pcm(8192, frames: 3200), sampleRate: 16_000) { buffer in
            XCTAssertEqual(buffer.format, stereo)
            XCTAssertLessThanOrEqual(buffer.frameLength, 882)
            frames += Int(buffer.frameLength)
            return true
        }
        XCTAssertEqual(frames, 8820, accuracy: 160)
    }

    func testFlushDropsScheduledAndPendingSpeechWithoutStoppingInput() async throws {
        let io = FakeDuplex()
        let capture = AudioCapture(input: io, isScreenLocked: { false })
        defer { capture.stop() }
        try capture.start(active: true)
        let speech = pcm(8192, frames: 48_000)
        capture.play(speech, sampleRate: 48_000)
        try await eventually { io.state.withLock { !$0.output.isEmpty } }
        for _ in 0..<30 { capture.play(speech, sampleRate: 48_000) }
        capture.flush()
        XCTAssertEqual(io.state.withLock { $0.flushes }, 1)
        XCTAssertTrue(io.state.withLock { $0.output.isEmpty })
        capture.play(pcm(-8192, frames: 960), sampleRate: 48_000)
        try await eventually { io.state.withLock { $0.output.count == 960 } }
        XCTAssertTrue(io.state.withLock { $0.output.allSatisfy { $0 < 0 } })
        try io.feed(tap: 0, rate: 48_000, frames: 4800, levels: [0.25])
        try await eventually { !capture.snapshot().isEmpty }
        XCTAssertEqual(io.state.withLock { $0.stops }, 0)
    }

    func testFailureRetriesPlainCaptureWithFreshFIFOAndClearsErrorOnRestart() async throws {
        let io = FakeDuplex()
        io.state.withLock { $0.processingFailure = FakeDuplex.Failure.unsupported }
        let capture = AudioCapture(input: io, isScreenLocked: { false })
        let recorder = PreRollRecorder(audio: capture, screen: RecorderScreen(), monitor: RecorderTimeline())
        try await recorder.start(mode: .active)
        XCTAssertTrue(recorder.voiceProcessingError is FakeDuplex.Failure)
        XCTAssertEqual(io.state.withLock { $0.starts }, [true, false])
        XCTAssertEqual(io.state.withLock { $0.stops }, 1)
        try io.feed(tap: 0, rate: 48_000, frames: 4800, levels: [1])
        try io.feed(tap: 1, rate: 16_000, frames: 320, levels: [-0.25])
        try await eventually { capture.snapshot().count == 640 }
        let bytes = capture.snapshot()
        if bytes.count >= 2 {
            XCTAssertEqual(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }, -8192, accuracy: 2)
        }
        recorder.playback.play(pcm(2048, frames: 960), sampleRate: 48_000)
        try await eventually { io.state.withLock { $0.output.count == 960 } }
        await recorder.stop()
        io.state.withLock { $0.processingFailure = nil }
        try await recorder.start(mode: .standby)
        XCTAssertNil(recorder.voiceProcessingError)
        XCTAssertEqual(io.state.withLock { $0.starts }, [true, false, true])
        await recorder.stop()
    }

    func testOptOutAndPermissionDenialDoNotRetry() throws {
        let io = FakeDuplex()
        let plain = AudioCapture(input: io, voiceProcessing: false)
        try plain.start(active: false)
        XCTAssertNil(plain.voiceProcessingError)
        XCTAssertEqual(io.state.withLock { $0.starts }, [false])
        plain.stop()
        let denied = FakeDuplex()
        denied.state.withLock { $0.processingFailure = AudioCaptureError.permission }
        let capture = AudioCapture(input: denied, isScreenLocked: { false })
        XCTAssertThrowsError(try capture.start(active: true))
        XCTAssertNil(capture.voiceProcessingError)
        XCTAssertEqual(denied.state.withLock { $0.starts }, [true])
    }

    func testLockedUsesPlainInputUntilRestart() throws {
        let io = FakeDuplex()
        let locked = Mutex(true)
        let capture = AudioCapture(input: io, isScreenLocked: { locked.withLock { $0 } })
        defer { capture.stop() }
        try capture.start(active: false)
        locked.withLock { $0 = false }
        capture.setActive(true)
        XCTAssertEqual(io.state.withLock { $0.starts }, [false])
        capture.stop()
        try capture.start(active: true)
        XCTAssertEqual(io.state.withLock { $0.starts }, [false, true])
    }

    func testTimeoutFencesLateTapAndTearsDownDevice() async throws {
        let io = FakeDuplex()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        io.state.withLock { $0.onStart = { gate.wait() } }
        let capture = AudioCapture(input: io, deviceTimeout: .milliseconds(60), isScreenLocked: { false })
        let start = ContinuousClock.now
        XCTAssertThrowsError(try capture.start(active: true)) {
            XCTAssertEqual($0 as? AudioCaptureError, .deviceTimeout)
        }
        XCTAssertEqual(io.state.withLock { $0.starts }, [true])
        capture.setActive(false)
        capture.stop()
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        gate.signal()
        try await eventually { io.state.withLock { $0.stops == 1 } }
        XCTAssertEqual(io.state.withLock { $0.starts }, [true])
        try io.feed(tap: 0, rate: 48_000, frames: 4800, levels: [1])
        XCTAssertTrue(capture.snapshot().isEmpty)
    }

    func testStopCancelsPendingStartWithoutWaitingForDriver() async throws {
        let io = FakeDuplex()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        io.state.withLock { $0.onStart = { gate.wait() } }
        let capture = AudioCapture(input: io, voiceProcessing: false)
        let opening = Task.detached { try capture.start(active: true) }
        try await eventually { io.state.withLock { !$0.starts.isEmpty } }
        let start = ContinuousClock.now
        capture.stop()
        do {
            try await opening.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
        gate.signal()
        try await eventually { io.state.withLock { $0.stops == 1 } }
        XCTAssertTrue(capture.snapshot().isEmpty)
    }

    func testStuckScheduleDoesNotBlockDrainOrControls() async throws {
        let io = FakeDuplex()
        let gate = DispatchSemaphore(value: 0)
        let entered = Mutex(false)
        defer { gate.signal() }
        io.state.withLock {
            $0.onSchedule = { entered.withLock { $0 = true }; gate.wait() }
        }
        let capture = AudioCapture(input: io, voiceProcessing: false)
        try capture.start(active: true)
        capture.play(pcm(1024, frames: 960), sampleRate: 48_000)
        try await eventually { entered.withLock { $0 } }
        try io.feed(tap: 0, rate: 16_000, frames: 320, levels: [0.5])
        try await eventually { capture.snapshot().count == 640 }
        let start = ContinuousClock.now
        capture.play(pcm(1024, frames: 960), sampleRate: 48_000)
        capture.flush()
        capture.setActive(false)
        capture.stop()
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(500))
        gate.signal()
        try await eventually { io.state.withLock { $0.stops == 1 } }
    }

    func testRecorderKeepsSubscriptionsWithoutScreenAcrossTimeoutAndRecovery() async throws {
        let stuck = FakeDuplex()
        let healthy = TestMicrophone()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        stuck.state.withLock { $0.onStart = { gate.wait() } }
        let first = Mutex(true)
        let capture = AudioCapture(voiceProcessing: false, deviceTimeout: .milliseconds(100), inputFactory: {
            if first.withLock({ let value = $0; $0 = false; return value }) { return stuck }
            return healthy
        })
        let screen = RecorderScreen()
        let recorder = PreRollRecorder(audio: capture, screen: screen, monitor: RecorderTimeline(),
                                       audioRetryInterval: .milliseconds(60),
                                       layout: { throw VisionError.screenUnavailable })
        try await recorder.start(mode: .standby)
        XCTAssertEqual(recorder.audioError as? AudioCaptureError, .deviceTimeout)
        XCTAssertEqual(recorder.mode, .standby)
        XCTAssertNil(recorder.screenError)
        XCTAssertTrue(screen.state.withLock { $0.starts.isEmpty })
        let pack = await recorder.contextPack(wakeSource: .hotkey)
        XCTAssertNil(pack.preRollAudio)
        var audio = recorder.micStream().makeAsyncIterator()
        var voice = recorder.voiceEvents().makeAsyncIterator()
        try await recorder.start(mode: .active)
        XCTAssertTrue(screen.state.withLock { $0.modeChanges.isEmpty })
        try await eventually { recorder.audioError == nil }
        gate.signal()
        try await eventually { stuck.state.withLock { $0.stops == 1 } }
        try stuck.feed(tap: 0, rate: 16_000, frames: 960, levels: [1])
        try healthy.feed(960, left: -0.25, right: -0.25)
        let timeout = Task { try await Task.sleep(for: .seconds(2)); recorder.pause() }
        defer { timeout.cancel(); recorder.pause() }
        let chunk = await audio.next()
        let event = await voice.next()
        XCTAssertEqual(event, .speechStart)
        XCTAssertLessThan(try XCTUnwrap(chunk).withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }, 0)
        XCTAssertEqual(capture.snapshot().count, 1920)
        XCTAssertEqual(recorder.mode, .active)
    }
}
