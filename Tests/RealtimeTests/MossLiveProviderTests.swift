import XCTest
@testable import Realtime
import UpdraftCore

final class FakeWS: WSConnection, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var sent: [WSMessage] = []
    private var inbox: [WSMessage] = []
    private var waiters: [CheckedContinuation<WSMessage, Error>] = []
    var request: URLRequest?
    var onSend: ((WSMessage, FakeWS) -> Void)?

    func push(_ m: WSMessage) {
        let w: CheckedContinuation<WSMessage, Error>? = lock.withLock {
            if !waiters.isEmpty { return waiters.removeFirst() }
            inbox.append(m); return nil
        }
        w?.resume(returning: m)
    }
    func pushJSON(_ obj: [String: Any]) { push(.text(JSONText.encode(obj))) }
    func send(_ m: WSMessage) async throws { lock.withLock { sent.append(m) }; onSend?(m, self) }
    func receive() async throws -> WSMessage {
        try await withCheckedThrowingContinuation { c in
            let m: WSMessage? = lock.withLock {
                if !inbox.isEmpty { return inbox.removeFirst() }
                waiters.append(c); return nil
            }
            if let m { c.resume(returning: m) }
        }
    }
    func close() {}
    /// Make pending and future receives throw, like a socket torn down under the reader.
    func failPending() {
        let ws: [CheckedContinuation<WSMessage, Error>] = lock.withLock { let w = waiters; waiters = []; return w }
        for w in ws { w.resume(throwing: URLError(.networkConnectionLost)) }
    }
    var sentJSON: [[String: Any]] { lock.withLock { sent }.compactMap { if case .text(let s) = $0 { JSONText.decode(s) } else { nil } } }
    var sentActions: [String] { sentJSON.compactMap { $0["action"] as? String } }
}

final class MossLiveProviderTests: XCTestCase {
    func makeConnected() async throws -> (MossLiveProvider, FakeWS) {
        let ws = FakeWS()
        ws.onSend = { m, ws in
            if case .text(let s) = m, JSONText.decode(s)?["action"] as? String == "attach_session" {
                ws.pushJSON(["action": "session_attached", "data": ["session_id": "s1"]])
            }
        }
        var opts = MossLiveProvider.Options(apiKey: "k"); opts.userID = "u1"
        let p = MossLiveProvider(options: opts, connectionFactory: { req in ws.request = req; return ws })
        try await p.connect(RealtimeSessionConfig(instructions: "你是助手", tools: [
            ToolSpec(name: "delegate_task", description: "委派", parametersJSON: #"{"type":"object","properties":{"goal":{"type":"string"}}}"#)
        ]))
        return (p, ws)
    }

    func testHandshakeAndSetup() async throws {
        let (_, ws) = try await makeConnected()
        XCTAssertEqual(ws.request?.value(forHTTPHeaderField: "Authorization"), "Bearer k")
        XCTAssertTrue(ws.request?.url?.absoluteString.contains("model=moss-live-1.1") ?? false)
        XCTAssertTrue(ws.request?.url?.absoluteString.contains("user=u1") ?? false)
        XCTAssertEqual(Array(ws.sentActions.prefix(5)), ["attach_session", "session.update", "media.mode", "media.configure", "client_context.update"])
        let update = ws.sentJSON[1]["session"] as? [String: Any]
        let tools = update?["tools"] as? [[String: Any]]
        XCTAssertEqual(tools?.first?["name"] as? String, "delegate_task")
        XCTAssertEqual((tools?.first?["parameters"] as? [String: Any])?["type"] as? String, "object")
        XCTAssertEqual((update?["wake_policy"] as? [String: Any])?["type"] as? String, "none")
        // Without an explicit interval the server samples 1 fps at 512 px, whatever we upload.
        let video = ws.sentJSON[3]["video"] as? [String: Any]
        XCTAssertEqual(video?["interval_ms"] as? Int, 200)
        XCTAssertEqual(video?["max_long_side"] as? Int, 960)
        XCTAssertEqual((video?["stream"] as? [String: Any])?["codecs"] as? [String], ["h264"])
    }

    func testAudioFramingAndVideoPacket() async throws {
        let (p, ws) = try await makeConnected()
        p.sendAudio(Data([1, 2, 3, 4]))
        try await Task.sleep(nanoseconds: 50_000_000)
        let bins = ws.sent.compactMap { if case .binary(let d) = $0 { d } else { nil } }
        XCTAssertEqual(bins.last, Data([0x00, 1, 2, 3, 4]))
        let v = MossLiveProvider.videoPacket(Data([9]), keyframe: true, captureSamples: 0x0102)
        XCTAssertEqual(Array(v), [0x06, 0x02, 0x01, 0, 0, 0, 0, 0, 0, 0x01, 9])
    }

    func testEventMappingAndToolRoundTrip() async throws {
        let (p, ws) = try await makeConnected()
        let collector = Task { () -> [String] in
            var out: [String] = []
            for await e in p.events {
                switch e {
                case .connected: out.append("connected")
                case .userTranscript(let t, let f): out.append("user:\(t):\(f)")
                case .audioOut(let d, let sr): out.append("audio:\(d.count)@\(sr)")
                case .toolCall(let id, let n, _): out.append("tool:\(id):\(n)")
                case .stopPlayback: out.append("stop")
                case .assistantTurnDone: out.append("turnDone"); return out
                default: break
                }
            }
            return out
        }
        ws.pushJSON(["action": "input.transcript.done", "data": ["text": "帮我整理桌面"]])
        ws.pushJSON(["action": "response.audio.context", "data": ["chunk_id": 1]])
        ws.push(.binary(Data(count: 480)))
        ws.push(.binary(Data(count: 7)))  // not preceded by context → ignored
        ws.pushJSON(["action": "response.function_call_arguments.done", "data": ["call_id": "c1", "name": "delegate_task", "arguments": "{}"]])
        ws.pushJSON(["action": "response.function_call_arguments.done", "data": ["call_id": "c1", "name": "delegate_task", "arguments": "{}"]])
        ws.pushJSON(["action": "response.audio.stop", "data": [:]])
        ws.pushJSON(["action": "response.ended", "data": ["status": "completed"]])
        let seen = await collector.value
        XCTAssertEqual(seen, ["connected", "user:帮我整理桌面:true", "audio:480@24000", "tool:c1:delegate_task", "stop", "turnDone"])

        await p.sendToolResult(callID: "c1", outputJSON: #"{"task_id":"t1"}"#)
        ws.pushJSON(["action": "conversation.item.created", "data": ["item": ["type": "function_call_output", "call_id": "c1"]]])
        try await Task.sleep(nanoseconds: 100_000_000)
        let last = ws.sentJSON.last
        XCTAssertEqual(last?["action"] as? String, "response.create")
        XCTAssertEqual((last?["response"] as? [String: Any])?["call_ids"] as? [String], ["c1"])
    }

    func testContextInjection() async throws {
        let (p, ws) = try await makeConnected()
        let f = EncodedFrame(jpeg: Data([0xFF, 0xD8]), capturedAt: Date(), displayID: 1, pixelWidth: 10, pixelHeight: 10, pointsPerPixel: 1)
        await p.injectContext(ContextPack(wakeSource: .hotkey, preRollTranscript: "这个表格", frames: [f, f, f, f, f],
                                          timeline: [.init(kind: .appActivated, at: Date(), app: "Excel", detail: "Q4")]))
        try await Task.sleep(nanoseconds: 50_000_000)
        let item = ws.sentJSON.last?["item"] as? [String: Any]
        let content = item?["content"] as? [[String: Any]]
        XCTAssertEqual(content?.count, 4, "text + max 3 images")
        XCTAssertTrue((content?.first?["text"] as? String)?.contains("这个表格") ?? false)
        XCTAssertTrue((content?[1]["image_url"] as? String)?.hasPrefix("data:image/jpeg;base64,") ?? false)
    }
}
