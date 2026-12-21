import XCTest
@testable import Realtime
import UpdraftCore

private final class FakeBrain: ChatBrain, @unchecked Sendable {
    let id = "fake"
    private let lock = NSLock()
    private var _sent: [(String, Data?)] = []
    private var _results: [(String, String)] = []
    private var _cancels = 0
    var sent: [(String, Data?)] { lock.withLock { _sent } }
    var results: [(String, String)] { lock.withLock { _results } }
    var cancels: Int { lock.withLock { _cancels } }
    var script: [BrainEvent] = [.textDelta("好的，"), .textDelta("马上打开。"), .turnDone]
    /// When true the turn stays open until cancelled (to test barge-in).
    var hang = false
    private var open: AsyncStream<BrainEvent>.Continuation?

    func start(instructions: String, tools: [ToolSpec]) async throws {}
    func send(text: String, imageJPEG: Data?) async throws -> AsyncStream<BrainEvent> {
        let (s, c) = AsyncStream<BrainEvent>.makeStream()
        lock.withLock { _sent.append((text, imageJPEG)); open = c }
        for e in script { c.yield(e) }
        if !hang { c.finish() }
        return s
    }
    func submitToolResult(callID: String, outputJSON: String) async { lock.withLock { _results.append((callID, outputJSON)) } }
    func cancelTurn() async { lock.withLock { _cancels += 1; open?.finish(); open = nil } }
    func close() async {}
}

private final class FakeSTT: SpeechToText, @unchecked Sendable {
    private let lock = NSLock()
    private var onResult: (@Sendable (String, Bool) -> Void)?
    private var _bytes = 0, _begins = 0
    var bytes: Int { lock.withLock { _bytes } }
    var begins: Int { lock.withLock { _begins } }
    var finalText = "打开计算器"
    func begin(onResult: @escaping @Sendable (String, Bool) -> Void) throws { lock.withLock { self.onResult = onResult; _begins += 1 } }
    func append(_ pcm16k: Data) { lock.withLock { _bytes += pcm16k.count } }
    func end() { let cb = lock.withLock { onResult }; cb?(finalText, true) }
    func cancel() {}
}

private final class FakeTTS: TextToSpeech, @unchecked Sendable {
    private let lock = NSLock()
    private var _spoken: [String] = []
    private var _stops = 0
    var spoken: [String] { lock.withLock { _spoken } }
    var stops: Int { lock.withLock { _stops } }
    func synthesize(_ text: String) -> AsyncStream<(pcm: Data, sampleRate: Int)> {
        lock.withLock { _spoken.append(text) }
        return AsyncStream { c in c.yield((Data(count: 2200), 22050)); c.finish() }
    }
    func stop() { lock.withLock { _stops += 1 } }
}

private func tone(ms: Int, amplitude: Int16) -> Data {
    let n = 16 * ms
    var d = Data(count: n * 2)
    d.withUnsafeMutableBytes { raw in
        let p = raw.bindMemory(to: Int16.self)
        for i in 0..<n { p[i] = (i % 2 == 0 ? amplitude : -amplitude).littleEndian }
    }
    return d
}

private actor EventLog {
    var events: [RealtimeEvent] = []
    func add(_ e: RealtimeEvent) { events.append(e) }
}

final class CascadeProviderTests: XCTestCase {
    func testSentenceCutter() {
        var b = "你好呀朋友。今天天气不错！圆周率是 3.14 对吧? 还有半句"
        XCTAssertEqual(SentenceCutter.take(&b), ["你好呀朋友。", "今天天气不错！", "圆周率是 3.14 对吧?"])
        XCTAssertEqual(b, " 还有半句")
        var short = "好。嗯。这样就行了。"
        XCTAssertEqual(SentenceCutter.take(&short), ["好。嗯。这样就行了。"])   // too-short pieces merge
        var first = "好的我来看看，屏幕上有什么。"
        XCTAssertEqual(SentenceCutter.take(&first, soft: true), ["好的我来看看，", "屏幕上有什么。"])
    }

    func testVADEdges() {
        var v = EnergyVAD()
        XCTAssertEqual(v.process(tone(ms: 400, amplitude: 50), assistantTalking: false), [])
        XCTAssertEqual(v.process(tone(ms: 200, amplitude: 3000), assistantTalking: false), [.start])
        XCTAssertEqual(v.process(tone(ms: 300, amplitude: 50), assistantTalking: false), [])
        XCTAssertEqual(v.process(tone(ms: 300, amplitude: 50), assistantTalking: false), [.end])
        // Barge-in needs louder, longer speech while the assistant talks.
        XCTAssertEqual(v.process(tone(ms: 120, amplitude: 1000), assistantTalking: true), [])
        XCTAssertEqual(v.process(tone(ms: 200, amplitude: 3000), assistantTalking: true), [.start])
    }

    private func run(_ p: CascadeProvider, _ log: EventLog) -> Task<Void, Never> {
        Task { for await e in p.events { await log.add(e) } }
    }

    func testSilenceGate() {
        XCTAssertNil(SilenceGate.decide(" <静"))
        XCTAssertEqual(SilenceGate.decide("<静默>"), true)
        XCTAssertEqual(SilenceGate.decide("好的"), false)
        XCTAssertEqual(SilenceGate.decide("<", final: true), false)
        XCTAssertNil(SilenceGate.decide("  ", final: true))
    }

    func testSilentReplyIsNotSpoken() async throws {
        let brain = FakeBrain(), stt = FakeSTT(), tts = FakeTTS()
        brain.script = [.textDelta("<静"), .textDelta("默>"), .turnDone]
        stt.finalText = "我跟同事说一下明天开会"
        let p = CascadeProvider(brain: brain, stt: stt, tts: tts)
        try await p.connect(RealtimeSessionConfig(instructions: "x", tools: []))
        let log = EventLog(); let t = run(p, log)
        p.sendAudio(tone(ms: 100, amplitude: 50))
        p.sendAudio(tone(ms: 300, amplitude: 3000))
        p.sendAudio(tone(ms: 800, amplitude: 50))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(brain.sent.count, 1)
        XCTAssertTrue(tts.spoken.isEmpty)
        let events = await log.events
        XCTAssertFalse(events.contains { if case .assistantTranscript = $0 { true } else { false } })
        XCTAssertTrue(events.contains { if case .assistantTurnDone = $0 { true } else { false } })
        t.cancel()
    }

    func testModelErrorIsSpokenNotSilent() async throws {
        let brain = FakeBrain(), stt = FakeSTT(), tts = FakeTTS()
        brain.script = [.error("usage limit reached"), .turnDone]
        let p = CascadeProvider(brain: brain, stt: stt, tts: tts)
        try await p.connect(RealtimeSessionConfig(instructions: "x", tools: []))
        let log = EventLog(); let t = run(p, log)
        p.sendAudio(tone(ms: 100, amplitude: 50))
        p.sendAudio(tone(ms: 300, amplitude: 3000))
        p.sendAudio(tone(ms: 800, amplitude: 50))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(tts.spoken.count, 1)
        XCTAssertTrue(tts.spoken.first?.contains("抱歉") == true)
        t.cancel()
    }

    func testWantsLiveVideoDispatchesThroughExistential() {
        let p: any RealtimeProvider = CascadeProvider(brain: FakeBrain(), stt: FakeSTT(), tts: FakeTTS())
        XCTAssertFalse(p.wantsLiveVideo)
    }

    func testFullTurnSpeaksAndForwardsTools() async throws {
        let brain = FakeBrain(), stt = FakeSTT(), tts = FakeTTS()
        brain.script = [.textDelta("好的，我来打开计算器。"), .toolCall(callID: "c1", name: "delegate_task", argumentsJSON: "{}"),
                        .textDelta("已经打开了"), .turnDone]
        let p = CascadeProvider(brain: brain, stt: stt, tts: tts)
        try await p.connect(RealtimeSessionConfig(instructions: "x", tools: []))
        let log = EventLog(); let t = run(p, log)
        p.sendFrame(EncodedFrame(jpeg: Data([9]), capturedAt: Date(), displayID: 1, pixelWidth: 1, pixelHeight: 1, pointsPerPixel: 1))
        await p.injectNotice("任务 A 完成了", priority: .ambient)
        p.sendAudio(tone(ms: 100, amplitude: 50))
        p.sendAudio(tone(ms: 300, amplitude: 3000))
        p.sendAudio(tone(ms: 800, amplitude: 50))
        try await Task.sleep(nanoseconds: 300_000_000)
        await p.sendToolResult(callID: "c1", outputJSON: "{\"ok\":true}")
        try await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertEqual(stt.begins, 1)
        XCTAssertGreaterThan(stt.bytes, 9600)                      // pre-roll + speech reached the recognizer
        XCTAssertEqual(brain.sent.count, 1)
        XCTAssertTrue(brain.sent[0].0.contains("任务 A 完成了"))   // pending notice rides along
        XCTAssertTrue(brain.sent[0].0.contains("打开计算器"))
        XCTAssertEqual(brain.sent[0].1, Data([9]))                // latest frame attached once
        XCTAssertEqual(tts.spoken, ["好的，我来打开计算器。", "已经打开了"])
        XCTAssertEqual(brain.results.first?.0, "c1")
        let events = await log.events
        XCTAssertTrue(events.contains { if case .toolCall("c1", "delegate_task", _) = $0 { true } else { false } })
        XCTAssertTrue(events.contains { if case .audioOut(_, 22050) = $0 { true } else { false } })
        XCTAssertTrue(events.contains { if case .assistantTranscript("好的，我来打开计算器。已经打开了", true) = $0 { true } else { false } })
        XCTAssertTrue(events.contains { if case .assistantTurnDone = $0 { true } else { false } })
        await p.close(); t.cancel()
    }

    func testTurnFrameIsAttachedWhenNoExplicitLook() async throws {
        let brain = FakeBrain(), stt = FakeSTT(), tts = FakeTTS()
        let p = CascadeProvider(brain: brain, stt: stt, tts: tts)
        let shot = TurnFrame(frame: EncodedFrame(jpeg: Data([7]), capturedAt: Date(), displayID: 1, pixelWidth: 1, pixelHeight: 1,
                                                 pointsPerPixel: 1), note: "（自动附上的窗口）")
        p.setTurnFrameSource { shot }
        try await p.connect(RealtimeSessionConfig(instructions: "x", tools: []))
        let log = EventLog(); let t = run(p, log)
        p.sendAudio(tone(ms: 100, amplitude: 50))
        p.sendAudio(tone(ms: 300, amplitude: 3000))
        p.sendAudio(tone(ms: 800, amplitude: 50))
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(brain.sent.count, 1)
        XCTAssertEqual(brain.sent.first?.1, Data([7]))
        XCTAssertTrue(brain.sent.first?.0.hasPrefix("（自动附上的窗口）") == true)
        await p.close(); t.cancel()
    }

    func testToolFirstSpeaksFillerRightAway() async throws {
        let brain = FakeBrain(), stt = FakeSTT(), tts = FakeTTS()
        brain.script = [.toolCall(callID: "c1", name: "look_screen", argumentsJSON: "{}"), .textDelta("屏幕上是 Safari"), .turnDone]
        let p = CascadeProvider(brain: brain, stt: stt, tts: tts)
        try await p.connect(RealtimeSessionConfig(instructions: "x", tools: []))
        let log = EventLog(); let t = run(p, log)
        p.sendAudio(tone(ms: 100, amplitude: 50))
        p.sendAudio(tone(ms: 300, amplitude: 3000))
        p.sendAudio(tone(ms: 800, amplitude: 50))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(tts.spoken, ["我看一下。", "屏幕上是 Safari"])
        let events = await log.events
        // The filler is spoken only: the transcript stays the model's own words.
        XCTAssertTrue(events.contains { if case .assistantTranscript("屏幕上是 Safari", true) = $0 { true } else { false } })
        await p.close(); t.cancel()
    }

    func testHalfSentenceIsFlushedInsteadOfFiller() async throws {
        let brain = FakeBrain(), stt = FakeSTT(), tts = FakeTTS()
        brain.script = [.textDelta("好"), .toolCall(callID: "c1", name: "quick_act", argumentsJSON: "{}"), .textDelta("完成了"), .turnDone]
        let p = CascadeProvider(brain: brain, stt: stt, tts: tts)
        try await p.connect(RealtimeSessionConfig(instructions: "x", tools: []))
        let log = EventLog(); let t = run(p, log)
        p.sendAudio(tone(ms: 100, amplitude: 50))
        p.sendAudio(tone(ms: 300, amplitude: 3000))
        p.sendAudio(tone(ms: 800, amplitude: 50))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertEqual(tts.spoken, ["好", "完成了"])
        await p.close(); t.cancel()
    }

    func testBargeInStopsSpeechAndCancelsTurn() async throws {
        let brain = FakeBrain(), stt = FakeSTT(), tts = FakeTTS()
        brain.script = [.textDelta("这是一段很长的回答，")]
        brain.hang = true
        let p = CascadeProvider(brain: brain, stt: stt, tts: tts)
        try await p.connect(RealtimeSessionConfig(instructions: "x", tools: []))
        let log = EventLog(); let t = run(p, log)
        p.sendAudio(tone(ms: 300, amplitude: 3000))
        p.sendAudio(tone(ms: 800, amplitude: 50))
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(brain.sent.count, 1)
        // User talks over the assistant.
        p.sendAudio(tone(ms: 300, amplitude: 4000))
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertGreaterThanOrEqual(brain.cancels, 1)
        XCTAssertGreaterThanOrEqual(tts.stops, 1)
        let events = await log.events
        XCTAssertTrue(events.contains { if case .stopPlayback = $0 { true } else { false } })
        XCTAssertEqual(stt.begins, 2)
        await p.close(); t.cancel()
    }

    func testUrgentNoticeSpeaksWhenIdle() async throws {
        let brain = FakeBrain(), stt = FakeSTT(), tts = FakeTTS()
        let p = CascadeProvider(brain: brain, stt: stt, tts: tts)
        try await p.connect(RealtimeSessionConfig(instructions: "x", tools: []))
        await p.injectNotice("下载完成了", priority: .urgent)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(brain.sent.count, 1)
        XCTAssertTrue(brain.sent[0].0.contains("下载完成了"))
        XCTAssertTrue(brain.sent[0].0.contains("系统通知"))
        await p.close()
    }

    func testCodexDynamicToolsShape() {
        let v = CodexSubscriptionBrain.dynamicTools([ToolSpec(name: "look_screen", description: "看", parametersJSON: #"{"type":"object"}"#)])
        XCTAssertEqual(v.array?.first?["type"]?.string, "function")
        XCTAssertEqual(v.array?.first?["inputSchema"]?["type"]?.string, "object")
    }
}
