import XCTest
@testable import Realtime
import UpdraftCore

final class OpenAIRealtimeProviderTests: XCTestCase {
    func testUpsamplerRatioAndContinuity() {
        var u = Upsampler16to24()
        var total = 0
        var all: [Int16] = []
        for _ in 0..<50 {   // 50 × 20 ms chunks of a ramp
            let chunk = (0..<320).map { Int16($0 * 10) }
            let out = u.process(chunk.withUnsafeBufferPointer { Data(buffer: $0) })
            total += out.count / 2
            all += out.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        }
        // 16000 samples in → ~24000 out
        XCTAssertEqual(Double(total), 24_000, accuracy: 3)
        XCTAssertEqual(all.first, 0)
    }

    func testSessionSetupAndEvents() async throws {
        let ws = FakeWS()
        let p = OpenAIRealtimeProvider(options: .init(apiKey: "sk"), connectionFactory: { ws.request = $0; return ws })
        try await p.connect(RealtimeSessionConfig(instructions: "hi", tools: [ToolSpec(name: "delegate_task", description: "d", parametersJSON: #"{"type":"object"}"#)]))
        XCTAssertEqual(ws.request?.value(forHTTPHeaderField: "Authorization"), "Bearer sk")
        XCTAssertEqual(ws.sentActions.isEmpty, true) // OpenAI uses "type" not "action"
        let first = ws.sentJSON.first
        XCTAssertEqual(first?["type"] as? String, "session.update")
        let tools = (first?["session"] as? [String: Any])?["tools"] as? [[String: Any]]
        XCTAssertEqual(tools?.first?["name"] as? String, "delegate_task")

        let collector = Task { () -> [String] in
            var out: [String] = []
            for await e in p.events {
                switch e {
                case .userStartedSpeaking: out.append("speak")
                case .stopPlayback: out.append("stop")
                case .audioOut(let d, let sr): out.append("audio:\(d.count)@\(sr)")
                case .toolCall(let id, let n, _): out.append("tool:\(id):\(n)")
                case .assistantTurnDone: out.append("done"); return out
                default: break
                }
            }
            return out
        }
        ws.pushJSON(["type": "input_audio_buffer.speech_started"])
        ws.pushJSON(["type": "response.output_audio.delta", "delta": Data(count: 8).base64EncodedString()])
        ws.pushJSON(["type": "response.function_call_arguments.done", "call_id": "c9", "name": "delegate_task", "arguments": "{}"])
        ws.pushJSON(["type": "response.function_call_arguments.done", "call_id": "c9", "name": "delegate_task", "arguments": "{}"])
        ws.pushJSON(["type": "response.done"])
        let seen = await collector.value
        XCTAssertEqual(seen, ["speak", "stop", "audio:8@24000", "tool:c9:delegate_task", "done"])

        await p.sendToolResult(callID: "c9", outputJSON: "{}")
        try await Task.sleep(nanoseconds: 50_000_000)
        let types = ws.sentJSON.compactMap { $0["type"] as? String }
        XCTAssertEqual(Array(types.suffix(2)), ["conversation.item.create", "response.create"])
    }

    // MARK: Turn frames

    /// A generous frame deadline keeps these tests independent of machine load; only the slow-frame test uses
    /// the real 300 ms.
    /// Providers under test, kept alive until the test ends: the receive loop holds its provider weakly (a dropped
    /// provider stops listening), so a test that discards the returned provider would race its own receive loop.
    private var alive: [OpenAIRealtimeProvider] = []

    private func connected(_ ws: FakeWS, source: TurnFrameSource?, deadline: Duration = .seconds(5)) async throws -> OpenAIRealtimeProvider {
        var o = OpenAIRealtimeProvider.Options(apiKey: "sk"); o.turnFrameDeadline = deadline
        let p = OpenAIRealtimeProvider(options: o, connectionFactory: { _ in ws })
        p.setTurnFrameSource(source)
        try await p.connect(RealtimeSessionConfig(instructions: "hi", tools: []))
        alive.append(p)
        return p
    }

    override func tearDown() { alive.removeAll(); super.tearDown() }

    private static let frame = TurnFrame(frame: EncodedFrame(jpeg: Data([0xFF, 0xD8]), capturedAt: Date(), displayID: 1,
                                                             pixelWidth: 10, pixelHeight: 10, pointsPerPixel: 1),
                                         note: "（自动附上）")

    private func waitForSent(_ ws: FakeWS, type: String, count: Int = 1) async {
        for _ in 0..<500 where ws.sentJSON.filter({ $0["type"] as? String == type }).count < count {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testServerVADDoesNotAutoRespond() async throws {
        let ws = FakeWS()
        _ = try await connected(ws, source: nil)
        let td = (((ws.sentJSON.first?["session"] as? [String: Any])?["audio"] as? [String: Any])?["input"] as? [String: Any])?["turn_detection"] as? [String: Any]
        XCTAssertEqual(td?["create_response"] as? Bool, false)
    }

    func testCommittedTurnWithoutSourceJustResponds() async throws {
        let ws = FakeWS()
        _ = try await connected(ws, source: nil)
        ws.pushJSON(["type": "input_audio_buffer.speech_stopped"])
        ws.pushJSON(["type": "input_audio_buffer.committed"])
        await waitForSent(ws, type: "response.create")
        XCTAssertEqual(ws.sentJSON.compactMap { $0["type"] as? String }, ["session.update", "response.create"])
    }

    func testCommittedTurnAttachesFrameBeforeResponse() async throws {
        let ws = FakeWS()
        _ = try await connected(ws, source: { Self.frame })
        ws.pushJSON(["type": "input_audio_buffer.speech_stopped"])
        ws.pushJSON(["type": "input_audio_buffer.committed"])
        await waitForSent(ws, type: "response.create")
        let types = ws.sentJSON.compactMap { $0["type"] as? String }
        XCTAssertEqual(types, ["session.update", "conversation.item.create", "response.create"])
        let content = (ws.sentJSON[1]["item"] as? [String: Any])?["content"] as? [[String: Any]]
        XCTAssertEqual(content?.compactMap { $0["type"] as? String }, ["input_text", "input_image"])
    }

    func testUnchangedScreenSkipsImage() async throws {
        let ws = FakeWS()
        _ = try await connected(ws, source: { nil })
        ws.pushJSON(["type": "input_audio_buffer.committed"])
        await waitForSent(ws, type: "response.create")
        XCTAssertFalse(ws.sentJSON.contains { $0["type"] as? String == "conversation.item.create" })
    }

    func testSlowFrameIsDroppedNotWaitedFor() async throws {
        let ws = FakeWS()
        _ = try await connected(ws, source: { try? await Task.sleep(nanoseconds: 10_000_000_000); return Self.frame },
                                deadline: .milliseconds(300))
        let t0 = Date()
        ws.pushJSON(["type": "input_audio_buffer.committed"])
        for _ in 0..<500 where !ws.sentJSON.contains(where: { $0["type"] as? String == "response.create" }) {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertLessThan(Date().timeIntervalSince(t0), 4.0, "answered after the deadline, not after the 10 s capture")
        XCTAssertFalse(ws.sentJSON.contains { $0["type"] as? String == "conversation.item.create" })
    }

    func testOldTurnImagesAreDeleted() async throws {
        let ws = FakeWS()
        _ = try await connected(ws, source: { Self.frame })
        for i in 1...3 {
            ws.pushJSON(["type": "input_audio_buffer.committed"])
            await waitForSent(ws, type: "response.create", count: i)
            ws.pushJSON(["type": "response.done"])
        }
        let deletes = ws.sentJSON.filter { $0["type"] as? String == "conversation.item.delete" }
        XCTAssertEqual(deletes.compactMap { $0["item_id"] as? String }, ["upd_turn_1"])
    }

    // MARK: Response gate

    private func creates(_ ws: FakeWS) -> [[String: Any]] { ws.sentJSON.filter { $0["type"] as? String == "response.create" } }

    func testNoticeDuringActiveResponseWaitsForDone() async throws {
        let ws = FakeWS()
        let p = try await connected(ws, source: nil)
        ws.pushJSON(["type": "input_audio_buffer.committed"])
        await waitForSent(ws, type: "response.create")
        await p.injectNotice("任务完成", priority: .normal)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(creates(ws).count, 1, "second response.create must wait")
        ws.pushJSON(["type": "response.done"])
        await waitForSent(ws, type: "response.create", count: 2)
        XCTAssertEqual(creates(ws).count, 2)
    }

    func testUserTurnPreemptsNoticeInProgress() async throws {
        let ws = FakeWS()
        let p = try await connected(ws, source: nil)
        await p.injectNotice("任务完成", priority: .normal)
        await waitForSent(ws, type: "response.create")
        ws.pushJSON(["type": "input_audio_buffer.committed"])
        await waitForSent(ws, type: "response.cancel")
        XCTAssertEqual(creates(ws).count, 1)
        ws.pushJSON(["type": "response.done"])          // the cancelled notice ends
        await waitForSent(ws, type: "response.create", count: 2)
        XCTAssertNil((creates(ws).last?["response"] as? [String: Any])?["instructions"], "the user's turn, not the notice")
    }

    func testBargeInDuringFrameFetchDropsStaleTurn() async throws {
        let ws = FakeWS()
        _ = try await connected(ws, source: { try? await Task.sleep(nanoseconds: 150_000_000); return Self.frame })
        ws.pushJSON(["type": "input_audio_buffer.committed"])
        try await Task.sleep(nanoseconds: 30_000_000)
        ws.pushJSON(["type": "input_audio_buffer.speech_started"])   // user talks again mid-fetch
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(creates(ws).isEmpty)
        XCTAssertFalse(ws.sentJSON.contains { $0["type"] as? String == "conversation.item.create" })
    }

    func testRejectedCreateFreesTheGate() async throws {
        let ws = FakeWS()
        let p = try await connected(ws, source: nil)
        ws.pushJSON(["type": "input_audio_buffer.committed"])
        await waitForSent(ws, type: "response.create")
        let eid = creates(ws).first?["event_id"] as? String
        XCTAssertNotNil(eid)
        ws.pushJSON(["type": "error", "error": ["type": "invalid_request_error", "code": "x", "message": "bad", "event_id": eid!]])
        try await Task.sleep(nanoseconds: 50_000_000)
        await p.injectNotice("任务完成", priority: .normal)
        await waitForSent(ws, type: "response.create", count: 2)
        XCTAssertEqual(creates(ws).count, 2)
    }

    func testFrameCountsAsSeenOnlyWhenSent() async throws {
        let ws = FakeWS()
        let flag = SeenFlag()
        let shot = TurnFrame(frame: Self.frame.frame, note: "n", delivered: { flag.set() })
        _ = try await connected(ws, source: { shot })
        ws.pushJSON(["type": "input_audio_buffer.committed"])
        await waitForSent(ws, type: "response.create")
        XCTAssertTrue(flag.value)
    }
}

private final class SeenFlag: @unchecked Sendable {
    private let lock = NSLock(); private var v = false
    func set() { lock.withLock { v = true } }
    var value: Bool { lock.withLock { v } }

}


extension OpenAIRealtimeProviderTests {
    func testOneDisconnectedPerConnectionHoweverItEnds() async throws {
        let ws = FakeWS()
        let p = OpenAIRealtimeProvider(options: .init(apiKey: "sk"), connectionFactory: { _ in ws })
        let n = DisconnectCount()
        let counter = Task { for await e in p.events { if case .disconnected = e { n.bump() } } }
        defer { counter.cancel() }
        try await p.connect(RealtimeSessionConfig(instructions: "", tools: []))
        try await Task.sleep(nanoseconds: 50_000_000)
        await p.close()            // announces once
        ws.failPending()           // the reader's own error must not announce again
        try await Task.sleep(nanoseconds: 100_000_000)
        try await p.connect(RealtimeSessionConfig(instructions: "", tools: []))
        try await Task.sleep(nanoseconds: 50_000_000)
        ws.failPending()           // a real drop of the second connection: announced once
        try await Task.sleep(nanoseconds: 100_000_000)
        await p.close()            // already announced: silent
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(n.value, 2)
    }
}

final class DisconnectCount: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    func bump() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}
