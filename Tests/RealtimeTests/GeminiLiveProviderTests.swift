import XCTest
@testable import Realtime
import UpdraftCore

final class GeminiLiveProviderTests: XCTestCase {
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = Date(timeIntervalSince1970: 1_000)
        func now() -> Date { lock.withLock { t } }
        func advance(_ s: TimeInterval) { lock.withLock { t += s } }
    }

    /// The service sends its JSON events as binary frames.
    static func bin(_ obj: [String: Any]) -> WSMessage { .binary(Data(JSONText.encode(obj).utf8)) }

    func makeConnected(clock: Clock = Clock()) async throws -> (GeminiLiveProvider, FakeWS) {
        let ws = FakeWS()
        ws.onSend = { m, ws in
            if case .text(let s) = m, JSONText.decode(s)?["event_type"] as? String == "interaction.create" {
                ws.push(Self.bin(["event_type": "interaction.created", "interaction_id": "i1"]))
            }
        }
        let p = GeminiLiveProvider(options: .init(apiKey: "k"), connectionFactory: { req in ws.request = req; return ws },
                                   now: { clock.now() })
        try await p.connect(RealtimeSessionConfig(instructions: "你是助手", tools: [
            ToolSpec(name: "delegate_task", description: "委派", parametersJSON: #"{"type":"object","properties":{"goal":{"type":"string"}}}"#)
        ]))
        return (p, ws)
    }

    func sent(_ ws: FakeWS, _ type: String) -> [[String: Any]] {
        ws.sentJSON.filter { $0["event_type"] as? String == type }
    }

    func testHandshake() async throws {
        let (_, ws) = try await makeConnected()
        XCTAssertEqual(ws.request?.value(forHTTPHeaderField: "x-goog-api-key"), "k")
        let create = try XCTUnwrap(sent(ws, "interaction.create").first)
        XCTAssertEqual(create["model"] as? String, "gemini-live-1")
        XCTAssertEqual(create["store"] as? Bool, false)
        XCTAssertEqual(create["system_instruction"] as? String, "你是助手")
        XCTAssertEqual((create["generation_config"] as? [String: Any])?["thinking_level"] as? String, "minimal")
        let tool = (create["tools"] as? [[String: Any]])?.first
        XCTAssertEqual(tool?["type"] as? String, "function")
        XCTAssertEqual(tool?["name"] as? String, "delegate_task")
        XCTAssertEqual((tool?["parameters"] as? [String: Any])?["type"] as? String, "object")
    }

    func testHandshakeErrorThrows() async {
        let ws = FakeWS()
        ws.onSend = { _, ws in ws.push(Self.bin(["event_type": "error", "error": ["code": 403, "message": "bad key"]])) }
        let p = GeminiLiveProvider(options: .init(apiKey: "k"), connectionFactory: { _ in ws })
        do {
            try await p.connect(RealtimeSessionConfig(instructions: "x", tools: []))
            XCTFail("should throw")
        } catch {
            XCTAssertTrue(String(describing: error).contains("bad key"))
        }
    }

    func testAudioIsChunkedTo100ms() async throws {
        let (p, ws) = try await makeConnected()
        p.sendAudio(Data(count: 8000))
        try await Task.sleep(nanoseconds: 50_000_000)
        let sizes = sent(ws, "input.audio.append").compactMap { ($0["data"] as? String).flatMap { Data(base64Encoded: $0)?.count } }
        XCTAssertEqual(sizes, [3200, 3200, 1600])
    }

    func testEventMapping() async throws {
        let (p, ws) = try await makeConnected()
        let collector = Task { () -> [String] in
            var out: [String] = []
            for await e in p.events {
                switch e {
                case .connected: out.append("connected")
                case .userStartedSpeaking: out.append("userStart")
                case .userStoppedSpeaking: out.append("userStop")
                case .userTranscript(let t, let f): out.append("user:\(t):\(f)")
                case .assistantTranscript(let t, let f): out.append("model:\(t):\(f)")
                case .audioOut(let d, let sr): out.append("audio:\(d.count)@\(sr)")
                case .toolCall(let id, let n, let a): out.append("tool:\(id):\(n):\(a)")
                case .stopPlayback: out.append("stop")
                case .assistantTurnDone: out.append("turnDone"); return out
                default: break
                }
            }
            return out
        }
        ws.push(Self.bin(["event_type": "interaction.status_update", "status": "in_progress"]))
        ws.push(Self.bin(["event_type": "output.transcript.start", "transcript_id": "tr_0", "source": "user"]))
        ws.push(Self.bin(["event_type": "output.transcript.delta", "transcript_id": "tr_0", "text": "你好，", "transcription_type": "final"]))
        ws.push(Self.bin(["event_type": "output.transcript.delta", "transcript_id": "tr_0", "text": "几点了", "transcription_type": "final"]))
        ws.push(Self.bin(["event_type": "output.transcript.stop", "transcript_id": "tr_0"]))
        ws.push(Self.bin(["event_type": "output.audio.start", "stream_id": "out_0", "mime_type": "audio/pcm;rate=24000"]))
        ws.push(Self.bin(["event_type": "output.transcript.start", "transcript_id": "tr_1", "source": "model"]))
        ws.push(Self.bin(["event_type": "output.audio.append", "stream_id": "out_0", "data": Data(count: 480).base64EncodedString()]))
        ws.push(Self.bin(["event_type": "output.transcript.delta", "transcript_id": "tr_1", "text": "十点", "transcription_type": "final"]))
        ws.push(Self.bin(["event_type": "function_call", "call_id": "c1", "name": "delegate_task", "arguments": ["goal": "x"]]))
        ws.push(Self.bin(["event_type": "output.interrupted"]))
        ws.push(Self.bin(["event_type": "output.transcript.stop", "transcript_id": "tr_1"]))
        ws.push(Self.bin(["event_type": "interaction.status_update", "status": "idle"]))
        let seen = await collector.value
        XCTAssertEqual(seen, ["connected", "userStart", "user:你好，:false", "user:几点了:false", "userStop", "user:你好，几点了:true",
                              "audio:480@24000", "model:十点:false", #"tool:c1:delegate_task:{"goal":"x"}"#, "stop",
                              "model:十点:true", "turnDone"])

        await p.sendToolResult(callID: "c1", outputJSON: #"{"task_id":"t1"}"#)
        try await Task.sleep(nanoseconds: 50_000_000)
        let r = try XCTUnwrap(sent(ws, "function_result").last)
        XCTAssertEqual(r["call_id"] as? String, "c1")
        XCTAssertEqual(r["name"] as? String, "delegate_task")
        XCTAssertEqual(r["is_error"] as? Bool, false)
        XCTAssertEqual((r["result"] as? [String: Any])?["task_id"] as? String, "t1")
    }

    func testIdleWithoutModelOutputIsNotATurn() async throws {
        let (p, ws) = try await makeConnected()
        let collector = Task { () -> [String] in
            var out: [String] = []
            for await e in p.events {
                if case .assistantTurnDone = e { out.append("turnDone") }
                if case .error(let m) = e { out.append("error:\(m)"); return out }
            }
            return out
        }
        ws.push(Self.bin(["event_type": "interaction.status_update", "status": "idle"]))
        ws.push(Self.bin(["event_type": "error", "error": ["code": 400, "message": "x"]]))
        let seen = await collector.value
        XCTAssertEqual(seen, ["error:400: x"])
    }

    func testFramesArePacedNewestWins() async throws {
        let clock = Clock()
        let (p, ws) = try await makeConnected(clock: clock)
        func frame(_ b: UInt8) -> EncodedFrame {
            EncodedFrame(jpeg: Data([b]), capturedAt: Date(), displayID: 1, pixelWidth: 1, pixelHeight: 1, pointsPerPixel: 1)
        }
        p.sendFrame(frame(1))          // sent now
        clock.advance(0.9)
        p.sendFrame(frame(2))          // held: only 0.9 s since the last
        p.sendFrame(frame(3))          // replaces 2
        try await Task.sleep(nanoseconds: 50_000_000)
        var got = sent(ws, "input.video.append").compactMap { ($0["data"] as? String).flatMap { Data(base64Encoded: $0)?.first } }
        XCTAssertEqual(got, [1])
        clock.advance(0.1)
        try await Task.sleep(nanoseconds: 250_000_000)   // the 0.1 s timer fires
        got = sent(ws, "input.video.append").compactMap { ($0["data"] as? String).flatMap { Data(base64Encoded: $0)?.first } }
        XCTAssertEqual(got, [1, 3])
        XCTAssertEqual(sent(ws, "input.video.append").first?["mime_type"] as? String, "image/jpeg")
    }

    func testContextAndAmbientGoToInstructionsNormalNoticeSpeaks() async throws {
        let (p, ws) = try await makeConnected()
        await p.injectContext(ContextPack(wakeSource: .hotkey, preRollTranscript: "这个表格",
                                          timeline: [.init(kind: .appActivated, at: Date(), app: "Excel", detail: "Q4")]))
        await p.injectNotice("任务 A 在跑", priority: .ambient)
        await p.injectNotice("任务 B 做完了", priority: .normal)
        try await Task.sleep(nanoseconds: 50_000_000)
        let update = try XCTUnwrap(sent(ws, "interaction.update").last?["system_instruction"] as? String)
        XCTAssertTrue(update.hasPrefix("你是助手"))
        XCTAssertTrue(update.contains("这个表格"))
        XCTAssertTrue(update.contains("任务 A 在跑"))
        XCTAssertFalse(update.contains("任务 B"))
        let input = try XCTUnwrap(sent(ws, "input").last?["content"] as? [[String: Any]])
        XCTAssertTrue((input.first?["text"] as? String)?.contains("任务 B 做完了") ?? false)
        XCTAssertTrue(sent(ws, "input").count == 1, "context and ambient notes must not start a model turn")
    }
}
