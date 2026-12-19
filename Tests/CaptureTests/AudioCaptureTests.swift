import AVFAudio
import Capture
import Foundation
import Synchronization
import XCTest

private final class TestMicrophone: MicrophoneInput {
    private let rate: Double
    private let handler = Mutex<(@Sendable (AVAudioPCMBuffer) -> Void)?>(nil)
    init(rate: Double = 16_000) { self.rate = rate }

    func start(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Double {
        handler.withLock { $0 = receive }
        return rate
    }
    // Deliberately retain the old tap to simulate a delayed callback after stop.
    func stop() {}

    func feed(_ frames: Int, left: Float, right: Float) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        channels[0].update(repeating: left, count: frames)
        channels[1].update(repeating: right, count: frames)
        let receive = handler.withLock { $0 }
        receive?(buffer)
    }
}

@MainActor
final class AudioCaptureTests: XCTestCase {
    private func eventually(_ check: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !check() && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(check())
    }

    func testStandbyVADAndActiveBlocks() async throws {
        let mic = TestMicrophone()
        let capture = AudioCapture(input: mic)
        defer { capture.stop() }
        let events = Mutex<[VoiceEvent]>([])
        let blocks = Mutex<[Data]>([])
        try capture.start(active: false, onAudio: { chunk in blocks.withLock { $0.append(chunk) } },
                          onVoice: { event in events.withLock { $0.append(event) } })
        try mic.feed(320 * 3, left: 0.5, right: 0)
        try await eventually { events.withLock { $0 == [.speechStart] } }
        XCTAssertTrue(blocks.withLock { $0.isEmpty })
        let standby = capture.snapshot()
        XCTAssertEqual(standby.count, 320 * 3 * 2)
        if standby.count >= 2 {
            let first = standby.withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }
            XCTAssertEqual(Int(first), 8192, accuracy: 2)
        }
        capture.setActive(true)
        try mic.feed(201, left: 0, right: 0)
        try mic.feed(320 * 15 - 201, left: 0, right: 0)
        try await eventually { blocks.withLock { $0.count == 15 } }
        XCTAssertTrue(blocks.withLock { $0.allSatisfy { $0.count == 640 } })
        XCTAssertEqual(events.withLock { $0 }, [.speechStart, .speechEnd])
        capture.setActive(false)
        try mic.feed(320, left: 0, right: 0)
        try await eventually { capture.snapshot().count == 320 * 19 * 2 }
        XCTAssertEqual(blocks.withLock { $0.count }, 15)
    }

    func testResamplingAndDiscardAfterStop() async throws {
        let mic = TestMicrophone(rate: 48_000)
        let capture = AudioCapture(input: mic)
        let stream = capture.micStream()
        try capture.start(active: true)
        XCTAssertThrowsError(try capture.start(active: true))
        try mic.feed(9_600, left: 0.5, right: -0.5)
        try await eventually { capture.snapshot().count >= 6_000 }
        XCTAssertLessThanOrEqual(capture.snapshot().count, 6_400)
        capture.stop()
        try mic.feed(4_800, left: 1, right: 1)
        XCTAssertTrue(capture.snapshot().isEmpty)
        var iterator = stream.makeAsyncIterator()
        let pending = await iterator.next()
        XCTAssertNil(pending)
        try capture.start(active: false)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(capture.snapshot().isEmpty)
        capture.stop()
    }

    func testBufferedStreamRetainsBatchedBlocksAndClearsOnStandby() async throws {
        let mic = TestMicrophone()
        let capture = AudioCapture(input: mic)
        let stream = capture.micStream()
        let voice = capture.voiceEvents()
        let timeout = Task {
            try await Task.sleep(for: .seconds(2))
            capture.stop()
        }
        defer { timeout.cancel(); capture.stop() }
        try capture.start(active: true)
        try mic.feed(320 * 4, left: 0.25, right: 0.25)
        var events = voice.makeAsyncIterator()
        let event = await events.next()
        XCTAssertEqual(event, .speechStart)
        var blocks = stream.makeAsyncIterator()
        for _ in 0..<2 {
            let chunk = await blocks.next()
            XCTAssertEqual(chunk?.count, 640)
        }
        capture.setActive(false)
        capture.setActive(true)
        try mic.feed(320, left: -0.25, right: -0.25)
        let next = await blocks.next()
        let chunk = try XCTUnwrap(next)
        XCTAssertLessThan(chunk.withUnsafeBytes { $0.loadUnaligned(as: Int16.self) }, 0)
    }
}
