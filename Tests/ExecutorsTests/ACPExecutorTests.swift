import XCTest
@testable import Executors
import UpdraftCore

/// Scripted ACP agent: replies to initialize / session/new, and during session/prompt streams updates and asks for
/// one permission before finishing.
final class FakeACPAgent: LineTransport, @unchecked Sendable {
    let incoming: AsyncStream<String>
    private let cont: AsyncStream<String>.Continuation
    private let lock = NSLock()
    private(set) var received: [JSONValue] = []
    private var promptID: JSONValue?

    init() { (incoming, cont) = AsyncStream.makeStream(of: String.self) }
    func emit(_ v: JSONValue) { cont.yield(v.encodedLine()) }
    func close() { cont.finish() }

    func send(_ line: String) throws {
        guard let msg = JSONValue.parse(line) else { return }
        lock.withLock { received.append(msg) }
        let id = msg["id"] ?? .null
        switch msg["method"]?.string {
        case "initialize":
            emit(["jsonrpc": "2.0", "id": id, "result": ["protocolVersion": 1, "agentCapabilities": [:]]])
        case "session/new":
            emit(["jsonrpc": "2.0", "id": id, "result": ["sessionId": "s1"]])
        case "session/prompt":
            lock.withLock { promptID = id }
            emit(["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": "s1", "update": [
                "sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "我先看看"]]]])
            emit(["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": "s1", "update": [
                "sessionUpdate": "tool_call", "toolCallId": "t1", "title": "编辑 ~/notes.md", "kind": "edit", "status": "pending"]]])
            emit(["jsonrpc": "2.0", "id": 99, "method": "session/request_permission", "params": [
                "sessionId": "s1", "toolCall": ["toolCallId": "t1", "title": "编辑 ~/notes.md"],
                "options": [["optionId": "always", "name": "总是允许", "kind": "allow_always"],
                            ["optionId": "once", "name": "允许", "kind": "allow_once"],
                            ["optionId": "no", "name": "拒绝", "kind": "reject_once"]]]])
        case nil:
            // Our answer to the permission request: finish the turn.
            guard case .number(99)? = msg["id"], let pid = lock.withLock({ promptID }) else { return }
            emit(["jsonrpc": "2.0", "method": "session/update", "params": ["sessionId": "s1", "update": [
                "sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "改好了"]]]])
            emit(["jsonrpc": "2.0", "id": pid, "result": ["stopReason": "end_turn"]])
        default:
            break
        }
    }

    var permissionAnswer: JSONValue? {
        lock.withLock { received.first { if case .number(99)? = $0["id"] { return true } else { return false } } }?["result"]
    }
}

final class ACPExecutorTests: XCTestCase {
    private let agent = ACPAgent(id: "fake", name: "Fake", binaries: ["sh"], args: [], account: "", install: "")

    func testPromptStreamsProgressAsksUserAndSummarizesLastMessage() async throws {
        let fake = FakeACPAgent()
        let exec = ACPExecutor(agent: agent, config: .init(cwd: URL(fileURLWithPath: "/tmp")), transportFactory: { _ in fake })
        let id = TaskID("t")
        var events: [ExecEvent] = []
        for try await e in exec.start(id, TaskSpec(goal: "改笔记")) {
            events.append(e)
            if case .needsConfirmation(let p, _) = e {
                XCTAssertTrue(p.contains("编辑 ~/notes.md"))
                try await exec.resolveConfirmation(id, approved: true)
            }
        }
        XCTAssertEqual(events.first, .started(sessionRef: "s1"))
        XCTAssertTrue(events.contains(.progress("编辑 ~/notes.md")))
        // Summary is the text after the last tool call, not the running commentary before it.
        XCTAssertEqual(events.last, .done(summary: "改好了"))
        // One-time approval only, never "always".
        XCTAssertEqual(fake.permissionAnswer?["outcome"]?["optionId"]?.string, "once")
        // Strict JSON-RPC framing for ACP peers.
        XCTAssertEqual(fake.received.first?["jsonrpc"]?.string, "2.0")
        XCTAssertEqual(fake.received.first?["params"]?["clientCapabilities"]?["terminal"], .bool(false))
    }

    func testPermissionOutcomeMapping() {
        let opts: [JSONValue] = [["optionId": "a", "kind": "allow_always"], ["optionId": "r", "kind": "reject_once"]]
        // No allow_once offered: refuse to escalate to "always", cancel instead.
        XCTAssertEqual(ACPExecutor.permissionOutcome(options: opts, approved: true)["outcome"]?["outcome"]?.string, "cancelled")
        XCTAssertEqual(ACPExecutor.permissionOutcome(options: opts, approved: false)["outcome"]?["optionId"]?.string, "r")
    }

    func testMCPServerGivesGUICapability() {
        let plain = ACPExecutor(agent: agent, config: .init(cwd: URL(fileURLWithPath: "/tmp")))
        let withCUA = ACPExecutor(agent: agent, config: .init(cwd: URL(fileURLWithPath: "/tmp"),
                                                               mcpServers: [.init(name: "cua", command: "/x")]))
        XCTAssertFalse(plain.capabilities.contains(.gui))
        XCTAssertTrue(withCUA.capabilities.contains(.gui))
    }

    func testCatalogHasDshAndUniqueIDs() {
        XCTAssertTrue(ACPCatalog.all.contains { $0.id == "dsh" && $0.args == ["--profile", "acp"] })
        XCTAssertEqual(Set(ACPCatalog.all.map(\.id)).count, ACPCatalog.all.count)
        XCTAssertEqual(ACPCatalog.custom(commandLine: "npx foo-acp --x")?.args, ["foo-acp", "--x"])
    }

    func testHostClaudeSessionVariablesAreDropped() {
        let inherited = ["CLAUDECODE": "1", "CLAUDE_CODE_ENTRYPOINT": "desktop", "ANTHROPIC_BASE_URL": "http://host",
                         "ANTHROPIC_DEFAULT_OPUS_MODEL": "x", "ANTHROPIC_API_KEY": "user-key", "HOME": "/Users/me",
                         "CLAUDE_CODE_HOST_AUTH_ENV_VAR": "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_AUTH_TOKEN": "host-token",
                         "USE_STAGING_OAUTH": "1"]
        let env = AgentEnvironment.withoutHostAgentSession(inherited)
        XCTAssertEqual(Set(env.keys), ["ANTHROPIC_API_KEY", "HOME"])
        // Outside a host session nothing is touched (a user's own ANTHROPIC_BASE_URL stays).
        XCTAssertEqual(AgentEnvironment.withoutHostAgentSession(["ANTHROPIC_BASE_URL": "u"]), ["ANTHROPIC_BASE_URL": "u"])
    }

    func testClaudeCodeACPAgent() {
        XCTAssertEqual(ACPCatalog.claudeCode.id, "claude-code")
        XCTAssertEqual(ACPCatalog.claudeCode.binaries, ["claude-agent-acp"])
        XCTAssertFalse(ACPCatalog.all.contains { $0.id == "claude-code" })   // not listed twice in settings
    }
}
