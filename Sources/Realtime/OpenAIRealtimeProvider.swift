import Foundation
import UpdraftCore

/// OpenAI Realtime (WebSocket) provider. Also works with OpenAI-compatible realtime gateways
/// (set `endpoint`), e.g. self-hosted proxies that speak the same event schema.
/// Audio in: our 16 kHz PCM16 is upsampled to 24 kHz. Audio out: 24 kHz PCM16.
/// NOTE: written against the GA event schema; verify against the live API before relying on it.
public final class OpenAIRealtimeProvider: RealtimeProvider, @unchecked Sendable {
    public struct Options: Sendable {
        public var apiKey: String
        public var model: String = "gpt-realtime"
        public var endpoint: URL = URL(string: "wss://api.openai.com/v1/realtime")!
        public var voice: String = "marin"
        /// semantic_vad lets the model judge when the user is done (closer to "it knows when you're talking to it").
        public var turnDetection: String = "semantic_vad"
        /// How long a committed turn waits for its screen frame before answering without it.
        public var turnFrameDeadline: Duration = .milliseconds(300)
        public init(apiKey: String) { self.apiKey = apiKey }
    }

    public let id = "openai-realtime"
    public let acceptsFasterThanRealtimeAudio = true
    /// Realtime takes images as conversation items, not video: streaming every captured frame would bill
    /// and bloat context several times a second. The model looks on demand via look_screen instead.
    public let wantsLiveVideo = false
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
    private var seenCallIDs = Set<String>()
    private var resampler = Upsampler16to24()
    private let turnFrames: TurnFramePrefetch
    /// Ids of auto-attached turn images still in the conversation; older ones are deleted to bound context.
    private var turnImageIDs: [String] = []
    private var turnImageSeq = 0
    static let turnImageBudget = 2
    /// Bumped when the user starts talking or we interrupt: a committed turn still fetching its frame is then stale.
    private var turnGeneration = 0
    /// One response at a time (the server rejects a second response.create). The user's turn goes first and
    /// cancels a notice in progress; notices and tool follow-ups wait for response.done.
    private var responseActive = false
    private var queuedResponses: [[String: Any]] = []
    /// event_ids of our response.create requests, so an error naming one frees the gate (no response.done follows).
    private var createEventIDs: Set<String> = []
    private var createSeq = 0

    public init(options: Options, connectionFactory: (@Sendable (URLRequest) -> WSConnection)? = nil) {
        self.options = options
        self.turnFrames = TurnFramePrefetch(deadline: options.turnFrameDeadline)
        self.connectionFactory = connectionFactory ?? { URLSessionWSConnection(request: $0) }
        (events, cont) = AsyncStream.makeStream(of: RealtimeEvent.self)
    }

    public func connect(_ config: RealtimeSessionConfig) async throws {
        var comps = URLComponents(url: options.endpoint, resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "model", value: options.model)]
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(options.apiKey)", forHTTPHeaderField: "Authorization")
        let ws = connectionFactory(req)
        lock.withLock {
            self.ws = ws
            connSerial += 1
            // A reconnect is a new server conversation: old item ids and response state mean nothing there.
            turnImageIDs.removeAll(); responseActive = false; queuedResponses.removeAll(); createEventIDs.removeAll()
        }
        let session: [String: Any] = [
            "type": "realtime",
            "instructions": config.instructions,
            "tools": config.tools.map { ["type": "function", "name": $0.name, "description": $0.description,
                                         "parameters": JSONText.schema($0.parametersJSON)] },
            "audio": [
                "input": ["format": ["type": "audio/pcm", "rate": 24_000],
                          // We send response.create ourselves after attaching the turn frame (see handle).
                          "turn_detection": ["type": options.turnDetection, "create_response": false],
                          "transcription": ["model": "gpt-4o-transcribe"]],
                "output": ["format": ["type": "audio/pcm", "rate": 24_000], "voice": config.voice ?? options.voice],
            ],
        ]
        try await ws.send(.text(JSONText.encode(["type": "session.update", "session": session])))
        let serial = lock.withLock { connSerial }
        receiveTask = Task { [weak self] in await self?.receiveLoop(ws, serial: serial) }
        cont.yield(.connected)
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
        let up = lock.withLock { resampler.process(pcm16k) }
        enqueue(["type": "input_audio_buffer.append", "audio": up.base64EncodedString()])
    }

    /// Realtime sessions accept images as conversation items; sent only for explicit looks (wantsLiveVideo is false).
    public func sendFrame(_ frame: EncodedFrame) {
        enqueue(["type": "conversation.item.create", "item": ["type": "message", "role": "user", "content": [
            ["type": "input_image", "image_url": "data:image/jpeg;base64,\(frame.jpeg.base64EncodedString())"],
        ]]])
    }

    public func injectContext(_ pack: ContextPack) async {
        var text = "【唤醒上下文】唤醒方式：\(pack.wakeSource.rawValue)。"
        if let t = pack.preRollTranscript, !t.isEmpty { text += "\n唤醒前用户说的话：「\(t)」" }
        let tl = pack.timelineSummary()
        if !tl.isEmpty { text += "\n最近的操作时间线：\n\(tl)" }
        var content: [[String: Any]] = [["type": "input_text", "text": text]]
        for f in pack.frames.prefix(3) {
            content.append(["type": "input_image", "image_url": "data:image/jpeg;base64,\(f.jpeg.base64EncodedString())"])
        }
        enqueue(["type": "conversation.item.create", "item": ["type": "message", "role": "user", "content": content]])
    }

    public func injectNotice(_ text: String, priority: NoticePriority) async {
        enqueue(["type": "conversation.item.create", "item": ["type": "message", "role": "system",
                                                                "content": [["type": "input_text", "text": "[后台任务] \(text)"]]]])
        if priority >= .normal {
            requestResponse(["type": "response.create", "response": ["instructions": "用一两句话简短告诉用户刚才这条后台任务进展。"]],
                            preempt: priority == .urgent)
        }
    }

    public func sendUserText(_ text: String) async {
        enqueue(["type": "conversation.item.create", "item": ["type": "message", "role": "user",
                                                                "content": [["type": "input_text", "text": text]]]])
        requestResponse(["type": "response.create"], userTurn: true)
    }

    public func sendToolResult(callID: String, outputJSON: String) async {
        enqueue(["type": "conversation.item.create", "item": ["type": "function_call_output", "call_id": callID, "output": outputJSON]])
        requestResponse(["type": "response.create"])
    }

    public func interrupt() {
        lock.withLock { turnGeneration += 1; queuedResponses.removeAll() }
        enqueue(["type": "response.cancel"])
    }

    /// Send response.create now, or queue it behind the response in progress. `preempt` cancels that response
    /// (the user's own turn, an urgent notice) and puts this one first.
    private func requestResponse(_ create: [String: Any], preempt: Bool = false, userTurn: Bool = false) {
        let (sendNow, cancel): ([String: Any]?, Bool) = lock.withLock {
            if !responseActive { responseActive = true; return (tagged(create), false) }
            if userTurn || preempt { queuedResponses.insert(create, at: 0); return (nil, true) }
            queuedResponses.append(create)
            return (nil, false)
        }
        if cancel { enqueue(["type": "response.cancel"]) }
        if let sendNow { enqueue(sendNow) }
    }

    /// The response in progress ended (done, cancelled or rejected): start the next queued one.
    private func responseFinished() {
        let next: [String: Any]? = lock.withLock {
            guard !queuedResponses.isEmpty else { responseActive = false; return nil }
            return tagged(queuedResponses.removeFirst())
        }
        if let next { enqueue(next) }
    }

    /// Give a response.create its own event_id (call with the lock held).
    private func tagged(_ create: [String: Any]) -> [String: Any] {
        createSeq += 1
        let id = "upd_resp_\(createSeq)"
        createEventIDs.insert(id)
        var c = create; c["event_id"] = id
        return c
    }

    public func setTurnFrameSource(_ source: TurnFrameSource?) { turnFrames.setSource(source) }

    /// The user's audio turn is committed: attach the screen if it changed, then ask for the reply.
    /// Order on the socket is image item → response.create, so the reply already sees the frame.
    private func respondToCommittedTurn() async {
        let generation = lock.withLock { turnGeneration }
        let tf = await turnFrames.take()
        // The user started talking again (or we interrupted) while the frame was fetched: that utterance's own
        // commit will respond; answering this one now would talk over it.
        guard lock.withLock({ turnGeneration == generation }) else { return }
        if let tf {
            let id: String = lock.withLock { turnImageSeq += 1; return "upd_turn_\(turnImageSeq)" }
            enqueue(["type": "conversation.item.create", "item": ["id": id, "type": "message", "role": "user", "content": [
                ["type": "input_text", "text": tf.note],
                ["type": "input_image", "image_url": "data:image/jpeg;base64,\(tf.frame.jpeg.base64EncodedString())"],
            ]]])
            let stale: [String] = lock.withLock {
                turnImageIDs.append(id)
                let drop = max(0, turnImageIDs.count - Self.turnImageBudget)
                defer { turnImageIDs.removeFirst(drop) }
                return Array(turnImageIDs.prefix(drop))
            }
            for old in stale { enqueue(["type": "conversation.item.delete", "item_id": old]) }
            tf.delivered()
        }
        requestResponse(["type": "response.create"], userTurn: true)
    }

    public func close() async {
        receiveTask?.cancel()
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
        case "input_audio_buffer.speech_started":
            // The server cancels the response in progress itself (interrupt_response); queued notices and
            // follow-ups would talk over the user, so drop them. Their items stay in the conversation.
            lock.withLock { turnGeneration += 1; queuedResponses.removeAll() }
            cont.yield(.userStartedSpeaking)
            cont.yield(.stopPlayback)   // barge-in: flush local playback immediately
        case "input_audio_buffer.speech_stopped":
            turnFrames.start()   // overlaps the server's commit; usually ready before it arrives
            cont.yield(.userStoppedSpeaking)
        case "input_audio_buffer.committed":
            Task { [weak self] in await self?.respondToCommittedTurn() }
        case "conversation.item.input_audio_transcription.delta":
            cont.yield(.userTranscript(text: e["delta"] as? String ?? "", final: false))
        case "conversation.item.input_audio_transcription.completed":
            cont.yield(.userTranscript(text: e["transcript"] as? String ?? "", final: true))
        case "response.output_audio.delta", "response.audio.delta":
            if let b64 = e["delta"] as? String, let d = Data(base64Encoded: b64) { cont.yield(.audioOut(d, sampleRate: 24_000)) }
        case "response.output_audio_transcript.delta", "response.audio_transcript.delta":
            cont.yield(.assistantTranscript(text: e["delta"] as? String ?? "", final: false))
        case "response.output_audio_transcript.done", "response.audio_transcript.done":
            cont.yield(.assistantTranscript(text: e["transcript"] as? String ?? "", final: true))
        case "response.function_call_arguments.done":
            guard let callID = e["call_id"] as? String, lock.withLock({ seenCallIDs.insert(callID).inserted }) else { return }
            cont.yield(.toolCall(callID: callID, name: e["name"] as? String ?? "", argumentsJSON: e["arguments"] as? String ?? "{}"))
        case "response.created":
            lock.withLock { responseActive = true }
        case "response.done":
            responseFinished()
            cont.yield(.assistantTurnDone)
        case "error":
            let err = e["error"] as? [String: Any] ?? [:]
            // A rejected response.create never produces response.done; free the gate for exactly that request.
            if let eid = err["event_id"] as? String, lock.withLock({ createEventIDs.remove(eid) != nil }),
               (err["code"] as? String) != "conversation_already_has_active_response" {
                responseFinished()
            }
            cont.yield(.error("\(err["code"] ?? err["type"] ?? "error"): \(err["message"] ?? "")"))
        default:
            break
        }
    }
}

/// Streaming 16 kHz → 24 kHz linear upsampler (3 output samples per 2 input samples), PCM16 LE.
struct Upsampler16to24 {
    private var carry: Int16?          // last sample of the previous chunk
    private var phase = 0.0            // fractional read position carried across chunks

    mutating func process(_ pcm: Data) -> Data {
        let n = pcm.count / 2
        guard n > 0 else { return Data() }
        var input = [Int16](repeating: 0, count: n)
        _ = input.withUnsafeMutableBytes { pcm.copyBytes(to: $0) }
        var src = carry.map { [$0] } ?? []
        src.append(contentsOf: input.map { Int16(littleEndian: $0) })
        var out = [Int16]()
        out.reserveCapacity(n * 3 / 2 + 2)
        let step = 2.0 / 3.0
        var pos = phase
        while pos + 1 < Double(src.count) {
            let i = Int(pos), f = pos - Double(i)
            out.append(Int16(clamping: Int((Double(src[i]) * (1 - f) + Double(src[i + 1]) * f).rounded())))
            pos += step
        }
        phase = pos - Double(src.count - 1)
        carry = src.last
        return out.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}
