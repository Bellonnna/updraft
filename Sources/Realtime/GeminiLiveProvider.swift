import Foundation
import UpdraftCore

/// Gemini Live 1 over the Live Interactions API (wss://generativelanguage.googleapis.com/v1beta/interactions/live).
///
/// Wire facts this relies on (checked against the live service, 2026-12):
/// - every server event is JSON, usually delivered as a *binary* WebSocket frame;
/// - audio up is base64 16 kHz PCM16 (`input.audio.append`), audio down is base64 24 kHz PCM16 (`output.audio.append`);
/// - both sides' speech arrive as `output.transcript.start/delta/stop` with `source` user|model, and `delta.text`
///   is an increment, not the whole transcript;
/// - a turn is over at `interaction.status_update` status=idle (not at the first `output.audio.stop`);
/// - video is capped at 1 fps per stream and faster frames are dropped silently, so frames are paced here;
/// - an `input` text event starts a model turn, so wake context and ambient notes go into the system
///   instruction through `interaction.update` instead.
public final class GeminiLiveProvider: RealtimeProvider, @unchecked Sendable {
    public struct Options: Sendable {
        public var apiKey: String
        public var model: String = "gemini-live-1"
        public var endpoint: URL = URL(string: "wss://generativelanguage.googleapis.com/v1beta/interactions/live")!
        /// minimal | low | medium | high. Minimal is the service default and the fastest.
        public var thinkingLevel: String = "minimal"
        public var outputSampleRate: Int = 24_000
        /// The service keeps at most one frame per second per stream.
        public var minFrameInterval: TimeInterval = 1.0
        public init(apiKey: String) { self.apiKey = apiKey }
    }

    public let id = "gemini-live"
    public let acceptsFasterThanRealtimeAudio = false
    public let maxVideoFPS = 1
    /// Every connection is a session on the daily quota.
    public let allowsSpeculativeConnect = false
    public let events: AsyncStream<RealtimeEvent>
    private let cont: AsyncStream<RealtimeEvent>.Continuation
    private let options: Options
    private let connectionFactory: @Sendable (URLRequest) -> WSConnection
    private let now: @Sendable () -> Date

    private let lock = NSLock()
    private var ws: WSConnection?
    private var receiveTask: Task<Void, Never>?
    private var sendQueue: [WSMessage] = []
    private var sending = false
    private var connSerial = 0
    private var announcedSerial = 0

    private var baseInstructions = ""
    private var contextNote = ""
    private var ambient: [String] = []
    private var callNames: [String: String] = [:]
    private var transcripts: [String: (source: String, text: String)] = [:]
    private var userSpeaking = false
    private var modelBusy = false

    private var lastFrameAt = Date.distantPast
    private var pendingFrame: EncodedFrame?
    private var frameTimer: Task<Void, Never>?

    public init(options: Options, connectionFactory: (@Sendable (URLRequest) -> WSConnection)? = nil,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.options = options
        self.connectionFactory = connectionFactory ?? { URLSessionWSConnection(request: $0) }
        self.now = now
        (events, cont) = AsyncStream.makeStream(of: RealtimeEvent.self)
    }

    // MARK: Connect

    public func connect(_ config: RealtimeSessionConfig) async throws {
        var req = URLRequest(url: options.endpoint)
        req.setValue(options.apiKey, forHTTPHeaderField: "x-goog-api-key")
        let ws = connectionFactory(req)
        let serial: Int = lock.withLock {
            self.ws = ws; connSerial += 1
            sendQueue.removeAll(); sending = false
            baseInstructions = config.instructions; contextNote = ""; ambient = []
            callNames = [:]; transcripts = [:]; userSpeaking = false; modelBusy = false
            lastFrameAt = .distantPast; pendingFrame = nil
            return connSerial
        }
        var create: [String: Any] = [
            "event_type": "interaction.create", "model": options.model, "store": false,
            "system_instruction": config.instructions,
            "generation_config": ["thinking_level": options.thinkingLevel],
        ]
        if !config.tools.isEmpty { create["tools"] = config.tools.map(Self.toolJSON) }
        try await ws.send(.text(JSONText.encode(create)))
        while true {
            guard let obj = Self.decode(try await ws.receive()) else { continue }
            let type = obj["event_type"] as? String
            if type == "interaction.created" || type == "interaction.connected" { break }
            if type == "error" { throw ProviderError(Self.errorText(obj)) }
        }
        receiveTask = Task { [weak self] in await self?.receiveLoop(ws, serial: serial) }
        cont.yield(.connected)
    }

    static func toolJSON(_ t: ToolSpec) -> [String: Any] {
        ["type": "function", "name": t.name, "description": t.description, "parameters": JSONText.schema(t.parametersJSON)]
    }

    // MARK: Send

    private func enqueue(_ obj: [String: Any]) {
        let m = WSMessage.text(JSONText.encode(obj))
        let start: Bool = lock.withLock {
            guard ws != nil else { return false }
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
        // The service wants ~100 ms chunks; larger blocks (pre-roll) are split.
        var offset = 0
        while offset < pcm16k.count {
            let end = min(offset + 3200, pcm16k.count)
            enqueue(["event_type": "input.audio.append", "data": pcm16k.subdata(in: offset..<end).base64EncodedString()])
            offset = end
        }
    }

    /// Paced to one frame per `minFrameInterval`; within a window the newest frame wins, so an on-demand
    /// look right after a live frame still reaches the model (a little later) instead of being dropped.
    public func sendFrame(_ frame: EncodedFrame) {
        let wait: TimeInterval? = lock.withLock {
            let gap = now().timeIntervalSince(lastFrameAt)
            if gap >= options.minFrameInterval, pendingFrame == nil {
                lastFrameAt = now(); return nil
            }
            let scheduled = pendingFrame != nil
            pendingFrame = frame
            return scheduled ? -1 : max(0, options.minFrameInterval - gap)
        }
        guard let wait else { sendVideo(frame); return }
        guard wait >= 0 else { return }   // a timer is already pending and will send the newest frame
        frameTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self else { return }
            let f: EncodedFrame? = self.lock.withLock {
                defer { self.pendingFrame = nil }
                if self.pendingFrame != nil { self.lastFrameAt = self.now() }
                return self.pendingFrame
            }
            if let f { self.sendVideo(f) }
        }
    }

    private func sendVideo(_ f: EncodedFrame) {
        enqueue(["event_type": "input.video.append", "mime_type": "image/jpeg",
                 "data": f.jpeg.base64EncodedString(), "stream_id": "screen"])
    }

    public func injectContext(_ pack: ContextPack) async {
        var text = "【唤醒上下文】唤醒方式：\(pack.wakeSource.rawValue)。"
        if let t = pack.preRollTranscript, !t.isEmpty { text += "\n唤醒前用户说的话：「\(t)」" }
        let tl = pack.timelineSummary()
        if !tl.isEmpty { text += "\n最近的操作时间线：\n\(tl)" }
        if !pack.frames.isEmpty { text += "\n屏幕画面会以视频流的形式持续发给你。" }
        lock.withLock { contextNote = String(text.prefix(6000)) }
        updateInstructions()
        if let f = pack.frames.first { sendFrame(f) }
    }

    public func injectNotice(_ text: String, priority: NoticePriority) async {
        let t = String(text.prefix(1900))
        switch priority {
        case .ambient:
            lock.withLock {
                ambient.append(t)
                if ambient.count > 8 { ambient.removeFirst(ambient.count - 8) }
            }
            updateInstructions()
        case .normal, .urgent:
            enqueue(["event_type": "input",
                     "content": [["type": "text", "text": "【后台任务进展，不是用户说的话】\(t)\n请用一两句话简短告诉用户。"]]])
        }
    }

    public func sendUserText(_ text: String) async {
        enqueue(["event_type": "input", "content": [["type": "text", "text": String(text.prefix(8000))]]])
    }

    private func updateInstructions() {
        let s: String = lock.withLock {
            var s = baseInstructions
            if !contextNote.isEmpty { s += "\n\n" + contextNote }
            if !ambient.isEmpty { s += "\n\n【背景信息，不用复述】\n" + ambient.joined(separator: "\n") }
            return s
        }
        enqueue(["event_type": "interaction.update", "system_instruction": s])
    }

    public func sendToolResult(callID: String, outputJSON: String) async {
        let name = lock.withLock { callNames.removeValue(forKey: callID) } ?? ""
        let parsed = (try? JSONSerialization.jsonObject(with: Data(outputJSON.utf8))) as? [String: Any]
        let isError = parsed?["error"] != nil && parsed?["ok"] as? Bool != true
        enqueue(["event_type": "function_result", "call_id": callID, "name": name, "is_error": isError,
                 "result": parsed ?? ["output": outputJSON]])
    }

    /// The service has no "cancel this response" that keeps the session; its own VAD handles barge-in.
    /// Locally we stop playback now.
    public func interrupt() { cont.yield(.stopPlayback) }

    public func close() async {
        enqueue(["event_type": "interaction.cancel"])
        try? await Task.sleep(nanoseconds: 200_000_000)
        receiveTask?.cancel()
        frameTimer?.cancel()
        let w: WSConnection? = lock.withLock { defer { ws = nil; sendQueue.removeAll(); sending = false }; return ws }
        w?.close()
        announceDisconnect("closed by client")
    }

    private func announceDisconnect(_ reason: String?, serial: Int? = nil) {
        let send = lock.withLock { () -> Bool in
            let s = serial ?? connSerial
            guard s == connSerial, s > announcedSerial else { return false }
            announcedSerial = s
            return true
        }
        if send { cont.yield(.disconnected(reason: reason)) }
    }

    // MARK: Receive

    private func receiveLoop(_ ws: WSConnection, serial: Int) async {
        while !Task.isCancelled {
            do {
                let m = try await ws.receive()
                guard lock.withLock({ serial == connSerial }) else { return }
                if let obj = Self.decode(m) { handle(obj) }
            } catch {
                announceDisconnect(String(describing: error), serial: serial)
                return
            }
        }
    }

    static func decode(_ m: WSMessage) -> [String: Any]? {
        switch m {
        case .text(let s): return JSONText.decode(s)
        case .binary(let d): return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
        }
    }

    static func errorText(_ obj: [String: Any]) -> String {
        let e = obj["error"] as? [String: Any] ?? [:]
        return "\(e["code"] ?? "error"): \(e["message"] ?? "")"
    }

    func handle(_ e: [String: Any]) {
        switch e["event_type"] as? String {
        case "output.audio.append":
            if let s = e["data"] as? String, let d = Data(base64Encoded: s), !d.isEmpty {
                lock.withLock { modelBusy = true }
                cont.yield(.audioOut(d, sampleRate: options.outputSampleRate))
            }
        case "output.interrupted":
            cont.yield(.stopPlayback)
        case "output.transcript.start":
            guard let id = e["transcript_id"] as? String else { return }
            let source = e["source"] as? String ?? "model"
            let startUser = lock.withLock { () -> Bool in
                transcripts[id] = (source, "")
                if source != "user" { modelBusy = true }
                guard source == "user", !userSpeaking else { return false }
                userSpeaking = true; return true
            }
            if startUser { cont.yield(.userStartedSpeaking) }
        case "output.transcript.delta":
            guard let id = e["transcript_id"] as? String, let piece = e["text"] as? String else { return }
            let source: String = lock.withLock {
                var t = transcripts[id] ?? ((e["source"] as? String) ?? "model", "")
                t.text += piece; transcripts[id] = t
                return t.source
            }
            cont.yield(source == "user" ? .userTranscript(text: piece, final: false)
                                        : .assistantTranscript(text: piece, final: false))
        case "output.transcript.stop":
            guard let id = e["transcript_id"] as? String else { return }
            let (t, stopUser): ((source: String, text: String)?, Bool) = lock.withLock {
                let t = transcripts.removeValue(forKey: id)
                guard t?.source == "user", userSpeaking else { return (t, false) }
                userSpeaking = false; return (t, true)
            }
            guard let t else { return }
            if t.source == "user" {
                if stopUser { cont.yield(.userStoppedSpeaking) }
                if !t.text.isEmpty { cont.yield(.userTranscript(text: t.text, final: true)) }
            } else if !t.text.isEmpty {
                cont.yield(.assistantTranscript(text: t.text, final: true))
            }
        case "function_call":
            guard let callID = e["call_id"] as? String else { return }
            let name = e["name"] as? String ?? ""
            lock.withLock { callNames[callID] = name; modelBusy = true }
            let args: String
            if let s = e["arguments"] as? String { args = s }
            else if let o = e["arguments"] as? [String: Any] { args = JSONText.encode(o) }
            else { args = "{}" }
            cont.yield(.toolCall(callID: callID, name: name, argumentsJSON: args))
        case "interaction.status_update":
            switch e["status"] as? String {
            case "idle":
                let wasBusy = lock.withLock { defer { modelBusy = false }; return modelBusy }
                if wasBusy { cont.yield(.assistantTurnDone) }
            case "failed", "completed", "cancelled":
                announceDisconnect("interaction \(e["status"] as? String ?? "")")
            default: break
            }
        case "interaction.requires_reconnection":
            announceDisconnect("requires reconnection")
        case "error":
            cont.yield(.error(Self.errorText(e)))
        default: break
        }
    }
}
