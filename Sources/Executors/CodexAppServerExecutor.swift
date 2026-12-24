import Foundation
import UpdraftCore

public struct ExecutorError: Error, CustomStringConvertible, Equatable {
    public var description: String
    public init(_ d: String) { description = d }
}

/// Drives Codex through `codex app-server` (JSON-RPC over stdio).
/// Uses the user's own Codex login (ChatGPT plan or API key). If the user's Codex config enables
/// the computer-use MCP, GUI tasks run on Codex's own CUA engine.
public final class CodexAppServerExecutor: Executor, @unchecked Sendable {
    public struct Config: Sendable {
        public var codexPath: String?
        public var cwd: URL
        public var model: String?
        /// read-only | workspace-write | danger-full-access. nil = the user's own Codex config (~/.codex/config.toml),
        /// so folders they already allowed Codex to use stay allowed; anything beyond that is asked through approval.
        public var sandbox: String?
        public var approvalPolicy: String     // untrusted | on-request | never
        public var developerInstructions: String
        /// Extra config overrides sent with thread/start (e.g. ["model_reasoning_effort": "low"]).
        public var extraConfig: [String: JSONValue] = [:]
        public init(codexPath: String? = nil,
                    cwd: URL = FileManager.default.homeDirectoryForCurrentUser,
                    model: String? = nil,
                    sandbox: String? = nil,
                    approvalPolicy: String = "on-request",
                    developerInstructions: String = CodexAppServerExecutor.defaultInstructions) {
            self.codexPath = codexPath; self.cwd = cwd; self.model = model
            self.sandbox = sandbox; self.approvalPolicy = approvalPolicy; self.developerInstructions = developerInstructions
        }
    }

    public static let defaultInstructions = """
    你是 Updraft 的后台执行器。用户通过实时语音助手把任务交给你，用户此刻可能在做别的事。
    - 直接动手完成任务，不要反问可以合理推断的细节。
    - 交付成品，不交付过程：做完先自己检查结果确实对（能运行就运行，能读回就读回），再把结果放在用户会用的地方——文件就地保存，网页停在结果页，消息只写进输入框、不要发送。
    - 发送消息、删除、付款、提交、发布等不可逆操作前，必须先请求批准。
    - 用户可能正在用电脑：如果操作界面的工具说需要前台或鼠标、用户正在使用，先做不需要界面的部分，稍后再试，不要反复重试，也不要自己把应用调到前台。
    - 结束时只说一句中文：做好了什么、结果在哪。不要列步骤、不要汇报检查过程。做不成就一句话说清原因和需要用户做什么。这句话会直接显示或读给用户。
    """

    public static let candidatePaths = [
        "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
        "/Applications/Codex.app/Contents/Resources/codex",
        "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
    ]

    public let id: String
    public let capabilities: ExecutorCaps = [.gui, .shell, .code, .web]
    private let config: Config
    private let transportFactory: @Sendable () throws -> LineTransport

    private struct TaskState {
        var threadID: String
        var turnID: String?
        var lastMessage: String?
        /// FIFO: answered in the order Codex asked, matching TaskHub's one-at-a-time confirmations.
        var pending: [(id: JSONValue, method: String)] = []
        var cancelled = false
        var cont: AsyncThrowingStream<ExecEvent, Error>.Continuation
    }

    private let lock = NSLock()
    private var client: JSONRPCLineClient?
    private var connecting: Task<JSONRPCLineClient, Error>?
    private var tasks: [TaskID: TaskState] = [:]
    private var byThread: [String: TaskID] = [:]

    public init(id: String = "codex", config: Config = Config(),
                transportFactory: (@Sendable () throws -> LineTransport)? = nil) {
        self.id = id
        self.config = config
        if let transportFactory {
            self.transportFactory = transportFactory
        } else {
            let cfg = config
            self.transportFactory = {
                guard let path = cfg.codexPath ?? CodexAppServerExecutor.resolvePath() else {
                    throw ExecutorError("找不到 codex 可执行文件")
                }
                return try ProcessLineTransport(executable: URL(fileURLWithPath: path), arguments: ["app-server"], cwd: cfg.cwd,
                                                environment: AgentEnvironment.environment())
            }
        }
    }

    public static func resolvePath() -> String? {
        // The ChatGPT app's bundled CLI first (always matches the signed-in account), then the user's own install.
        candidatePaths.first { FileManager.default.isExecutableFile(atPath: $0) } ?? AgentEnvironment.which(["codex"])
    }

    public func isAvailable() async -> Bool {
        (config.codexPath ?? Self.resolvePath()).map { FileManager.default.isExecutableFile(atPath: $0) } ?? false
    }

    /// Spawn and handshake the app-server now (≈1.4 s) so the first task doesn't wait for it. No thread, no tokens.
    public func prewarm() async { _ = try? await connected() }

    // MARK: Connection

    private func connected() async throws -> JSONRPCLineClient {
        let existing: Task<JSONRPCLineClient, Error> = lock.withLock {
            if let connecting { return connecting }
            let t = Task { () throws -> JSONRPCLineClient in
                let c = JSONRPCLineClient(transport: try self.transportFactory())
                _ = try await c.request("initialize", [
                    "clientInfo": ["name": "updraft", "title": "Updraft", "version": "0.1.0"],
                    "capabilities": .null,
                ])
                try c.notify("initialized")
                self.startPump(c)
                return c
            }
            connecting = t
            return t
        }
        do {
            let c = try await existing.value
            lock.withLock { client = c }
            return c
        } catch {
            lock.withLock { connecting = nil }
            throw error
        }
    }

    private func startPump(_ c: JSONRPCLineClient) {
        Task { [weak self] in
            for await msg in c.inbound { self?.handle(msg, client: c) }
            self?.connectionLost()
        }
    }

    private func connectionLost() {
        let conts: [AsyncThrowingStream<ExecEvent, Error>.Continuation] = lock.withLock {
            let all = tasks.values.map(\.cont)
            tasks.removeAll(); byThread.removeAll(); client = nil; connecting = nil
            return all
        }
        for c in conts { c.finish(throwing: ExecutorError("codex app-server 连接中断")) }
    }

    // MARK: Executor

    public func start(_ taskID: TaskID, _ spec: TaskSpec) -> AsyncThrowingStream<ExecEvent, Error> {
        AsyncThrowingStream { cont in
            // Register before any await so an early cancel (emergency stop) is never lost.
            self.lock.withLock { self.tasks[taskID] = TaskState(threadID: "", cont: cont) }
            let work = Task {
                do {
                    let c = try await self.connected()
                    if self.isCancelled(taskID) { return }
                    var params: [String: JSONValue] = [
                        "cwd": .string(self.config.cwd.path),
                        "approvalPolicy": .string(self.config.approvalPolicy),
                        "developerInstructions": .string(self.config.developerInstructions),
                    ]
                    if let m = self.config.model { params["model"] = .string(m) }
                    if let sb = self.config.sandbox { params["sandbox"] = .string(sb) }
                    if !self.config.extraConfig.isEmpty { params["config"] = .object(self.config.extraConfig) }
                    let r = try await c.request("thread/start", .object(params))
                    guard let threadID = r["thread"]?["id"]?.string else { throw ExecutorError("thread/start 没有返回 thread.id") }
                    let alive = self.lock.withLock { () -> Bool in
                        guard self.tasks[taskID] != nil, self.tasks[taskID]?.cancelled == false else { return false }
                        self.tasks[taskID]?.threadID = threadID
                        self.byThread[threadID] = taskID
                        return true
                    }
                    if !alive { return }
                    cont.yield(.started(sessionRef: threadID))
                    let t = try await c.request("turn/start", [
                        "threadId": .string(threadID),
                        "input": [Self.textInput(Self.prompt(for: spec))],
                    ])
                    if let turnID = t["turn"]?["id"]?.string {
                        self.lock.withLock { self.tasks[taskID]?.turnID = turnID }
                        // Cancelled while turn/start was in flight: stop the turn we just created.
                        if self.isCancelled(taskID) {
                            _ = try? await c.request("turn/interrupt", ["threadId": .string(threadID), "turnId": .string(turnID)])
                        }
                    }
                } catch {
                    self.lock.withLock { () -> Void in
                        if let st = self.tasks.removeValue(forKey: taskID), !st.threadID.isEmpty { self.byThread[st.threadID] = nil }
                    }
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in work.cancel() }
        }
    }

    public func steer(_ taskID: TaskID, _ message: String) async throws {
        let c = try await connected()
        guard let st = lock.withLock({ tasks[taskID] }) else { throw ExecutorError("未知任务 \(taskID)") }
        if let turnID = st.turnID {
            _ = try await c.request("turn/steer", [
                "threadId": .string(st.threadID), "input": [Self.textInput(message)], "expectedTurnId": .string(turnID),
            ])
        } else {
            let t = try await c.request("turn/start", ["threadId": .string(st.threadID), "input": [Self.textInput(message)]])
            if let turnID = t["turn"]?["id"]?.string { lock.withLock { tasks[taskID]?.turnID = turnID } }
        }
    }

    func isCancelled(_ taskID: TaskID) -> Bool { lock.withLock { tasks[taskID]?.cancelled ?? true } }

    public func cancel(_ taskID: TaskID) async {
        guard let st = lock.withLock({ () -> TaskState? in
            tasks[taskID]?.cancelled = true
            let st = tasks[taskID]; tasks[taskID]?.pending = []
            return st
        }) else { return }
        if let c = lock.withLock({ client }) {
            for p in st.pending { try? c.respond(to: p.id, result: Self.answer(method: p.method, approved: false)) }
        }
        if let turnID = st.turnID, !st.threadID.isEmpty, let c = lock.withLock({ client }) {
            _ = try? await c.request("turn/interrupt", ["threadId": .string(st.threadID), "turnId": .string(turnID)])
        }
        finish(taskID, nil)
    }

    public func resolveConfirmation(_ taskID: TaskID, approved: Bool) async throws {
        try await resolveConfirmation(taskID, decision: approved ? .once : .deny)
    }

    /// `.always` is honoured only for an elicitation whose own `_meta.persist` offered "always" — Codex then
    /// remembers that app approval itself. Anything else downgrades to once.
    public func resolveConfirmation(_ taskID: TaskID, decision: ConfirmDecision) async throws {
        guard let (p, c) = lock.withLock({ () -> ((id: JSONValue, method: String), JSONRPCLineClient)? in
            guard let c = client, let p = tasks[taskID]?.pending.first else { return nil }
            tasks[taskID]?.pending.removeFirst()
            return (p, c)
        }) else { throw ExecutorError("任务 \(taskID) 没有待确认的请求") }
        try c.respond(to: p.id, result: Self.answer(method: p.method, decision: decision))
        if decision == .deny { await cancel(taskID) }
    }

    // MARK: Inbound

    private func handle(_ msg: JSONRPCLineClient.Inbound, client c: JSONRPCLineClient) {
        switch msg {
        case .notification(let method, let params):
            guard let thread = params["threadId"]?.string,
                  let taskID = lock.withLock({ byThread[thread] }) else { return }
            handleNotification(taskID, method, params)
        case .request(let id, let method, let params):
            guard let thread = params["threadId"]?.string,
                  let taskID = lock.withLock({ byThread[thread] }) else {
                try? c.respond(to: id, error: JSONRPCError(code: -32601, message: "updraft: unsupported request \(method)"))
                return
            }
            guard let prompt = Self.confirmationPrompt(method, params) else {
                try? c.respond(to: id, error: JSONRPCError(code: -32601, message: "updraft: unsupported request \(method)"))
                return
            }
            let cont = lock.withLock { () -> AsyncThrowingStream<ExecEvent, Error>.Continuation? in
                tasks[taskID]?.pending.append((id, method))
                return tasks[taskID]?.cont
            }
            cont?.yield(.needsConfirmation(prompt: prompt, allowAlways: Self.offersAlways(method, params)))
        }
    }

    private func handleNotification(_ taskID: TaskID, _ method: String, _ p: JSONValue) {
        let cont = lock.withLock { tasks[taskID]?.cont }
        switch method {
        case "turn/started":
            if let turnID = p["turn"]?["id"]?.string { lock.withLock { tasks[taskID]?.turnID = turnID } }
        case "item/started":
            if let line = Self.describeStarted(p["item"]) { cont?.yield(.progress(line)) }
        case "item/completed":
            if p["item"]?["type"]?.string == "agentMessage", let text = p["item"]?["text"]?.string, !text.isEmpty {
                lock.withLock { tasks[taskID]?.lastMessage = text }
                cont?.yield(.progress(String(text.prefix(300))))
            }
        case "turn/completed":
            let status = p["turn"]?["status"]?.string ?? "completed"
            lock.withLock { tasks[taskID]?.turnID = nil }
            switch status {
            case "failed":
                let m = p["turn"]?["error"]?["message"]?.string ?? "Codex 执行失败"
                finish(taskID, ExecutorError(m))
            case "interrupted":
                // Interrupted by steer-less cancel → finish; otherwise keep the thread for follow-ups.
                if lock.withLock({ tasks[taskID]?.cancelled ?? true }) { finish(taskID, nil) }
            default:
                let summary = lock.withLock { tasks[taskID]?.lastMessage } ?? "已完成"
                cont?.yield(.done(summary: summary))
                finish(taskID, nil)
            }
        case "error":
            if p["willRetry"] == .bool(false) {
                finish(taskID, ExecutorError(p["error"]?["message"]?.string ?? "Codex 错误"))
            }
        default:
            break
        }
    }

    private func finish(_ taskID: TaskID, _ error: Error?) {
        guard let st = lock.withLock({ () -> TaskState? in
            guard let st = tasks.removeValue(forKey: taskID) else { return nil }
            if !st.threadID.isEmpty { byThread[st.threadID] = nil }
            return st
        }) else { return }
        if let error { st.cont.finish(throwing: error) } else { st.cont.finish() }
    }

    // MARK: Helpers

    static func textInput(_ text: String) -> JSONValue {
        ["type": "text", "text": .string(text), "text_elements": []]
    }

    static func prompt(for spec: TaskSpec) -> String {
        spec.context.isEmpty ? spec.goal : "\(spec.goal)\n\n【来自语音助手的上下文】\n\(spec.context)"
    }

    static func describeStarted(_ item: JSONValue?) -> String? {
        guard let item, let type = item["type"]?.string else { return nil }
        switch type {
        case "commandExecution": return "执行命令：\(item["command"]?.string ?? "")"
        case "mcpToolCall": return "调用工具：\(item["server"]?.string ?? "?").\(item["tool"]?.string ?? "?")"
        case "fileChange": return "修改文件"
        case "webSearch": return "联网搜索"
        default: return nil
        }
    }

    static func confirmationPrompt(_ method: String, _ p: JSONValue) -> String? {
        switch method {
        case "item/commandExecution/requestApproval", "execCommandApproval":
            let cmd = p["command"]?.string ?? p["command"]?.array?.compactMap(\.string).joined(separator: " ") ?? "（未知命令）"
            return "Codex 想执行命令：\(cmd)\(p["reason"]?.string.map { "（\($0)）" } ?? "")"
        case "item/fileChange/requestApproval", "applyPatchApproval":
            return "Codex 想修改文件\(p["reason"]?.string.map { "：\($0)" } ?? "")"
        case "mcpServer/elicitation/request":
            return "\(p["serverName"]?.string ?? "工具") 请求确认：\(p["message"]?.string ?? "")"
        default:
            return nil
        }
    }

    /// Codex per-app approvals ("Allow … to use Chrome?") carry `_meta.persist: ["always"]`.
    static func offersAlways(_ method: String, _ p: JSONValue) -> Bool {
        guard method == "mcpServer/elicitation/request" else { return false }
        if let list = p["_meta"]?["persist"]?.array { return list.contains { $0.string == "always" } }
        return p["_meta"]?["persist"]?.string == "always"
    }

    public static func answer(method: String, decision: ConfirmDecision) -> JSONValue {
        if decision == .always, method == "mcpServer/elicitation/request" {
            return ["action": "accept", "content": .null, "_meta": ["persist": "always"]]
        }
        return answer(method: method, approved: decision != .deny)
    }

    public static func answer(method: String, approved: Bool) -> JSONValue {
        switch method {
        case "mcpServer/elicitation/request":
            return ["action": .string(approved ? "accept" : "decline"), "content": .null, "_meta": .null]
        case "execCommandApproval", "applyPatchApproval":
            return ["decision": .string(approved ? "approved" : "denied")]
        default:
            return ["decision": .string(approved ? "accept" : "decline")]
        }
    }
}
