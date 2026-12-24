import Foundation
import Synchronization
import XCTest
@testable import Capture

private final class FakeTranscriber: SpeechTranscriber {
    let transcript: String
    let calls = Mutex<[Data]>([])
    init(_ transcript: String) { self.transcript = transcript }
    func transcribe(_ pcm16: Data) async throws -> String {
        calls.withLock { $0.append(pcm16) }
        return transcript
    }
}

@MainActor
final class WakeWordDetectorTests: XCTestCase {
    private let block = Data(repeating: 1, count: 640)

    func testHitPreservesFullTranscript() async throws {
        let fake = FakeTranscriber("请帮我看这份表格，小伞！")
        let detector = WakeWordDetector(config: .init(transcriber: fake))
        let hit = try await detector.detect(block)
        XCTAssertEqual(hit, WakeHit(transcript: fake.transcript, phrase: "小伞"))
    }

    func testMissAndCustomPhrases() async throws {
        let fake = FakeTranscriber("小伞今天没带来")
        let detector = WakeWordDetector(config: .init(phrases: ["。", "小风"], transcriber: fake))
        let hit = try await detector.detect(block)
        XCTAssertNil(hit)
        let custom = WakeWordDetector(config: .init(phrases: ["小 伞"], transcriber: fake))
        let match = try await custom.detect(block)
        XCTAssertEqual(match?.phrase, "小 伞")
    }

    func testCaseSpacesPunctuationAndLongestMatch() async throws {
        for (text, phrase) in [("Up Draft", "updraft"), ("嘿， UP—DraFT！", "嘿 updraft"),
                               ("伞 兵", "伞兵")] {
            let detector = WakeWordDetector(config: .init(transcriber: FakeTranscriber(text)))
            let hit = try await detector.detect(block)
            XCTAssertEqual(hit?.phrase, phrase)
        }
    }

    func testThreeSecondCooldown() async throws {
        let fake = FakeTranscriber("updraft")
        let clock = Mutex(ContinuousClock.now)
        let detector = WakeWordDetector(config: .init(transcriber: fake), now: { clock.withLock { $0 } })
        let first = try await detector.detect(block)
        clock.withLock { $0 += .milliseconds(2999) }
        let second = try await detector.detect(block)
        clock.withLock { $0 += .milliseconds(1) }
        let third = try await detector.detect(block)
        XCTAssertNotNil(first)
        XCTAssertNil(second)
        XCTAssertNotNil(third)
        XCTAssertEqual(fake.calls.withLock { $0.count }, 2)
    }

    func testSegmentCapsAtSixSecondsIncludingLeadIn() async throws {
        var segmenter = WakeWordDetector.Segmenter()
        for _ in 0..<15 { _ = segmenter.consume(block, event: nil) }
        _ = segmenter.consume(block, event: .speechStart)
        for _ in 0..<350 { XCTAssertNil(segmenter.consume(block, event: nil)) }
        let data = try XCTUnwrap(segmenter.consume(Data(repeating: 9, count: 640), event: .speechEnd))
        let fake = FakeTranscriber("小伞")
        let detector = WakeWordDetector(config: .init(transcriber: fake))
        _ = try await detector.detect(data)
        XCTAssertEqual(fake.calls.withLock { $0 }, [Data(repeating: 1, count: 192_000)])
    }

    func testOnlyVadAndLast300MillisecondsReachRecognizer() async throws {
        let fake = FakeTranscriber("无关内容")
        let detector = WakeWordDetector(config: .init(transcriber: fake))
        var segmenter = WakeWordDetector.Segmenter()
        for i in 0...22 {
            let event: VoiceEvent? = i == 18 ? .speechStart : i == 20 ? .speechEnd : nil
            if let data = segmenter.consume(Data(repeating: UInt8(i), count: 640), event: event) {
                XCTAssertEqual(i, 20)
                _ = try await detector.detect(data)
            }
        }
        var expected = Data()
        for i in 3...20 { expected.append(Data(repeating: UInt8(i), count: 640)) }
        XCTAssertEqual(fake.calls.withLock { $0 }, [expected])
    }

    func testStandbyWakeCarriesTranscriptIntoActiveContextOnce() async throws {
        let fake = FakeTranscriber("把这个总结一下，Up Draft")
        let mic = TestMicrophone()
        let audio = AudioCapture(input: mic)
        let screen = RecorderScreen()
        let recorder = PreRollRecorder(audio: audio, screen: screen, monitor: RecorderTimeline(),
                                       wakeWords: .init(transcriber: fake),
                                       layout: { throw VisionError.screenUnavailable })
        try await recorder.start(mode: .standby)
        XCTAssertNil(recorder.screenError)
        let timeout = Task {
            try await Task.sleep(for: .seconds(3))
            recorder.pause()
        }
        defer { timeout.cancel(); recorder.pause() }
        var hits = recorder.wakeHits().makeAsyncIterator()
        try mic.feed(320 * 25, left: 0, right: 0)
        try mic.feed(320 * 3, left: 0.6, right: 0.6)
        try mic.feed(320 * 25, left: 0, right: 0)
        let hit = await hits.next()
        XCTAssertEqual(hit?.transcript, fake.transcript)
        XCTAssertEqual(fake.calls.withLock { $0.map(\.count) }, [31 * 640])
        try await recorder.start(mode: .active)
        let pack = await recorder.contextPack(wakeSource: .wakeWord)
        XCTAssertEqual(pack.preRollTranscript, fake.transcript)
        XCTAssertFalse(pack.preRollAudio?.isEmpty ?? true)
        let next = await recorder.contextPack(wakeSource: .wakeWord)
        XCTAssertNil(next.preRollTranscript)
        await recorder.stop()
    }
}
