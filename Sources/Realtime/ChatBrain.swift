import Executors
import Foundation
import UpdraftCore

/// One streamed event from a text model turn.
public enum BrainEvent: Sendable, Equatable {
    case textDelta(String)
    case toolCall(callID: String, name: String, argumentsJSON: String)
    case turnDone
    case error(String)
}

/// A text model with tool calling, used by `CascadeProvider` (local speech in, local speech out).
/// A turn keeps running across tool calls: after `submitToolResult` the model continues on its own,
/// and the stream ends with `.turnDone` (or `.error`).
public protocol ChatBrain: AnyObject, Sendable {
    var id: String { get }
    func start(instructions: String, tools: [ToolSpec]) async throws
    func send(text: String, imageJPEG: Data?) async throws -> AsyncStream<BrainEvent>
    func submitToolResult(callID: String, outputJSON: String) async
    func cancelTurn() async
    func close() async
}

/// Spoken-style rules shared by all brains; appended to the session instructions.
enum VoiceStyle {
    static let rules = """
    你在实时语音对话里，回答会被直接朗读出来：句子要短、口语化，一般一到三句话；\
    不要用 Markdown、列表、表格、代码块或表情符号；需要长内容或操作电脑时用工具。\
    要调用工具时，先说一句很短的话（比如“好，我看一下”），再调用工具，这样用户不用干等。
    如果用户这句话明显不是对你说的（在和别人聊天、打电话、念稿、自言自语），或者只是没意义的噪声、半句话，\
    就只输出 \(silenceToken)，别的什么都不说，也不调用工具。拿不准时正常回答。
    """
    /// A reply that starts with this is swallowed: nothing is spoken or shown.
    static let silenceToken = "<静默>"
}

// MARK: - OpenAI-compatible Chat Completions

/// Any OpenAI-compatible `/chat/completions` endpoint with streaming and tools
/// (OpenAI, DeepSeek, OpenRouter, a local Ollama/LM Studio server, …).
public final class OpenAICompatBrain: ChatBrain, @unchecked Sendable {
    public struct Config: Sendable {
        public var baseURL: URL
        public var apiKey: String?
        public var model: String
        public var supportsImages: Bool
        public init(baseURL: URL, apiKey: String?, model: String, supportsImages: Bool = false) {
            self.baseURL = baseURL; self.apiKey = apiKey; self.model = model; self.supportsImages = supportsImages
        }
    }

    public var id: String { "openai-compat:\(config.model)" }
    private let config: Config
    private let session: URLSession
    private let lock = NSLock()
    private var messages: [[String: Any]] = []
    private var tools: [[String: Any]] = []
    private var turn: Task<Void, Never>?
    private var waiting: [String: CheckedContinuation<String, Never>] = [:]
    private var early: [String: String] = [:]

    public init(config: Config, session: URLSession = .shared) {
        self.config = config
        self.session = session
    }

    public func start(instructions: String, tools specs: [ToolSpec]) async throws {
        lock.withLock {
            messages = [["role": "system", "content": instructions + "\n\n" + VoiceStyle.rules]]
            tools = specs.map { spec in
                let params = (try? JSONSerialization.jsonObject(with: Data(spec.parametersJSON.utf8))) ?? ["type": "object"]
                return ["type": "function", "function": ["name": spec.name, "description": spec.description, "parameters": params]]
            }
        }
    }

    public func send(text: String, imageJPEG: Data?) async throws -> AsyncStream<BrainEvent> {
        await cancelTurn()
        let content: Any
        if let jpeg = imageJPEG, config.supportsImages {
            content = [["type": "text", "text": text],
                       ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]]]
        } else {
            content = text
        }
        lock.withLock { messages.append(["role": "user", "content": content]) }
        let (stream, sink) = AsyncStream<BrainEvent>.makeStream()
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                // Each loop is one model call; tool calls make the turn continue with a new call.
                for _ in 0..<8 {
                    try Task.checkCancellation()
                    let (text, calls) = try await self.complete(sink)
                    if calls.isEmpty {
                        self.lock.withLock { self.messages.append(["role": "assistant", "content": text]) }
                        break
                    }
                    self.lock.withLock {
                        self.messages.append(["role": "assistant", "content": text.isEmpty ? NSNull() : text,
                                              "tool_calls": calls.map { ["id": $0.id, "type": "function",
                                                                         "function": ["name": $0.name, "arguments": $0.args]] }])
                    }
                    for c in calls { sink.yield(.toolCall(callID: c.id, name: c.name, argumentsJSON: c.args)) }
                    for c in calls {
                        // Record every result, even "cancelled": the API rejects a history with unanswered tool calls.
                        let output = Task.isCancelled ? "{\"error\":\"cancelled\"}" : await self.result(for: c.id)
                        self.lock.withLock { self.messages.append(["role": "tool", "tool_call_id": c.id, "content": output]) }
                    }
                    try Task.checkCancellation()
                }
                sink.yield(.turnDone)
            } catch is CancellationError {
            } catch {
                sink.yield(.error(String(describing: error)))
            }
            sink.finish()
        }
        lock.withLock { turn = task }
        sink.onTermination = { _ in task.cancel() }
        return stream
    }

    private struct Call { var id: String; var name: String; var args: String }

    /// One streamed /chat/completions call. Text deltas go straight to `sink`.
    private func complete(_ sink: AsyncStream<BrainEvent>.Continuation) async throws -> (String, [Call]) {
        var req = URLRequest(url: config.baseURL.appendingPathComponent("chat/completions"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = config.apiKey, !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        var body: [String: Any] = lock.withLock { ["model": config.model, "messages": messages, "stream": true] }
        let tools = lock.withLock { self.tools }
        if !tools.isEmpty { body["tools"] = tools }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (bytes, response) = try await session.bytes(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            var text = ""
            for try await line in bytes.lines { text += line; if text.count > 400 { break } }
            throw ExecutorError("HTTP \(http.statusCode): \(text)")
        }
        var text = ""
        var calls: [Int: Call] = [:]
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                  let delta = ((obj["choices"] as? [[String: Any]])?.first)?["delta"] as? [String: Any] else { continue }
            if let t = delta["content"] as? String, !t.isEmpty {
                text += t
                sink.yield(.textDelta(t))
            }
            for tc in delta["tool_calls"] as? [[String: Any]] ?? [] {
                let i = (tc["index"] as? Int) ?? 0
                var c = calls[i] ?? Call(id: "", name: "", args: "")
                if let id = tc["id"] as? String { c.id = id }
                if let f = tc["function"] as? [String: Any] {
                    if let n = f["name"] as? String { c.name += n }
                    if let a = f["arguments"] as? String { c.args += a }
                }
                calls[i] = c
            }
        }
        let ordered = calls.keys.sorted().compactMap { calls[$0] }.enumerated().map { i, c in
            Call(id: c.id.isEmpty ? "call_\(i)" : c.id, name: c.name, args: c.args.isEmpty ? "{}" : c.args)
        }
        return (text, ordered)
    }

    private func result(for callID: String) async -> String {
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                lock.withLock {
                    if let r = early.removeValue(forKey: callID) { cont.resume(returning: r) } else { waiting[callID] = cont }
                }
            }
        } onCancel: {
            self.lock.withLock { self.waiting.removeValue(forKey: callID) }?.resume(returning: "{\"error\":\"cancelled\"}")
        }
    }

    public func submitToolResult(callID: String, outputJSON: String) async {
        lock.withLock {
            if let c = waiting.removeValue(forKey: callID) { c.resume(returning: outputJSON) } else { early[callID] = outputJSON }
        }
    }

    public func cancelTurn() async {
        let (t, conts) = lock.withLock { () -> (Task<Void, Never>?, [CheckedContinuation<String, Never>]) in
            let t = turn; turn = nil
            let c = Array(waiting.values); waiting.removeAll(); early.removeAll()
            return (t, c)
        }
        t?.cancel()
        for c in conts { c.resume(returning: "{\"error\":\"cancelled\"}") }
    }

    public func close() async { await cancelTurn() }
}
