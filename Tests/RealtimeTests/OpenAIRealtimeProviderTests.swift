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
}
