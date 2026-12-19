import Executors
import Foundation
import UpdraftCore

/// One local app-server process and one Codex thread per realtime session.
/// Authentication comes from the CLI's existing login.
/// VERIFIED 2026-12-20 (rt-smoke): a ChatGPT-subscription login is rejected with
/// "realtime conversation requires API key auth"; this needs `codex login --api-key`.
/// Its value over OpenAIRealtimeProvider is built-in delegation to the backing Codex thread.
public final class CodexRealtimeProvider: RealtimeProvider, @unchecked Sendable {
    public struct Config: Sendable {
        public var codexPath: String?
        public var cwd: URL
        /// Overrides only the realtime model, not the backing Codex thread's model.
        public var model: String?
        /// Passed through to thread/start.config, e.g. ["mcp_servers": ...].
        public var extraConfig: [String: JSONValue]

        public init(codexPath: String? = nil, cwd: URL = FileManager.default.homeDirectoryForCurrentUser,
                    model: String? = nil, extraConfig: [String: JSONValue] = [:]) {
            self.codexPath = codexPath
            self.cwd = cwd
            self.model = model
            self.extraConfig = extraConfig
        }
    }

    public let id = "codex-realtime"
    public let acceptsFasterThanRealtimeAudio = true

    private struct Outputs {
        let realtime = AsyncStream<RealtimeEvent>.makeStream()
        let thread = AsyncStream<JSONValue>.makeStream(bufferingPolicy: .bufferingNewest(256))
    }

    // All mutable session state belongs to lock. Client identity fences late events after reconnect.
    private let lock = NSLock()
    private let config: Config
    private let transportFactory: @Sendable () throws -> any LineTransport
    private var client: JSONRPCLineClient?
    private var threadID: String?
    private var ready = false
    private var closing = false
    private var outputs = Outputs()
    private var ended = false
    private var audioSink: AsyncStream<Data>.Continuation?
    private var sender: Task<Void, Never>?

    public var events: AsyncStream<RealtimeEvent> { lock.withLock { outputs.realtime.stream } }
    /// Non-media notifications retain the original method and params for TaskHub.
    public var threadEvents: AsyncStream<JSONValue> { lock.withLock { outputs.thread.stream } }

    public init(config: Config = Config(), transportFactory: (@Sendable () throws -> any LineTransport)? = nil) {
        self.config = config
        self.transportFactory = transportFactory ?? {
            guard let path = config.codexPath ?? CodexAppServerExecutor.resolvePath() else {
                throw ExecutorError("找不到 codex 可执行文件")
            }
            return try ProcessLineTransport(executable: URL(fileURLWithPath: path),
                                            arguments: ["app-server"], cwd: config.cwd)
        }
    }

    public func connect(_ session: RealtimeSessionConfig) async throws {
        let rpc = try lock.withLock {
            guard client == nil else { throw ExecutorError("Codex 实时会话已在连接或运行") }
            let rpc = JSONRPCLineClient(transport: SerializedLines(try transportFactory()))
            if ended { outputs = Outputs(); ended = false }
            client = rpc
            return rpc
        }
        // Start before thread creation so even startup approvals receive a denial.
        Task { [weak self] in
            for await message in rpc.inbound {
                switch message {
                case .request(let id, let method, _):
                    // No trusted user approval UI is attached to this connection.
                    let rejection: JSONValue = method == "item/permissions/requestApproval"
                        ? ["permissions": [:], "scope": "turn"]
                        : CodexAppServerExecutor.answer(method: method, approved: false)
                    do { try rpc.respond(to: id, result: rejection) }
                    catch { self?.finish(rpc, reason: String(describing: error)); return }
                case .notification(let method, let params):
                    self?.receive(method, params, from: rpc)
                }
            }
            self?.finish(rpc, reason: "codex app-server 连接中断")
        }
        do {
            _ = try await rpc.request("initialize", [
                "clientInfo": ["name": "updraft", "title": "Updraft", "version": "0.1.0"],
                "capabilities": ["experimentalApi": true]
            ])
            try Task.checkCancellation()
            try rpc.notify("initialized")
            var params: [String: JSONValue] = [
                "cwd": .string(config.cwd.path), "sandbox": "read-only", "approvalPolicy": "on-request"
            ]
            if !config.extraConfig.isEmpty { params["config"] = .object(config.extraConfig) }
            let result = try await rpc.request("thread/start", .object(params))
            guard let thread = result["thread"]?["id"]?.string else { throw ExecutorError("缺少 thread.id") }
            try lock.withLock {
                guard client === rpc, !closing else { throw CancellationError() }
                threadID = thread
            }
            // session.tools is deliberately ignored: Codex discovers tools via MCP.
            var start: [String: JSONValue] = ["threadId": .string(thread), "outputModality": "audio"]
            if !session.instructions.isEmpty { start["prompt"] = .string(session.instructions) }
            if let model = config.model { start["model"] = .string(model) }
            _ = try await rpc.request("thread/realtime/start", .object(start))
            try Task.checkCancellation()
            try lock.withLock {
                guard client === rpc, !closing else { throw CancellationError() }
                let (chunks, sink) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingOldest(250))
                audioSink = sink
                sender = Task { [weak self] in
                    for await pcm in chunks {
                        guard !Task.isCancelled else { return }
                        do {
                            _ = try await rpc.request("thread/realtime/appendAudio", [
                                "threadId": .string(thread),
                                "audio": ["data": .string(pcm.base64EncodedString()), "numChannels": 1, "sampleRate": 16000]
                            ])
                        } catch {
                            if !Task.isCancelled {
                                self?.report(error, from: rpc)
                                self?.finish(rpc, reason: "Codex 音频发送失败")
                            }
                            return
                        }
                    }
                }
                ready = true
                outputs.realtime.continuation.yield(.connected)
            }
        } catch {
            finish(rpc, reason: String(describing: error))
            throw error
        }
    }

    public func sendAudio(_ pcm16k: Data) {
        guard !pcm16k.isEmpty else { return }
        lock.withLock {
            guard ready, !closing, let audioSink else { return }
            if case .dropped = audioSink.yield(pcm16k) {
                outputs.realtime.continuation.yield(.error("Codex 实时音频积压，已丢弃新块"))
            }
        }
    }

    // This protocol has no client video input, tool result, or response-cancel RPC.
    public func sendFrame(_ frame: EncodedFrame) {}
    public func sendToolResult(callID: String, outputJSON: String) async {}
    public func interrupt() {
        // Only stop local playback. The server can still send further audio.
        _ = lock.withLock { outputs.realtime.continuation.yield(.stopPlayback) }
    }

    public func injectContext(_ pack: ContextPack) async {
        let text = [pack.preRollTranscript, pack.timelineSummary()].compactMap { $0 }
            .filter { !$0.isEmpty }.joined(separator: "\n")
        if !text.isEmpty { await appendDeveloperText("唤醒前的上下文（仅作参考）：\n" + text) }
    }

    public func injectNotice(_ text: String, priority: NoticePriority) async {
        await appendDeveloperText(text)
    }

    private func appendDeveloperText(_ text: String) async {
        guard let (rpc, thread) = lock.withLock({ () -> (JSONRPCLineClient, String)? in
            guard ready, !closing, let client, let threadID else { return nil }
            return (client, threadID)
        }) else { return }
        do {
            _ = try await rpc.request("thread/realtime/appendText", [
                "threadId": .string(thread), "role": "developer", "text": .string(text)
            ])
        } catch { report(error, from: rpc) }
    }

    private func report(_ error: Error, from rpc: JSONRPCLineClient) {
        lock.withLock {
            guard client === rpc, !closing else { return }
            outputs.realtime.continuation.yield(.error(String(describing: error)))
        }
    }

    private func receive(_ method: String, _ p: JSONValue, from rpc: JSONRPCLineClient) {
        guard let thread = p["threadId"]?.string else { return }
        if method == "thread/realtime/closed" {
            if lock.withLock({ threadID == thread }) { finish(rpc, reason: p["reason"]?.string) }
            return
        }
        lock.withLock {
            guard client === rpc, threadID == thread, !closing else { return }
            let out = outputs.realtime.continuation
            switch method {
            case "thread/realtime/started":
                break // connect emits .connected once, even if the notification races the response.
            case "thread/realtime/outputAudio/delta":
                guard let audio = p["audio"], let base64 = audio["data"]?.string,
                      let pcm = Data(base64Encoded: base64),
                      case .number(let rate) = audio["sampleRate"], let hz = Int(exactly: rate), hz > 0
                else { out.yield(.error("Codex 音频格式无效")); return }
                out.yield(.audioOut(pcm, sampleRate: hz))
            case "thread/realtime/transcript/delta", "thread/realtime/transcript/done":
                let final = method.hasSuffix("/done")
                guard let text = p[final ? "text" : "delta"]?.string else { return }
                switch p["role"]?.string {
                case "user": out.yield(.userTranscript(text: text, final: final))
                case "assistant": out.yield(.assistantTranscript(text: text, final: final))
                default: break
                }
            case "thread/realtime/error":
                out.yield(.error(p["message"]?.string ?? "Codex 实时会话出错"))
            default:
                outputs.thread.continuation.yield(["method": .string(method), "params": p])
            }
        }
    }

    public func close() async {
        guard let (rpc, thread) = lock.withLock({ () -> (JSONRPCLineClient, String?)? in
            guard let client, !closing else { return nil }
            closing = true
            sender?.cancel()
            audioSink?.finish()
            return (client, threadID)
        }) else { return }
        if let thread {
            _ = try? await rpc.request("thread/realtime/stop", ["threadId": .string(thread)], timeout: 2)
        }
        finish(rpc, reason: nil)
    }

    private func finish(_ rpc: JSONRPCLineClient, reason: String?) {
        let previous: Outputs? = lock.withLock {
            guard client === rpc else { return nil }
            client = nil
            threadID = nil
            ready = false
            closing = false
            ended = true
            sender?.cancel()
            sender = nil
            audioSink?.finish()
            audioSink = nil
            return outputs
        }
        guard let previous else { return }
        rpc.close()
        previous.realtime.continuation.yield(.disconnected(reason: reason))
        previous.realtime.continuation.finish()
        previous.thread.continuation.finish()
    }

    deinit {
        sender?.cancel()
        audioSink?.finish()
        client?.close()
        outputs.realtime.continuation.finish()
        outputs.thread.continuation.finish()
    }
}

/// Audio, injected text and server-request replies can write from different tasks.
private final class SerializedLines: LineTransport {
    let base: any LineTransport
    private let lock = NSLock()
    init(_ base: any LineTransport) { self.base = base }
    var incoming: AsyncStream<String> { base.incoming }
    func send(_ line: String) throws { try lock.withLock { try base.send(line) } }
    func close() { base.close() }
}
