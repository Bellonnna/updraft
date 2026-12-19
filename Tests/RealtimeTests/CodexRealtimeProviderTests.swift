import Executors
import Foundation
import Realtime
import UpdraftCore
import XCTest

private final class RealtimeTestTransport: LineTransport, Sendable {
    private let input = AsyncStream<String>.makeStream()
    private let output = AsyncStream<JSONValue>.makeStream()
    var incoming: AsyncStream<String> { input.stream }
    var sent: AsyncStream<JSONValue> { output.stream }

    func receive(_ message: JSONValue) {
        input.continuation.yield(message.encodedLine())
    }

    func send(_ line: String) throws {
        let message = try XCTUnwrap(JSONValue.parse(line))
        output.continuation.yield(message)
        guard let id = message["id"], let method = message["method"]?.string else { return }
        let result: JSONValue = method == "thread/start" ? ["thread": ["id": "t1"]] : [:]
        receive(["id": id, "result": result])
    }

    func close() {
        input.continuation.finish()
        output.continuation.finish()
    }
}

final class CodexRealtimeProviderTests: XCTestCase {
    private static let servers: JSONValue = ["test": ["command": "mock"]]

    // Bound the entire exchange, including connect() and close() waiting for replies.
    private func runSession(
        _ check: @escaping @Sendable (CodexRealtimeProvider, RealtimeTestTransport) async throws -> Void
    ) {
        let done = expectation(description: "Realtime exchange completed")
        let transport = RealtimeTestTransport()
        let task = Task {
            defer { done.fulfill() }
            let provider = CodexRealtimeProvider(
                config: .init(extraConfig: ["mcp_servers": Self.servers]),
                transportFactory: { transport }
            )
            do {
                try await provider.connect(.init(instructions: "prompt", tools: []))
                try await check(provider, transport)
            } catch {
                XCTFail("Realtime exchange failed: \(error)")
            }
            await provider.close()
        }
        wait(for: [done], timeout: 5)
        task.cancel()
        transport.close()
    }

    func testHandshakeNoticeAndStop() {
        runSession { provider, transport in
            var lines = transport.sent.makeAsyncIterator()
            let initialize = await lines.next()
            XCTAssertEqual(initialize?["method"], "initialize")
            XCTAssertEqual(initialize?["params"]?["capabilities"]?["experimentalApi"], .bool(true))
            let initialized = await lines.next()
            XCTAssertEqual(initialized?["method"], "initialized")
            XCTAssertNil(initialized?["id"])
            let thread = await lines.next()
            XCTAssertEqual(thread?["method"], "thread/start")
            XCTAssertEqual(thread?["params"]?["config"]?["mcp_servers"], Self.servers)
            let start = await lines.next()
            XCTAssertEqual(start?["method"], "thread/realtime/start")
            XCTAssertEqual(start?["params"]?["threadId"], "t1")
            XCTAssertEqual(start?["params"]?["outputModality"], "audio")
            XCTAssertEqual(start?["params"]?["prompt"], "prompt")

            await provider.injectNotice("进度", priority: .normal)
            let text = await lines.next()
            XCTAssertEqual(text?["method"], "thread/realtime/appendText")
            XCTAssertEqual(text?["params"]?["threadId"], "t1")
            XCTAssertEqual(text?["params"]?["role"], "developer")
            XCTAssertEqual(text?["params"]?["text"], "进度")

            await provider.close()
            let stop = await lines.next()
            XCTAssertEqual(stop?["method"], "thread/realtime/stop")
            XCTAssertEqual(stop?["params"]?["threadId"], "t1")
            let end = await lines.next()
            XCTAssertNil(end)
        }
    }

    func testAudioAndTranscripts() {
        runSession { provider, transport in
            var events = provider.events.makeAsyncIterator()
            guard case .connected? = await events.next() else { return XCTFail("Expected connection") }
            let pcm = Data([1, 2, 3, 4])
            transport.receive([
                "method": "thread/realtime/outputAudio/delta",
                "params": ["threadId": "t1", "audio": [
                    "data": .string(pcm.base64EncodedString()), "sampleRate": 24000, "numChannels": 1
                ]]
            ])
            guard case .audioOut(let data, let rate)? = await events.next() else {
                return XCTFail("Expected output audio")
            }
            XCTAssertEqual(data, pcm)
            XCTAssertEqual(rate, 24000)

            for role in ["user", "assistant"] {
                transport.receive([
                    "method": "thread/realtime/transcript/delta",
                    "params": ["threadId": "t1", "role": .string(role), "delta": "你"]
                ])
                transport.receive([
                    "method": "thread/realtime/transcript/done",
                    "params": ["threadId": "t1", "role": .string(role), "text": "你好"]
                ])
                for final in [false, true] {
                    switch await events.next() {
                    case .userTranscript(let text, let isFinal)?:
                        XCTAssertEqual(role, "user")
                        XCTAssertEqual(text, final ? "你好" : "你")
                        XCTAssertEqual(isFinal, final)
                    case .assistantTranscript(let text, let isFinal)?:
                        XCTAssertEqual(role, "assistant")
                        XCTAssertEqual(text, final ? "你好" : "你")
                        XCTAssertEqual(isFinal, final)
                    default:
                        return XCTFail("Expected transcript for \(role)")
                    }
                }
            }
        }
    }

    func testDeclinesApprovalsAndElicitation() {
        runSession { _, transport in
            transport.receive(["id": 101, "method": "item/commandExecution/requestApproval", "params": [:]])
            transport.receive(["id": 102, "method": "item/fileChange/requestApproval", "params": [:]])
            transport.receive(["id": 103, "method": "mcpServer/elicitation/request", "params": [:]])
            var replies: [JSONValue] = []
            for await message in transport.sent where message["result"] != nil {
                replies.append(message)
                if replies.count == 3 { break }
            }
            for id: JSONValue in [101, 102, 103] {
                let result = try XCTUnwrap(replies.first { $0["id"] == id }?["result"])
                XCTAssertEqual(result[id == 103 ? "action" : "decision"], "decline")
            }
        }
    }

    func testAudioSentInCaptureOrder() {
        runSession { provider, transport in
            let frames = (0..<32).map { Data([UInt8($0), 0]) }
            for frame in frames { provider.sendAudio(frame) }
            var received: [String] = []
            for await message in transport.sent where message["method"] == "thread/realtime/appendAudio" {
                let params = try XCTUnwrap(message["params"])
                XCTAssertEqual(params["threadId"], "t1")
                let audio = try XCTUnwrap(params["audio"])
                XCTAssertEqual(audio["sampleRate"], 16000)
                XCTAssertEqual(audio["numChannels"], 1)
                received.append(try XCTUnwrap(audio["data"]?.string))
                if received.count == frames.count { break }
            }
            XCTAssertEqual(received, frames.map { $0.base64EncodedString() })
        }
    }

    func testContextAndLocalInterrupt() {
        runSession { provider, transport in
            await provider.injectContext(.init(wakeSource: .hotkey, preRollTranscript: "刚才的语音"))
            for await message in transport.sent where message["method"] == "thread/realtime/appendText" {
                XCTAssertEqual(message["params"]?["role"], "developer")
                XCTAssertTrue(message["params"]?["text"]?.string?.contains("刚才的语音") == true)
                break
            }
            var events = provider.events.makeAsyncIterator()
            _ = await events.next()
            provider.interrupt()
            guard case .stopPlayback? = await events.next() else { return XCTFail("Expected local interrupt") }
        }
    }

    func testThreadRoutingAndRemoteClose() {
        runSession { provider, transport in
            var events = provider.events.makeAsyncIterator()
            var thread = provider.threadEvents.makeAsyncIterator()
            _ = await events.next()
            transport.receive(["method": "thread/realtime/closed", "params": ["threadId": "other"]])
            transport.receive(["method": "thread/realtime/started", "params": ["threadId": "t1", "version": "v3"]])
            let item: JSONValue = ["method": "item/started", "params": ["threadId": "t1", "turnId": "turn"]]
            transport.receive(item)
            transport.receive(["method": "thread/realtime/error", "params": ["threadId": "t1", "message": "problem"]])
            transport.receive(["method": "thread/realtime/closed", "params": ["threadId": "t1", "reason": "closed"]])
            let forwarded = await thread.next()
            XCTAssertEqual(forwarded, item)
            guard case .error("problem")? = await events.next() else { return XCTFail("Expected error") }
            guard case .disconnected(let reason)? = await events.next() else { return XCTFail("Expected disconnect") }
            XCTAssertEqual(reason, "closed")
            let last = await events.next()
            XCTAssertNil(last)
        }
    }
}
