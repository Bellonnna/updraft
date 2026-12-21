import Foundation
import UpdraftCore

/// One agent CLI that speaks the Agent Client Protocol (ACP, agentclientprotocol.com): JSON-RPC 2.0 over stdio.
/// The launch arguments come from each tool's own docs and Orca's launch specs (reference only, no code copied).
public struct ACPAgent: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    /// Executable names, tried in order on the login-shell PATH.
    public let binaries: [String]
    /// Arguments that start the ACP server.
    public let args: [String]
    /// Whose account/model it uses, for the settings and onboarding copy.
    public let account: String
    /// Install hint shown when missing.
    public let install: String

    public init(id: String, name: String, binaries: [String], args: [String], account: String, install: String) {
        self.id = id; self.name = name; self.binaries = binaries; self.args = args; self.account = account; self.install = install
    }
}

public enum ACPCatalog {
    public static let all: [ACPAgent] = [
        .init(id: "dsh", name: "DeepSeek Harness", binaries: ["dsh"], args: ["--profile", "acp"],
              account: "DeepSeek API Key（在 dsh web 里配置）", install: "npm i -g @deepseek-ai/dsh"),
        .init(id: "gemini", name: "Gemini CLI", binaries: ["gemini"], args: ["--acp"],
              account: "Google 账号或 Gemini API Key", install: "npm i -g @google/gemini-cli"),
        .init(id: "opencode", name: "OpenCode", binaries: ["opencode"], args: ["acp"],
              account: "OpenCode 里配置的任意模型", install: "curl -fsSL https://opencode.ai/install | bash"),
        .init(id: "qwen", name: "Qwen Code", binaries: ["qwen"], args: ["--acp"],
              account: "通义账号或 DashScope Key", install: "npm i -g @qwen-code/qwen-code"),
        .init(id: "cursor", name: "Cursor Agent", binaries: ["cursor-agent"], args: ["acp"],
              account: "Cursor 订阅", install: "curl https://cursor.com/install -fsS | bash"),
        .init(id: "kimi", name: "Kimi CLI", binaries: ["kimi"], args: ["acp"],
              account: "Moonshot 账号", install: "uv tool install kimi-cli"),
        .init(id: "copilot", name: "GitHub Copilot CLI", binaries: ["copilot"], args: ["--acp"],
              account: "GitHub Copilot 订阅", install: "npm i -g @github/copilot"),
        .init(id: "droid", name: "Factory Droid", binaries: ["droid"], args: ["exec", "--output-format", "acp"],
              account: "Factory 账号", install: "curl -fsSL https://app.factory.ai/cli | sh"),
        .init(id: "goose", name: "Goose", binaries: ["goose"], args: ["acp"],
              account: "Goose 里配置的模型", install: "brew install block-goose-cli"),
        .init(id: "cline", name: "Cline", binaries: ["cline"], args: ["--acp"],
              account: "Cline 里配置的模型", install: "npm i -g cline"),
        .init(id: "grok", name: "Grok CLI", binaries: ["grok"], args: ["agent", "stdio"],
              account: "xAI 账号", install: "见 x.ai 文档"),
        .init(id: "kiro", name: "Kiro CLI", binaries: ["kiro-cli"], args: ["acp"],
              account: "Kiro 账号", install: "见 kiro.dev 文档"),
        .init(id: "codebuddy", name: "CodeBuddy", binaries: ["codebuddy", "cbc"], args: ["--acp"],
              account: "腾讯云 CodeBuddy 账号", install: "npm i -g @tencent-ai/codebuddy-code"),
        .init(id: "qoder", name: "Qoder CLI", binaries: ["qoderclicn", "qodercli"], args: ["--acp"],
              account: "Qoder 账号", install: "见 qoder.com 文档"),
        .init(id: "auggie", name: "Augment (Auggie)", binaries: ["auggie"], args: ["--acp"],
              account: "Augment 账号", install: "npm i -g @augmentcode/auggie"),
        .init(id: "kilo", name: "Kilo Code", binaries: ["kilo"], args: ["acp"],
              account: "Kilo 里配置的模型", install: "npm i -g @kilocode/cli"),
        .init(id: "devin", name: "Devin CLI", binaries: ["devin"], args: ["acp"],
              account: "Devin 账号", install: "见 devin.ai 文档"),
        .init(id: "hermes", name: "Hermes", binaries: ["hermes"], args: ["acp"],
              account: "Hermes 里配置的模型", install: "见 Hermes 文档"),
        .init(id: "antigravity", name: "Antigravity", binaries: ["agy"], args: ["acp"],
              account: "Google 账号", install: "随 Antigravity 安装"),
        .init(id: "mimo", name: "MiMo Code", binaries: ["mimo"], args: ["acp"],
              account: "小米 MiMo 账号", install: "见 MiMo 文档"),
    ]

    /// Claude Code through the official ACP adapter. Preferred over the stream-json executor when installed:
    /// headless `claude -p` can't ask before stepping outside what the user already allowed, while the adapter
    /// turns those prompts into `session/request_permission`, which reach the user's approval card.
    public static let claudeCode = ACPAgent(
        id: "claude-code", name: "Claude Code", binaries: ["claude-agent-acp"], args: [],
        account: "Claude 订阅或 Anthropic API Key", install: "npm i -g @agentclientprotocol/claude-agent-acp")

    /// A user-supplied ACP command line ("npx some-acp-adapter --flag"), for agents not in the list.
    public static func custom(commandLine: String) -> ACPAgent? {
        let parts = commandLine.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let bin = parts.first else { return nil }
        return .init(id: "acp-custom", name: "自定义 ACP 命令", binaries: [bin], args: Array(parts.dropFirst()),
                     account: "由该命令自己的配置决定", install: commandLine)
    }
}

/// Runs a background task on any ACP agent: initialize → session/new → session/prompt, streaming `session/update`.
///
/// Permissions: every `session/request_permission` becomes a `.needsConfirmation`, answered only by the user through
/// the local approval card (`allow_once` / `reject_once`; never `allow_always`, never auto-approved). We do not add a
/// sandbox of our own: the agent keeps whatever access the user already gave it in its own settings.
/// Steering: ACP has no mid-turn message, so a steer is queued and sent as the next prompt in the same session.
public final class ACPExecutor: Executor, @unchecked Sendable {
    public struct MCPServer: Sendable {
        public var name: String, command: String, args: [String]
        public init(name: String, command: String, args: [String] = []) { self.name = name; self.command = command; self.args = args }
    }

    public struct Config: Sendable {
        public var cwd: URL
        /// Extra MCP servers for the session (e.g. Updraft's computer-use MCP so the agent can operate apps).
        public var mcpServers: [MCPServer]
        public var instructions: String
        public var promptTimeout: TimeInterval
        public init(cwd: URL, mcpServers: [MCPServer] = [], instructions: String = CodexAppServerExecutor.defaultInstructions,
                    promptTimeout: TimeInterval = 6 * 3600) {
            self.cwd = cwd; self.mcpServers = mcpServers; self.instructions = instructions; self.promptTimeout = promptTimeout
        }
    }

    public static let protocolVersion = 1

    public let agent: ACPAgent
    public var id: String { agent.id }
    public let capabilities: ExecutorCaps
    private let config: Config
    private let transportFactory: @Sendable (String) throws -> LineTransport

    private struct TaskState {
        var client: JSONRPCLineClient?
        var sessionID: String?
        /// Current assistant message (text since the last tool call): becomes the summary.
        var message = ""
        var steers: [String] = []
        var pending: [(id: JSONValue, options: [JSONValue])] = []
        var cancelled = false
        var cont: AsyncThrowingStream<ExecEvent, Error>.Continuation
    }

    private let lock = NSLock()
    private var tasks: [TaskID: TaskState] = [:]

    public init(agent: ACPAgent, config: Config, transportFactory: (@Sendable (String) throws -> LineTransport)? = nil) {
        self.agent = agent
        self.config = config
        self.capabilities = config.mcpServers.isEmpty ? [.shell, .code, .web] : [.gui, .shell, .code, .web]
        if let transportFactory {
            self.transportFactory = transportFactory
        } else {
            let a = agent, cwd = config.cwd
            self.transportFactory = { path in
                try ProcessLineTransport(executable: URL(fileURLWithPath: path), arguments: a.args, cwd: cwd,
                                         environment: AgentEnvironment.environment())
            }
        }
    }

    public var executablePath: String? { AgentEnvironment.which(agent.binaries) }

    public func isAvailable() async -> Bool { executablePath != nil }

    // MARK: Executor

    public func start(_ taskID: TaskID, _ spec: TaskSpec) -> AsyncThrowingStream<ExecEvent, Error> {
        AsyncThrowingStream { cont in
            lock.withLock { tasks[taskID] = TaskState(cont: cont) }
            let work = Task { await self.run(taskID, spec) }
            cont.onTermination = { _ in work.cancel() }
        }
    }

    // MARK: Prewarm

    /// A process that has already done initialize + session/new, kept for the next task (≈1–4 s saved).
    private struct Spare { let client: JSONRPCLineClient; let sessionID: String; let at: Date }
    private var spare: Spare?
    private var warming: Task<Void, Never>?
    static let spareTTL: TimeInterval = 90

    public func prewarm() async {
        guard let path = executablePath else { return }
        let t: Task<Void, Never>? = lock.withLock {
            guard spare == nil, warming == nil else { return nil }
            let t = Task { [weak self] in
                guard let self else { return }
                if let (client, sid) = try? await self.handshake(path) {
                    let at = Date()
                    self.lock.withLock { self.spare = Spare(client: client, sessionID: sid, at: at) }
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(Self.spareTTL))
                        self?.dropSpare(createdAt: at)
                    }
                }
                self.lock.withLock { self.warming = nil }
            }
            warming = t
            return t
        }
        await t?.value
    }

    private func dropSpare(createdAt: Date) {
        let stale: JSONRPCLineClient? = lock.withLock {
            guard let s = spare, s.at == createdAt else { return nil }
            spare = nil
            return s.client
        }
        stale?.close()
    }

    /// A fresh, still-running spare, or nil. A stale or dead one is closed here (its TTL task will find nothing).
    private func takeSpare() -> (JSONRPCLineClient, String)? {
        let s: Spare? = lock.withLock { let s = spare; spare = nil; return s }
        guard let s else { return nil }
        guard Date().timeIntervalSince(s.at) < Self.spareTTL, !s.client.isClosed else { s.client.close(); return nil }
        return (s.client, s.sessionID)
    }

    /// Spawn the agent, check the protocol version and open a session in `config.cwd`.
    private func handshake(_ path: String) async throws -> (JSONRPCLineClient, String) {
        let client = JSONRPCLineClient(transport: try transportFactory(path), jsonrpcHeader: true)
        do {
            let initResult = try await client.request("initialize", [
                "protocolVersion": .number(Double(Self.protocolVersion)),
                "clientCapabilities": ["fs": ["readTextFile": false, "writeTextFile": false], "terminal": false],
                "clientInfo": ["name": "updraft", "title": "Updraft", "version": "0.1.0"],
            ], timeout: 60)
            if case .number(let v)? = initResult["protocolVersion"], Int(v) != Self.protocolVersion {
                throw ExecutorError("\(agent.name) 的 ACP 版本是 \(Int(v))，Updraft 只支持 \(Self.protocolVersion)")
            }
            let session: JSONValue
            do {
                session = try await client.request("session/new", [
                    "cwd": .string(config.cwd.path),
                    "mcpServers": .array(config.mcpServers.map {
                        ["name": .string($0.name), "command": .string($0.command),
                         "args": .array($0.args.map { .string($0) }), "env": .array([])]
                    }),
                ], timeout: 60)
            } catch let e as JSONRPCError where e.code == -32000 || e.message.lowercased().contains("auth") {
                throw ExecutorError("\(agent.name) 还没登录：先在终端里运行一次 \(agent.binaries[0]) 完成登录（\(agent.account)）")
            }
            guard let sessionID = session["sessionId"]?.string else { throw ExecutorError("\(agent.name) 没有返回 sessionId") }
            return (client, sessionID)
        } catch {
            client.close()
            throw error
        }
    }

    private func run(_ taskID: TaskID, _ spec: TaskSpec) async {
        do {
            guard let path = executablePath else { throw ExecutorError("找不到 \(agent.name)（\(agent.binaries.joined(separator: " / "))）。安装：\(agent.install)") }
            // A warm spare (already initialized, session open) if one is fresh, else the full handshake now.
            let warm = takeSpare()
            let (client, sessionID) = if let warm { warm } else { try await handshake(path) }
            guard update(taskID, { $0.client = client }) else { client.close(); return }
            Task { [weak self] in
                for await msg in client.inbound { self?.handle(msg, taskID: taskID, client: client) }
                self?.finish(taskID, error: ExecutorError("\(self?.agent.name ?? "agent") 进程退出了"))
            }
            guard update(taskID, { $0.sessionID = sessionID }) else { return }
            emit(taskID, .started(sessionRef: sessionID))

            var text = config.instructions + "\n\n任务：" + spec.goal
            if !spec.context.isEmpty { text += "\n\n背景：" + spec.context }
            while true {
                let r = try await client.request("session/prompt", [
                    "sessionId": .string(sessionID),
                    "prompt": .array([["type": "text", "text": .string(text)]]),
                ], timeout: config.promptTimeout)
                let stop = r["stopReason"]?.string ?? "end_turn"
                if stop == "cancelled" || isCancelled(taskID) { finish(taskID, error: nil); return }
                if stop == "refusal" { throw ExecutorError("\(agent.name) 拒绝了这个任务") }
                // Steers that arrived during the turn go in as the next prompt.
                guard let next = take(taskID, { $0.steers.isEmpty ? nil : $0.steers.removeFirst() }) else { break }
                text = next
                _ = update(taskID) { $0.message = "" }
            }
            let summary = take(taskID) { $0.message.trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
            emit(taskID, .done(summary: summary.isEmpty ? "\(agent.name) 完成了任务" : summary))
            finish(taskID, error: nil)
        } catch {
            finish(taskID, error: isCancelled(taskID) ? nil : error)
        }
    }

    public func steer(_ taskID: TaskID, _ message: String) async throws {
        guard update(taskID, { $0.steers.append(message) }) else { throw ExecutorError("任务不在运行") }
    }

    public func cancel(_ taskID: TaskID) async {
        let state: TaskState? = lock.withLock {
            tasks[taskID]?.cancelled = true
            return tasks[taskID]
        }
        guard let state, let client = state.client else { finish(taskID, error: nil); return }
        for p in state.pending { try? client.respond(to: p.id, result: ["outcome": ["outcome": "cancelled"]]) }
        _ = update(taskID) { $0.pending.removeAll() }
        if let sid = state.sessionID { try? client.notify("session/cancel", ["sessionId": .string(sid)]) }
        // Give the agent a moment to stop cleanly, then end the process.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.finish(taskID, error: nil)
        }
    }

    /// Answers the oldest permission request with the user's decision, using the agent's own one-time options.
    public func resolveConfirmation(_ taskID: TaskID, approved: Bool) async throws {
        guard let (client, request) = take(taskID, { s -> (JSONRPCLineClient, (id: JSONValue, options: [JSONValue]))? in
            guard let c = s.client, !s.pending.isEmpty else { return nil }
            return (c, s.pending.removeFirst())
        }) else { throw ExecutorError("没有待确认的操作") }
        try client.respond(to: request.id, result: Self.permissionOutcome(options: request.options, approved: approved))
    }

    /// `allow_once` / `reject_once` only; falls back to the other one-shot kind, else "cancelled".
    static func permissionOutcome(options: [JSONValue], approved: Bool) -> JSONValue {
        let wanted = approved ? ["allow_once"] : ["reject_once", "reject_always"]
        for kind in wanted {
            if let o = options.first(where: { $0["kind"]?.string == kind }), let id = o["optionId"]?.string {
                return ["outcome": ["outcome": "selected", "optionId": .string(id)]]
            }
        }
        return ["outcome": ["outcome": "cancelled"]]
    }

    // MARK: Inbound

    private func handle(_ msg: JSONRPCLineClient.Inbound, taskID: TaskID, client: JSONRPCLineClient) {
        switch msg {
        case .notification(let method, let params) where method == "session/update":
            guard let u = params["update"], let kind = u["sessionUpdate"]?.string else { return }
            switch kind {
            case "agent_message_chunk":
                if let t = u["content"]?["text"]?.string { _ = update(taskID) { $0.message += t } }
            case "tool_call":
                // Text before a tool call was a running commentary; the summary is what comes after the last one.
                _ = update(taskID) { $0.message = "" }
                if let title = u["title"]?.string, !title.isEmpty { emit(taskID, .progress(title)) }
            case "tool_call_update":
                if u["status"]?.string == "failed" { emit(taskID, .progress("失败：\(u["title"]?.string ?? "一步操作")")) }
            case "plan":
                let steps = u["entries"]?.array?.compactMap { $0["content"]?.string } ?? []
                if !steps.isEmpty { emit(taskID, .progress("计划：" + steps.prefix(5).joined(separator: "；"))) }
            default:
                break
            }
        case .request(let id, let method, let params) where method == "session/request_permission":
            if isCancelled(taskID) {
                try? client.respond(to: id, result: ["outcome": ["outcome": "cancelled"]]); return
            }
            let options = params["options"]?.array ?? []
            _ = update(taskID) { $0.pending.append((id: id, options: options)) }
            let call = params["toolCall"]
            let title = call?["title"]?.string ?? call?["kind"]?.string ?? "执行一步操作"
            emit(taskID, .needsConfirmation(prompt: "\(agent.name) 想要：\(title)"))
        case .request(let id, let method, _):
            // We declared no fs/terminal capabilities; anything else is unsupported.
            try? client.respond(to: id, error: JSONRPCError(code: -32601, message: "Updraft 不支持 \(method)"))
        case .notification:
            break
        }
    }

    // MARK: State helpers

    @discardableResult
    private func update(_ taskID: TaskID, _ change: (inout TaskState) -> Void) -> Bool {
        lock.withLock {
            guard var s = tasks[taskID] else { return false }
            change(&s); tasks[taskID] = s
            return true
        }
    }

    private func take<T>(_ taskID: TaskID, _ read: (inout TaskState) -> T?) -> T? {
        lock.withLock {
            guard var s = tasks[taskID] else { return nil }
            let v = read(&s); tasks[taskID] = s
            return v
        }
    }

    private func isCancelled(_ taskID: TaskID) -> Bool { lock.withLock { tasks[taskID]?.cancelled ?? true } }

    private func emit(_ taskID: TaskID, _ e: ExecEvent) {
        let c = lock.withLock { tasks[taskID]?.cont }
        c?.yield(e)
    }

    private func finish(_ taskID: TaskID, error: Error?) {
        guard let s = lock.withLock({ tasks.removeValue(forKey: taskID) }) else { return }
        s.client?.close()
        if let error { s.cont.finish(throwing: error) } else { s.cont.finish() }
    }
}
