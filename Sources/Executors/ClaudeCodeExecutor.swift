import Foundation
import UpdraftCore

/// Drives Claude Code headlessly: `claude -p --input-format stream-json --output-format stream-json`.
/// Uses the user's own Claude login (Pro/Max plan or API key). Steering = another user message on stdin.
/// GUI work is possible when the user's Claude Code config has a computer-use MCP (e.g. `updraft-cua-mcp`).
public final class ClaudeCodeExecutor: Executor, @unchecked Sendable {
    public struct Config: Sendable {
        public var claudePath: String?
        public var cwd: URL
        public var model: String?
        /// default | acceptEdits | plan | bypassPermissions — never default to bypass.
        public var permissionMode: String
        public var allowedTools: [String]
        public var appendSystemPrompt: String
        public init(claudePath: String? = nil, cwd: URL = FileManager.default.homeDirectoryForCurrentUser,
                    model: String? = nil, permissionMode: String = "acceptEdits", allowedTools: [String] = [],
                    appendSystemPrompt: String = CodexAppServerExecutor.defaultInstructions) {
            self.claudePath = claudePath; self.cwd = cwd; self.model = model
            self.permissionMode = permissionMode; self.allowedTools = allowedTools; self.appendSystemPrompt = appendSystemPrompt
        }
    }

    public static let candidatePaths = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude",
                                        "\(NSHomeDirectory())/.claude/local/claude", "\(NSHomeDirectory())/.local/bin/claude"]

    public let id: String
    public let capabilities: ExecutorCaps = [.shell, .code, .web]
    private let config: Config
    private let transportFactory: @Sendable ([String]) throws -> LineTransport
    private let lock = NSLock()
    private var running: [TaskID: LineTransport] = [:]

    public init(id: String = "claude-code", config: Config = Config(),
                transportFactory: (@Sendable ([String]) throws -> LineTransport)? = nil) {
        self.id = id; self.config = config
        if let transportFactory { self.transportFactory = transportFactory }
        else {
            let cfg = config
            self.transportFactory = { args in
                guard let path = cfg.claudePath ?? ClaudeCodeExecutor.resolvePath() else { throw ExecutorError("找不到 claude 可执行文件") }
                return try ProcessLineTransport(executable: URL(fileURLWithPath: path), arguments: args, cwd: cfg.cwd)
            }
        }
    }

    public static func resolvePath() -> String? {
        if let p = candidatePaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) { return p }
        // nvm installs: search PATH from a login-ish environment
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            let p = "\(dir)/claude"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    public func isAvailable() async -> Bool { (config.claudePath ?? Self.resolvePath()) != nil }

    func arguments() -> [String] {
        var a = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                 "--permission-mode", config.permissionMode, "--append-system-prompt", config.appendSystemPrompt]
        if let m = config.model { a += ["--model", m] }
        if !config.allowedTools.isEmpty { a += ["--allowedTools", config.allowedTools.joined(separator: ",")] }
        return a
    }

    static func userLine(_ text: String) -> String {
        JSONValue.object(["type": "user", "message": ["role": "user", "content": .string(text)]]).encodedLine()
    }

    public func start(_ taskID: TaskID, _ spec: TaskSpec) -> AsyncThrowingStream<ExecEvent, Error> {
        AsyncThrowingStream { cont in
            let work = Task {
                do {
                    let t = try self.transportFactory(self.arguments())
                    self.lock.withLock { self.running[taskID] = t }
                    defer { self.lock.withLock { _ = self.running.removeValue(forKey: taskID) } }
                    try t.send(Self.userLine(CodexAppServerExecutor.prompt(for: spec)))
                    var finished = false
                    for await line in t.incoming {
                        guard let ev = JSONValue.parse(line) else { continue }
                        switch ev["type"]?.string {
                        case "system":
                            if ev["subtype"]?.string == "init" { cont.yield(.started(sessionRef: ev["session_id"]?.string)) }
                        case "assistant":
                            for block in ev["message"]?["content"]?.array ?? [] {
                                switch block["type"]?.string {
                                case "text":
                                    if let s = block["text"]?.string, !s.isEmpty { cont.yield(.progress(String(s.prefix(300)))) }
                                case "tool_use":
                                    cont.yield(.progress("调用工具：\(block["name"]?.string ?? "?")"))
                                default: break
                                }
                            }
                        case "result":
                            finished = true
                            if ev["is_error"] == .bool(true) || (ev["subtype"]?.string ?? "success") != "success" {
                                cont.finish(throwing: ExecutorError(ev["result"]?.string ?? ev["subtype"]?.string ?? "Claude Code 执行失败"))
                            } else {
                                cont.yield(.done(summary: ev["result"]?.string ?? "已完成"))
                                cont.finish()
                            }
                            t.close()
                        default: break
                        }
                        if finished { break }
                    }
                    if !finished { cont.finish() }
                } catch {
                    cont.finish(throwing: error)
                }
            }
            cont.onTermination = { _ in work.cancel() }
        }
    }

    public func steer(_ taskID: TaskID, _ message: String) async throws {
        guard let t = lock.withLock({ running[taskID] }) else { throw ExecutorError("任务 \(taskID) 不在运行") }
        try t.send(Self.userLine(message))
    }

    public func cancel(_ taskID: TaskID) async {
        lock.withLock { running.removeValue(forKey: taskID) }?.close()
    }
}
