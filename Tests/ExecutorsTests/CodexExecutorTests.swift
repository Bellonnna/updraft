import XCTest
@testable import Executors
import UpdraftCore

/// In-memory fake of `codex app-server`.
final class FakeAppServer: LineTransport, @unchecked Sendable {
    let incoming: AsyncStream<String>
    private let cont: AsyncStream<String>.Continuation
    private let lock = NSLock()
    private(set) var received: [JSONValue] = []
    /// When true, the first turn asks for command approval before finishing.
    var askApproval = false
    /// When true, the first turn asks for a per-app approval (elicitation offering persist "always").
    var askAppApproval = false
    var turnSucceeds = true

    init() { (incoming, cont) = AsyncStream.makeStream(of: String.self) }

    func emit(_ v: JSONValue) { cont.yield(v.encodedLine()) }
    func close() { cont.finish() }

    func send(_ line: String) throws {
        guard let msg = JSONValue.parse(line) else { return }
        lock.withLock { received.append(msg) }
        let id = msg["id"] ?? .null
        switch msg["method"]?.string {
        case "initialize":
            emit(["id": id, "result": ["userAgent": "fake"]])
        case "thread/start":
            emit(["id": id, "result": ["thread": ["id": "th_1"]]])
        case "turn/start":
            emit(["id": id, "result": ["turn": ["id": "tu_1", "status": "inProgress"]]])
            emit(["method": "turn/started", "params": ["threadId": "th_1", "turn": ["id": "tu_1"]]])
            emit(["method": "item/started", "params": ["threadId": "th_1", "turnId": "tu_1",
                                                       "item": ["type": "commandExecution", "id": "i1", "command": "ls"]]])
            if askAppApproval {
                emit(["id": 901, "method": "mcpServer/elicitation/request",
                      "params": ["threadId": "th_1", "turnId": "tu_1", "serverName": "computer-use", "mode": "form",
                                 "message": "Allow ChatGPT to use Google Chrome?", "requestedSchema": [:],
                                 "_meta": ["persist": ["always"]]]])
            } else if askApproval {
                emit(["id": 900, "method": "item/commandExecution/requestApproval",
                      "params": ["threadId": "th_1", "turnId": "tu_1", "itemId": "i2", "command": "rm -rf build", "reason": "清理"]])
            } else {
                finishTurn()
            }
        case "turn/interrupt":
            emit(["id": id, "result": [:]])
            emit(["method": "turn/completed", "params": ["threadId": "th_1", "turn": ["id": "tu_1", "status": "interrupted"]]])
        case "turn/steer":
            emit(["id": id, "result": ["turnId": "tu_1"]])
        case nil:
            // response to our approval request
            if msg["id"] == .number(900) {
                if msg["result"]?["decision"]?.string == "accept" { finishTurn() }
            }
            if msg["id"] == .number(901), msg["result"]?["action"]?.string == "accept" { finishTurn() }
        default:
            emit(["id": id, "error": ["code": -32601, "message": "nope"]])
        }
    }

    private func finishTurn() {
        emit(["method": "item/completed", "params": ["threadId": "th_1", "turnId": "tu_1", "completedAtMs": 1,
                                                     "item": ["type": "agentMessage", "id": "m1", "text": "已整理好下载文件夹。"]]])
        emit(["method": "turn/completed", "params": ["threadId": "th_1",
              "turn": turnSucceeds ? ["id": "tu_1", "status": "completed"]
                                   : ["id": "tu_1", "status": "failed", "error": ["message": "boom"]]]])
    }
}

final class CodexExecutorTests: XCTestCase {
    func collect(_ s: AsyncThrowingStream<ExecEvent, Error>) async -> ([ExecEvent], Error?) {
        var out: [ExecEvent] = []
        do { for try await e in s { out.append(e) } ; return (out, nil) } catch { return (out, error) }
    }

    func testHappyPath() async {
        let fake = FakeAppServer()
        let ex = CodexAppServerExecutor(transportFactory: { fake })
        let (events, err) = await collect(ex.start(TaskID("t"), TaskSpec(goal: "整理下载文件夹", context: "用户刚才在看 Finder")))
        XCTAssertNil(err)
        XCTAssertEqual(events, [.started(sessionRef: "th_1"), .progress("执行命令：ls"),
                                .progress("已整理好下载文件夹。"), .done(summary: "已整理好下载文件夹。")])
        let turnStart = fake.received.first { $0["method"]?.string == "turn/start" }
        let text = turnStart?["params"]?["input"]?.array?.first?["text"]?.string ?? ""
        XCTAssertTrue(text.contains("整理下载文件夹") && text.contains("用户刚才在看 Finder"))
        let initNotified = fake.received.contains { $0["method"]?.string == "initialized" }
        XCTAssertTrue(initNotified)
    }

    func testFailureSurfacesError() async {
        let fake = FakeAppServer(); fake.turnSucceeds = false
        let ex = CodexAppServerExecutor(transportFactory: { fake })
        let (_, err) = await collect(ex.start(TaskID("t"), TaskSpec(goal: "x")))
        XCTAssertEqual((err as? ExecutorError)?.description, "boom")
    }

    func testApprovalThroughTaskHub() async throws {
        let fake = FakeAppServer(); fake.askApproval = true
        let hub = TaskHub()
        await hub.register(CodexAppServerExecutor(transportFactory: { fake }))
        let id = try await hub.delegate(TaskSpec(goal: "清理构建目录"))
        var waiting = false
        for _ in 0..<200 {
            if case .waitingConfirmation(let p) = await hub.snapshot(id)?.state { waiting = p.contains("rm -rf build"); break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(waiting)
        try await hub.confirm(id, approved: true)
        var done = false
        for _ in 0..<200 {
            if case .succeeded = await hub.snapshot(id)?.state { done = true; break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(done)
        let answered = fake.received.contains { $0["id"] == .number(900) && $0["result"]?["decision"]?.string == "accept" }
        XCTAssertTrue(answered)
    }

    func testAlwaysAnswerOnlyForElicitationsThatOfferIt() {
        let el = "mcpServer/elicitation/request"
        XCTAssertTrue(CodexAppServerExecutor.offersAlways(el, ["_meta": ["persist": ["always"]]]))
        XCTAssertFalse(CodexAppServerExecutor.offersAlways(el, ["_meta": .null]))
        XCTAssertFalse(CodexAppServerExecutor.offersAlways("item/commandExecution/requestApproval", ["_meta": ["persist": ["always"]]]))
        let always = CodexAppServerExecutor.answer(method: el, decision: .always)
        XCTAssertEqual(always["action"]?.string, "accept")
        XCTAssertEqual(always["_meta"]?["persist"]?.string, "always")
        XCTAssertEqual(CodexAppServerExecutor.answer(method: el, decision: .once)["_meta"], .null)
        XCTAssertEqual(CodexAppServerExecutor.answer(method: el, decision: .deny)["action"]?.string, "decline")
        // Commands never get a remembered approval.
        XCTAssertEqual(CodexAppServerExecutor.answer(method: "item/commandExecution/requestApproval", decision: .always)["decision"]?.string, "accept")
    }

    func testAppApprovalCanBeRememberedByCodex() async throws {
        let fake = FakeAppServer(); fake.askAppApproval = true
        let hub = TaskHub()
        let events = hub.events.subscribe()
        await hub.register(CodexAppServerExecutor(transportFactory: { fake }))
        let offered = Task { () -> Bool in
            for await e in events { if case .needsConfirmation(_, _, let a) = e { return a } }
            return false
        }
        let id = try await hub.delegate(TaskSpec(goal: "打开 Chrome"))
        let allowAlways = await offered.value
        XCTAssertTrue(allowAlways)
        try await hub.confirm(id, decision: .always)
        var done = false
        for _ in 0..<200 {
            if case .succeeded = await hub.snapshot(id)?.state { done = true; break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(done)
        let remembered = fake.received.contains {
            $0["id"] == .number(901) && $0["result"]?["action"]?.string == "accept" && $0["result"]?["_meta"]?["persist"]?.string == "always"
        }
        XCTAssertTrue(remembered)
    }

    func testRejectDeclinesAndInterrupts() async throws {
        let fake = FakeAppServer(); fake.askApproval = true
        let hub = TaskHub()
        await hub.register(CodexAppServerExecutor(transportFactory: { fake }))
        let id = try await hub.delegate(TaskSpec(goal: "清理"))
        for _ in 0..<200 {
            if case .waitingConfirmation = await hub.snapshot(id)?.state { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try await hub.confirm(id, approved: false)
        try await Task.sleep(nanoseconds: 100_000_000)
        let state = await hub.snapshot(id)?.state
        XCTAssertEqual(state, .cancelled)
        let declined = fake.received.contains { $0["id"] == .number(900) && $0["result"]?["decision"]?.string == "decline" }
        let interrupted = fake.received.contains { $0["method"]?.string == "turn/interrupt" }
        XCTAssertTrue(declined); XCTAssertTrue(interrupted)
    }
}

/// Server that never answers thread/start until released.
final class SlowStartServer: LineTransport, @unchecked Sendable {
    let incoming: AsyncStream<String>
    private let cont: AsyncStream<String>.Continuation
    private(set) var received: [JSONValue] = []
    var heldThreadStartID: JSONValue?
    init() { (incoming, cont) = AsyncStream.makeStream(of: String.self) }
    func emit(_ v: JSONValue) { cont.yield(v.encodedLine()) }
    func close() { cont.finish() }
    func send(_ line: String) throws {
        guard let msg = JSONValue.parse(line) else { return }
        received.append(msg)
        switch msg["method"]?.string {
        case "initialize": emit(["id": msg["id"] ?? .null, "result": [:]])
        case "thread/start": heldThreadStartID = msg["id"]
        default: if let id = msg["id"] { emit(["id": id, "result": ["turn": ["id": "tu"]]]) }
        }
    }
    func release() { if let id = heldThreadStartID { emit(["id": id, "result": ["thread": ["id": "th"]]]) } }
}

final class CodexEarlyCancelTests: XCTestCase {
    func testCancelDuringThreadStartNeverStartsTurn() async throws {
        let server = SlowStartServer()
        let ex = CodexAppServerExecutor(transportFactory: { server })
        let stream = ex.start(TaskID("t"), TaskSpec(goal: "x"))
        let consumer = Task { var n = 0; do { for try await _ in stream { n += 1 } } catch {}; return n }
        for _ in 0..<100 where server.heldThreadStartID == nil { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertNotNil(server.heldThreadStartID)
        await ex.cancel(TaskID("t"))         // emergency stop while thread/start is in flight
        server.release()
        _ = await consumer.value
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(server.received.contains { $0["method"]?.string == "turn/start" }, "no turn after cancel")
    }
}
