import Foundation
import UpdraftCore

/// OpenAI GPT-Live (native Live protocol over WebSocket, not the Realtime API schema).
///
/// GPT-Live is a full-duplex voice layer that does not call tools itself. Work is handed to a backend model through
/// **Responses delegation**: we declare our tools on `delegation.responses.tools`; GPT-Live decides when to delegate,
/// the backend model emits `function_call`s (wrapped in `response.event`), we run them and return
/// `function_call_output`s with `response.item.create`, then `response.create` to resume the backend. The voice layer
/// speaks the backend's result on its own.
///
/// Differences from the Realtime API that shape this adapter:
/// - No live video over WebSocket (video is WebRTC only), so screenshots go to the backend as `input_image` items,
///   attached right after the tool output that produced them.
/// - No speech-started / turn-done events: barge-in is inferred from the input transcript while we are playing, and
///   "turn done" from a short gap in output audio.
/// - Context and notices go through `session.thinking.append` (silent) or `session.commentary.append` (spoken),
///   500 tokens each.
/// Docs: developers.openai.com/api/docs/guides/live-conversations, live-delegation, reference/resources/live.
public final class GPTLiveProvider: RealtimeProvider, @unchecked Sendable {
    public struct Options: Sendable {
        public var apiKey: String
        /// Voice layer.
        public var model: String = "gpt-live-1.2"
        /// Backend model that runs our tools (billed per token, separately from the per-minute voice layer).
        public var backendModel: String = "gpt-6-luna"
        public var endpoint: URL = URL(string: "wss://api.openai.com/v1/live/sessions")!
        public var voice: String = "marin"
        /// low | medium | high: how eagerly the voice layer starts talking.
        public var speechEagerness: String = "medium"
        /// Output audio gap that counts as "assistant finished talking".
        public var turnGap: Duration = .milliseconds(700)
        public init(apiKey: String) { self.apiKey = apiKey }
    }

    public static let sampleRate = 16_000

    public let id: String
    /// Pre-roll audio is not pushed faster than realtime: the Live session bills and paces by wall time.
    public let acceptsFasterThanRealtimeAudio = false
    /// Video needs WebRTC; over WebSocket we only send explicit looks.
    public let wantsLiveVideo = false
    /// Billed per minute of session.
    public let allowsSpeculativeConnect = false
    public let events: AsyncStream<RealtimeEvent>
    private let cont: AsyncStream<RealtimeEvent>.Continuation
    private let options: Options
    private let connectionFactory: @Sendable (URLRequest) -> WSConnection
    private let lock = NSLock()

    // One `.disconnected` per connection, however many paths notice its end (our close, the socket erroring
    // out under it, the server's own close message). The controller counts on that.
    private var connSerial = 0
    private var announcedSerial = 0
    private func announceDisconnect(_ reason: String?, serial: Int? = nil) {
        let send = lock.withLock { () -> Bool in
            let s = serial ?? connSerial
            guard s == connSerial, s > announcedSerial else { return false }
            announcedSerial = s
            return true
        }
        if send { cont.yield(.disconnected(reason: reason)) }
    }
    private var ws: WSConnection?
    private var receiveTask: Task<Void, Never>?
    private var sendQueue: [WSMessage] = []
    private var sending = false
    private var eventSeq = 0
    /// Calls from the backend that still need an output before `response.create`.
    private var pendingCalls: [String] = []
    private var seenCallIDs = Set<String>()
    /// Screenshots taken while handling calls; attached after the outputs, before resuming the backend.
    private var pendingImages: [EncodedFrame] = []
    private var speaking = false
    private var turnTimer: Task<Void, Never>?

    public init(options: Options, connectionFactory: (@Sendable (URLRequest) -> WSConnection)? = nil) {
        self.options = options
        self.id = "gpt-live:\(options.model)"
        self.connectionFactory = connectionFactory ?? { URLSessionWSConnection(request: $0) }
        (events, cont) = AsyncStream.makeStream(of: RealtimeEvent.self)
    }

    // MARK: Session

    static let voiceNote = """
    你是语音前台，只负责和用户对话。你自己不能看屏幕、不能操作电脑。凡是需要看屏幕、点击、输入、查资料、交给后台执行器、记东西的请求，都交给后台（delegation）去做，同时用一句很短的话告诉用户你在处理。后台的结果回来后，用一两句口语转述，不要念 JSON。
    """
    static let backendNote = """
    你是 Updraft 的后台，用户听不到你、看不到你的文字，你的结论会由语音前台转述。用工具完成前台交来的请求，结论写成一两句中文短句，只说结果和需要用户决定的事。
    """

    func startEvent(_ config: RealtimeSessionConfig) -> [String: Any] {
        let tools: [[String: Any]] = config.tools.map {
            ["type": "function", "name": $0.name, "description": $0.description, "parameters": JSONText.schema($0.parametersJSON)]
        }
        return [
            "type": "session.start",
            "event_id": nextEventID("start"),
            "session": [
                "model": options.model,
                "instructions": config.instructions + "\n\n" + Self.voiceNote,
                "speech_eagerness": options.speechEagerness,
                "audio": [
                    "format": ["type": "audio/pcm", "rate": Self.sampleRate],
                    "output": ["voice": config.voice ?? options.voice],
                ],
                "delegation": [
                    "type": "responses",
                    "responses": [
                        "model": options.backendModel,
                        "instructions": config.instructions + "\n\n" + Self.backendNote,
                        "tools": tools,
                        "tool_choice": "auto",
                        "parallel_tool_calls": false,
                    ] as [String: Any],
                ] as [String: Any],
            ] as [String: Any],
        ]
    }

    public func connect(_ config: RealtimeSessionConfig) async throws {
        var req = URLRequest(url: options.endpoint)
        req.setValue("Bearer \(options.apiKey)", forHTTPHeaderField: "Authorization")
        let ws = connectionFactory(req)
        lock.withLock { self.ws = ws; connSerial += 1 }
        // session.start must be the first message; nothing else is sent until session.started.
        try await ws.send(.text(JSONText.encode(startEvent(config))))
        let serial = lock.withLock { connSerial }
        receiveTask = Task { [weak self] in await self?.receiveLoop(ws, serial: serial) }
    }

    private func nextEventID(_ prefix: String) -> String {
        lock.withLock { eventSeq += 1; return "\(prefix)_\(eventSeq)" }
    }

    // MARK: Send

    private func enqueue(_ obj: [String: Any]) {
        let m = WSMessage.text(JSONText.encode(obj))
        let start: Bool = lock.withLock {
            sendQueue.append(m)
            if sending { return false }
            sending = true; return true
        }
        guard start else { return }
        Task { [weak self] in
            while let self {
                let next: (WSMessage, WSConnection)? = self.lock.withLock {
                    guard let ws = self.ws, !self.sendQueue.isEmpty else { self.sending = false; return nil }
                    return (self.sendQueue.removeFirst(), ws)
                }
                guard let (m, ws) = next else { return }
                do { try await ws.send(m) } catch { self.cont.yield(.error("send: \(error)")) }
            }
        }
    }

    public func sendAudio(_ pcm16k: Data) {
        enqueue(["type": "session.input_audio.append", "audio": pcm16k.base64EncodedString()])
    }

    /// Screenshots can only reach the backend model; keep the latest few and attach them to the next backend step.
    public func sendFrame(_ frame: EncodedFrame) {
        lock.withLock {
            pendingImages.append(frame)
            if pendingImages.count > 3 { pendingImages.removeFirst(pendingImages.count - 3) }
        }
    }

    /// Append events carry at most 500 tokens; keep well under that.
    static func clip(_ s: String, limit: Int = 600) -> String {
        s.count <= limit ? s : String(s.prefix(limit)) + "…"
    }

    public func injectContext(_ pack: ContextPack) async {
        var text = "【唤醒上下文】唤醒方式：\(pack.wakeSource.rawValue)。"
        if let t = pack.preRollTranscript, !t.isEmpty { text += "\n唤醒前用户说的话：「\(t)」" }
        let tl = pack.timelineSummary()
        if !tl.isEmpty { text += "\n最近的操作时间线：\n\(tl)" }
        enqueue(["type": "session.thinking.append", "event_id": nextEventID("ctx"), "delegation_id": NSNull(),
                 "content": Self.clip(text)])
        // Pre-roll frames go to the backend with its first step.
        for f in pack.frames.suffix(2) { sendFrame(f) }
    }

    /// Ambient → silent context; normal/urgent → the voice layer says it.
    public func injectNotice(_ text: String, priority: NoticePriority) async {
        let type = priority >= .normal ? "session.commentary.append" : "session.thinking.append"
        enqueue(["type": type, "event_id": nextEventID("notice"), "delegation_id": NSNull(),
                 "content": Self.clip("[后台任务] \(text)")])
    }

    public func sendToolResult(callID: String, outputJSON: String) async {
        enqueue(["type": "response.item.create", "event_id": nextEventID("out"),
                 "item": ["type": "function_call_output", "call_id": callID, "output": outputJSON]])
        let (resume, images): (Bool, [EncodedFrame]) = lock.withLock {
            pendingCalls.removeAll { $0 == callID }
            guard pendingCalls.isEmpty else { return (false, []) }
            defer { pendingImages.removeAll() }
            return (true, pendingImages)
        }
        guard resume else { return }
        if !images.isEmpty {
            let content: [[String: Any]] = [["type": "input_text", "text": "工具刚截的图："]] + images.map {
                ["type": "input_image", "image_url": "data:image/jpeg;base64,\($0.jpeg.base64EncodedString())", "detail": "auto"]
            }
            enqueue(["type": "response.item.create", "event_id": nextEventID("img"),
                     "item": ["type": "message", "role": "user", "content": content]])
        }
        // Appending alone does not resume the backend.
        enqueue(["type": "response.create", "event_id": nextEventID("resume")])
    }

    /// No cancel event exists for speech; flush what we already buffered locally.
    public func interrupt() { cont.yield(.stopPlayback) }

    public func close() async {
        enqueue(["type": "session.close", "event_id": nextEventID("close")])
        try? await Task.sleep(for: .milliseconds(150))
        receiveTask?.cancel()
        turnTimer?.cancel()
        lock.withLock { ws }?.close()
        announceDisconnect("closed by client")
    }

    // MARK: Receive

    private func receiveLoop(_ ws: WSConnection, serial: Int) async {
        while !Task.isCancelled {
            do {
                let m = try await ws.receive()
                guard lock.withLock({ serial == connSerial }) else { return }   // a stale socket after a reconnect
                if case .text(let s) = m { handle(s) }
            } catch {
                announceDisconnect(String(describing: error), serial: serial)
                return
            }
        }
    }

    func handle(_ s: String) {
        guard let e = JSONText.decode(s), let type = e["type"] as? String else { return }
        switch type {
        case "session.started":
            cont.yield(.connected)
        case "session.output_audio.delta":
            guard let b64 = (e["delta"] ?? e["audio"]) as? String, let d = Data(base64Encoded: b64) else { return }
            lock.withLock { speaking = true }
            cont.yield(.audioOut(d, sampleRate: Self.sampleRate))
            armTurnTimer()
        case "session.output_transcript.delta":
            cont.yield(.assistantTranscript(text: e["delta"] as? String ?? "", final: false))
        case "session.input_transcript.delta":
            let text = e["delta"] as? String ?? ""
            cont.yield(.userTranscript(text: text, final: false))
            // Barge-in: the voice layer stops itself, but audio we already queued would keep playing.
            let wasSpeaking = lock.withLock { speaking }
            if wasSpeaking, Self.isRealSpeech(text) {
                cont.yield(.userStartedSpeaking)
                cont.yield(.stopPlayback)
            }
        case "response.event":
            guard let inner = e["event"] as? [String: Any] else { return }
            handleBackend(inner)
        case "session.closed":
            let reason = e["reason"] as? String
            announceDisconnect(reason)
        case "error":
            let err = e["error"] as? [String: Any] ?? [:]
            cont.yield(.error("\(err["code"] ?? err["type"] ?? "error"): \(err["message"] ?? "")"))
        default:
            break
        }
    }

    /// Backend (Responses) events. Function calls are read from `response.output_item.done`; argument-done events
    /// alone do not identify the call.
    func handleBackend(_ inner: [String: Any]) {
        guard inner["type"] as? String == "response.output_item.done",
              let item = inner["item"] as? [String: Any], item["type"] as? String == "function_call",
              let callID = item["call_id"] as? String else { return }
        let fresh = lock.withLock { () -> Bool in
            guard seenCallIDs.insert(callID).inserted else { return false }
            pendingCalls.append(callID)
            return true
        }
        guard fresh else { return }
        cont.yield(.toolCall(callID: callID, name: item["name"] as? String ?? "", argumentsJSON: item["arguments"] as? String ?? "{}"))
    }

    /// Ignore backchannel noise ("嗯", "啊") so the assistant is not cut off by a murmur.
    static func isRealSpeech(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let fillers: Set<String> = ["嗯", "啊", "哦", "呃", "额", "嗯嗯", "哦哦", "uh", "um", "mm", "hmm"]
        return trimmed.count >= 2 && !fillers.contains(trimmed.lowercased())
    }

    /// GPT-Live has no turn-complete event: a short gap in output audio ends the assistant's turn.
    private func armTurnTimer() {
        let gap = options.turnGap
        let task = Task { [weak self] in
            try? await Task.sleep(for: gap)
            guard let self, !Task.isCancelled else { return }
            let ended = self.lock.withLock { () -> Bool in
                guard self.speaking else { return false }
                self.speaking = false
                return true
            }
            if ended { self.cont.yield(.assistantTurnDone) }
        }
        let old = lock.withLock { () -> Task<Void, Never>? in
            let o = turnTimer; turnTimer = task; return o
        }
        old?.cancel()
    }
}
