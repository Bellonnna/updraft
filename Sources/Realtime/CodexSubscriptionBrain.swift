import Executors
import Foundation
import UpdraftCore

/// Text brain that runs on the user's ChatGPT subscription through the local `codex app-server`.
/// No API key: the thread is an isolated, ephemeral one (`isolatedDynamicTools`) that carries only
/// our instructions and our tools, with no shell, files, MCP or Codex system prompt.
/// VERIFIED 2026-12-21 (brain-probe): gpt-6-luna first token ≈1.0–2.8 s, tool calls work.
/// Usage counts against the user's Codex limits.
public final class CodexSubscriptionBrain: ChatBrain, @unchecked Sendable {
    public struct Config: Sendable {
        public var codexPath: String?
        public var model: String?
        public var effort: String?
        public init(codexPath: String? = nil, model: String? = "gpt-6-luna", effort: String? = "low") {
            self.codexPath = codexPath; self.model = model; self.effort = effort
        }
    }

    public var id: String { "codex-subscription:\(config.model ?? "default")" }
    private let config: Config
    private let transportFactory: @Sendable () throws -> any LineTransport
    private let lock = NSLock()
    private var rpc: JSONRPCLineClient?
    private var threadID: String?
    private var turnID: String?
    private var sink: AsyncStream<BrainEvent>.Continuation?
    /// Tool callId -> JSON-RPC request id that awaits our answer.
    private var calls: [String: JSONValue] = [:]

    public init(config: Config = Config(), transportFactory: (@Sendable () throws -> any LineTransport)? = nil) {
        self.config = config
        self.transportFactory = transportFactory ?? {
            guard let path = config.codexPath ?? CodexAppServerExecutor.resolvePath() else {
                throw ExecutorError("找不到 codex（需要安装 ChatGPT 桌面版或 Codex CLI 并登录）")
            }
            return try ProcessLineTransport(executable: URL(fileURLWithPath: path), arguments: ["app-server"],
                                            cwd: FileManager.default.temporaryDirectory)
        }
    }

    static func dynamicTools(_ specs: [ToolSpec]) -> JSONValue {
        .array(specs.map { s in
            ["type": "function", "name": .string(s.name), "description": .string(s.description),
             "inputSchema": JSONValue.parse(s.parametersJSON) ?? ["type": "object"]]
        })
    }

    public func start(instructions: String, tools: [ToolSpec]) async throws {
        let client = JSONRPCLineClient(transport: SerializedLines(try transportFactory()))
        lock.withLock { rpc = client }
        Task { [weak self] in
            for await message in client.inbound { self?.handle(message, client) }
            self?.lock.withLock { self?.sink }?.yield(.error("codex app-server 连接中断"))
            self?.endTurn()
        }
        _ = try await client.request("initialize", [
            "clientInfo": ["name": "updraft", "title": "Updraft", "version": "0.1.0"],
            "capabilities": ["experimentalApi": true],
        ])
        try client.notify("initialized")
        var params: [String: JSONValue] = [
            "ephemeral": true, "isolatedDynamicTools": true, "environments": [],
            "dynamicTools": Self.dynamicTools(tools),
            "baseInstructions": .string(instructions.isEmpty ? "你是 Updraft，Mac 上的语音助手。" : instructions),
            "developerInstructions": .string(VoiceStyle.rules),
        ]
        if let m = config.model { params["model"] = .string(m) }
        let result = try await client.request("thread/start", .object(params))
        guard let tid = result["thread"]?["id"]?.string else { throw ExecutorError("thread/start 没有返回 thread.id") }
        lock.withLock { threadID = tid }
    }

    /// Late events from a cancelled turn are dropped. While turn/start is in flight the first id seen wins.
    private func adopt(_ turn: String?) -> AsyncStream<BrainEvent>.Continuation? {
        lock.withLock {
            guard let turn, sink != nil else { return nil }
            if turnID == "pending" { turnID = turn }
            return turnID == turn ? sink : nil
        }
    }

    private func handle(_ message: JSONRPCLineClient.Inbound, _ client: JSONRPCLineClient) {
        switch message {
        case .request(let id, "item/tool/call", let p):
            guard let callID = p["callId"]?.string, let tool = p["tool"]?.string else { return }
            let current = adopt(p["turnId"]?.string)
            if current != nil { lock.withLock { calls[callID] = id } }
            guard let current else {
                try? client.respond(to: id, result: ["success": false, "errorMessage": "turn was cancelled"])
                return
            }
            let args = p["arguments"].map { $0.encodedLine() } ?? "{}"
            current.yield(.toolCall(callID: callID, name: tool, argumentsJSON: args))
        case .request(let id, let method, _):
            // Isolated threads have no shell or files; refuse anything else that asks.
            let no: JSONValue = method == "item/permissions/requestApproval"
                ? ["permissions": [:], "scope": "turn"] : CodexAppServerExecutor.answer(method: method, approved: false)
            try? client.respond(to: id, result: no)
        case .notification("item/agentMessage/delta", let p):
            if let d = p["delta"]?.string, !d.isEmpty { adopt(p["turnId"]?.string)?.yield(.textDelta(d)) }
        case .notification("turn/completed", let p):
            guard let s = adopt(p["turn"]?["id"]?.string ?? p["turnId"]?.string) else { return }
            if let err = p["turn"]?["error"]?["message"]?.string { s.yield(.error(err)) }
            s.yield(.turnDone)
            endTurn()
        case .notification("error", let p):
            if let msg = p["error"]?["message"]?.string ?? p["message"]?.string { lock.withLock { sink }?.yield(.error(msg)) }
        default:
            break
        }
    }

    private func endTurn() {
        let s = lock.withLock { () -> AsyncStream<BrainEvent>.Continuation? in
            let s = sink; sink = nil; turnID = nil; calls.removeAll(); return s
        }
        s?.finish()
    }

    public func send(text: String, imageJPEG: Data?) async throws -> AsyncStream<BrainEvent> {
        await cancelTurn()
        guard let (client, tid) = lock.withLock({ rpc.flatMap { r in threadID.map { (r, $0) } } }) else {
            throw ExecutorError("大脑还没有启动")
        }
        var input: [JSONValue] = [["type": "text", "text": .string(text)]]
        if let jpeg = imageJPEG {
            input.append(["type": "image", "url": .string("data:image/jpeg;base64," + jpeg.base64EncodedString())])
        }
        let (stream, cont) = AsyncStream<BrainEvent>.makeStream()
        lock.withLock { sink = cont; turnID = "pending" }
        var params: [String: JSONValue] = ["threadId": .string(tid), "input": .array(input)]
        if let e = config.effort { params["effort"] = .string(e) }
        do {
            let r = try await client.request("turn/start", .object(params))
            _ = adopt(r["turn"]?["id"]?.string)
        } catch {
            endTurn()
            throw error
        }
        return stream
    }

    public func submitToolResult(callID: String, outputJSON: String) async {
        guard let (client, id) = lock.withLock({ rpc.flatMap { r in calls.removeValue(forKey: callID).map { (r, $0) } } })
        else { return }
        try? client.respond(to: id, result: ["contentItems": [["type": "inputText", "text": .string(outputJSON)]], "success": true])
    }

    public func cancelTurn() async {
        let (client, tid, turn, pending) = lock.withLock { (rpc, threadID, turnID, calls) }
        endTurn()
        for (_, id) in pending { try? client?.respond(to: id, result: ["success": false, "errorMessage": "cancelled"]) }
        if let client, let tid, let turn, turn != "pending" {
            _ = try? await client.request("turn/interrupt", ["threadId": .string(tid), "turnId": .string(turn)], timeout: 5)
        }
    }

    public func close() async {
        await cancelTurn()
        lock.withLock { rpc }?.close()
    }
}
