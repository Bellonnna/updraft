import XCTest
@testable import Realtime
import UpdraftCore

final class GPTLiveProviderTests: XCTestCase {
    private func makeConnected() async throws -> (GPTLiveProvider, FakeWS) {
        let ws = FakeWS()
        let p = GPTLiveProvider(options: .init(apiKey: "k"), connectionFactory: { req in ws.request = req; return ws })
        try await p.connect(RealtimeSessionConfig(instructions: "你是助手", tools: [
            ToolSpec(name: "look_screen", description: "看屏幕", parametersJSON: #"{"type":"object","properties":{"target":{"type":"string"}}}"#)
        ]))
        return (p, ws)
    }

    /// Waits until the provider's send queue has flushed `count` messages.
    private func waitSent(_ ws: FakeWS, _ count: Int) async {
        for _ in 0..<100 where ws.sentJSON.count < count { try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func nextEvent(_ it: inout AsyncStream<RealtimeEvent>.AsyncIterator) async -> RealtimeEvent? { await it.next() }

    func testSessionStartIsFirstAndDeclaresBackendTools() async throws {
        let (_, ws) = try await makeConnected()
        XCTAssertEqual(ws.request?.url?.absoluteString, "wss://api.openai.com/v1/live/sessions")
        XCTAssertEqual(ws.request?.value(forHTTPHeaderField: "Authorization"), "Bearer k")
        let start = try XCTUnwrap(ws.sentJSON.first)
        XCTAssertEqual(start["type"] as? String, "session.start")
        let session = try XCTUnwrap(start["session"] as? [String: Any])
        XCTAssertEqual(session["model"] as? String, "gpt-live-1.2")
        let format = (session["audio"] as? [String: Any])?["format"] as? [String: Any]
        XCTAssertEqual(format?["rate"] as? Int, 16_000)
        let delegation = try XCTUnwrap(session["delegation"] as? [String: Any])
        XCTAssertEqual(delegation["type"] as? String, "responses")
        let responses = try XCTUnwrap(delegation["responses"] as? [String: Any])
        XCTAssertEqual(responses["model"] as? String, "gpt-6-luna")
        XCTAssertEqual((responses["tools"] as? [[String: Any]])?.first?["name"] as? String, "look_screen")
    }

    func testBackendFunctionCallRoundTripAttachesScreenshotThenResumes() async throws {
        let (p, ws) = try await makeConnected()
        var it = p.events.makeAsyncIterator()
        ws.pushJSON(["type": "session.started", "session": ["id": "s1"]])
        guard case .connected = await nextEvent(&it) else { return XCTFail("expected connected") }

        // Argument-done alone must not fire; the output_item.done item does.
        ws.pushJSON(["type": "response.event", "delegation_id": "d1",
                     "event": ["type": "response.function_call_arguments.done", "call_id": "c1", "arguments": "{}"]])
        let call: [String: Any] = ["type": "function_call", "call_id": "c1", "name": "look_screen", "arguments": #"{"target":"screen"}"#]
        ws.pushJSON(["type": "response.event", "delegation_id": "d1", "event": ["type": "response.output_item.done", "item": call]])
        ws.pushJSON(["type": "response.event", "delegation_id": "d1", "event": ["type": "response.output_item.done", "item": call]])
        guard case .toolCall(let id, let name, let args) = await nextEvent(&it) else { return XCTFail("expected tool call") }
        XCTAssertEqual(id, "c1"); XCTAssertEqual(name, "look_screen"); XCTAssertTrue(args.contains("screen"))

        p.sendFrame(EncodedFrame(jpeg: Data([1, 2, 3]), capturedAt: Date(), displayID: 1, pixelWidth: 640, pixelHeight: 400,
                                 pointsPerPixel: 1))
        await p.sendToolResult(callID: "c1", outputJSON: #"{"status":"attached"}"#)
        await waitSent(ws, 4)
        let tail = ws.sentJSON.suffix(3)
        XCTAssertEqual(tail.map { $0["type"] as? String }, ["response.item.create", "response.item.create", "response.create"])
        let output = tail.first?["item"] as? [String: Any]
        XCTAssertEqual(output?["type"] as? String, "function_call_output")
        XCTAssertEqual(output?["call_id"] as? String, "c1")
        let image = (tail.dropFirst().first?["item"] as? [String: Any])?["content"] as? [[String: Any]]
        XCTAssertEqual(image?.last?["type"] as? String, "input_image")
    }

    func testAudioOutThenGapEndsTurnAndSpeechBargesIn() async throws {
        var opts = GPTLiveProvider.Options(apiKey: "k"); opts.turnGap = .milliseconds(50)
        let ws = FakeWS()
        let p = GPTLiveProvider(options: opts, connectionFactory: { _ in ws })
        try await p.connect(RealtimeSessionConfig(instructions: "", tools: []))
        var it = p.events.makeAsyncIterator()
        ws.pushJSON(["type": "session.output_audio.delta", "delta": Data([0, 0, 1, 0]).base64EncodedString()])
        guard case .audioOut(_, let rate) = await nextEvent(&it) else { return XCTFail("expected audio") }
        XCTAssertEqual(rate, 16_000)
        ws.pushJSON(["type": "session.input_transcript.delta", "delta": "嗯"])
        guard case .userTranscript = await nextEvent(&it) else { return XCTFail("expected transcript") }
        ws.pushJSON(["type": "session.input_transcript.delta", "delta": "等一下"])
        guard case .userTranscript = await nextEvent(&it) else { return XCTFail("expected transcript") }
        guard case .userStartedSpeaking = await nextEvent(&it) else { return XCTFail("a real interjection should barge in") }
        guard case .stopPlayback = await nextEvent(&it) else { return XCTFail("expected flush") }
    }

    func testTurnDoneAfterAudioGap() async throws {
        var opts = GPTLiveProvider.Options(apiKey: "k"); opts.turnGap = .milliseconds(30)
        let ws = FakeWS()
        let p = GPTLiveProvider(options: opts, connectionFactory: { _ in ws })
        try await p.connect(RealtimeSessionConfig(instructions: "", tools: []))
        var it = p.events.makeAsyncIterator()
        ws.pushJSON(["type": "session.output_audio.delta", "delta": Data([0, 0]).base64EncodedString()])
        guard case .audioOut = await nextEvent(&it) else { return XCTFail("expected audio") }
        guard case .assistantTurnDone = await nextEvent(&it) else { return XCTFail("expected turn done after the gap") }
    }

    func testNoticesUseCommentaryOrThinking() async throws {
        let (p, ws) = try await makeConnected()
        await p.injectNotice("下载完成", priority: .normal)
        await p.injectNotice("背景信息", priority: .ambient)
        await waitSent(ws, 3)
        let types = ws.sentJSON.dropFirst().map { $0["type"] as? String }
        XCTAssertEqual(types, ["session.commentary.append", "session.thinking.append"])
        XCTAssertTrue(ws.sentJSON[1]["delegation_id"] is NSNull)
    }
}
