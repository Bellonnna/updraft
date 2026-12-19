import XCTest
@testable import Executors
import UpdraftCore

final class FakeClaude: LineTransport, @unchecked Sendable {
    let incoming: AsyncStream<String>
    private let cont: AsyncStream<String>.Continuation
    var fail = false
    private(set) var inputs: [String] = []
    private(set) var closed = false
    init() { (incoming, cont) = AsyncStream.makeStream(of: String.self) }
    func emit(_ v: JSONValue) { cont.yield(v.encodedLine()) }
    func close() { closed = true; cont.finish() }
    func send(_ line: String) throws {
        inputs.append(line)
        guard inputs.count == 1 else { return }
        emit(["type": "system", "subtype": "init", "session_id": "s1"])
        emit(["type": "assistant", "message": ["content": [["type": "text", "text": "好的"], ["type": "tool_use", "name": "Bash", "input": [:]]]]])
        emit(fail ? ["type": "result", "subtype": "error_during_execution", "is_error": true, "result": "坏了"]
                  : ["type": "result", "subtype": "success", "is_error": false, "result": "搞定"])
    }
}

final class ClaudeCodeExecutorTests: XCTestCase {
    func testStreamMapping() async throws {
        let fake = FakeClaude()
        let ex = ClaudeCodeExecutor(transportFactory: { args in
            XCTAssertTrue(args.contains("stream-json")); XCTAssertFalse(args.contains("bypassPermissions"))
            return fake
        })
        var events: [ExecEvent] = []
        for try await e in ex.start(TaskID("t"), TaskSpec(goal: "写个脚本")) { events.append(e) }
        XCTAssertEqual(events, [.started(sessionRef: "s1"), .progress("好的"), .progress("调用工具：Bash"), .done(summary: "搞定")])
        XCTAssertTrue(fake.closed)
        XCTAssertTrue(fake.inputs[0].contains("写个脚本"))
    }

    func testErrorResult() async {
        let fake = FakeClaude(); fake.fail = true
        let ex = ClaudeCodeExecutor(transportFactory: { _ in fake })
        do { for try await _ in ex.start(TaskID("t"), TaskSpec(goal: "x")) {} ; XCTFail("expected error") }
        catch { XCTAssertEqual((error as? ExecutorError)?.description, "坏了") }
    }
}
