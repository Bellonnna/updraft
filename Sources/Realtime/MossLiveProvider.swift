import Foundation
import UpdraftCore

/// MOSS-Live 1.1 full-duplex realtime provider (wss://api.mosi.cn/v1/realtime).
/// Audio up: 16 kHz PCM16 with tagged-v1 prefix 0x00. Audio down: PCM16 at `outputSampleRate`.
/// Standby is handled locally by Updraft, so the server wake policy is disabled by default.
public final class MossLiveProvider: RealtimeProvider, @unchecked Sendable {
    public struct Options: Sendable {
        public var apiKey: String
        public var model: String = "moss-live-1.1"
        public var endpoint: URL = URL(string: "wss://api.mosi.cn/v1/realtime")!
        public var userID: String?
        public var outputSampleRate: Int = 24_000
        public var replyLanguage: String = "zh"
        /// eager | normal | cautious — turn-taking eagerness.
        public var scenarioPreset: String = "normal"
        public var serverWakePolicy: String = "none"
        /// Server frame sampling (200–5000 ms). The server default is 1000 ms, i.e. 1 fps whatever we upload.
        public var videoIntervalMs: Int = 200
        /// Long side of the frames the server samples for the model (128–1920, server default 512: too small for UI text).
        public var videoFrameLongSide: Int = 960
        public init(apiKey: String) { self.apiKey = apiKey }
    }

    public let id = "moss-live"
    public let acceptsFasterThanRealtimeAudio = false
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
    private var expectAudioChunk = false
    private var seenCallIDs = Set<String>()
    private var awaitingOutputAck = Set<String>()
    private var sendQueue: [WSMessage] = []
    private var sending = false
    /// 16 kHz samples sent so far: the media clock MOSS uses to align video with audio.
    private var sentSamples: UInt64 = 0

    public init(options: Options, connectionFactory: (@Sendable (URLRequest) -> WSConnection)? = nil) {
        self.options = options
        self.connectionFactory = connectionFactory ?? { URLSessionWSConnection(request: $0) }
        (events, cont) = AsyncStream.makeStream(of: RealtimeEvent.self)
    }

    // MARK: Connect

    public func connect(_ config: RealtimeSessionConfig) async throws {
        var comps = URLComponents(url: options.endpoint, resolvingAgainstBaseURL: false)!
        comps.queryItems = [URLQueryItem(name: "model", value: options.model)] +
            (options.userID.map { [URLQueryItem(name: "user", value: $0)] } ?? [])
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(options.apiKey)", forHTTPHeaderField: "Authorization")
        let ws = connectionFactory(req)
        lock.withLock { self.ws = ws; connSerial += 1 }

        try await ws.send(.text(JSONText.encode(["action": "attach_session", "delegation": ["type": "none"]])))
        // Wait for session_attached before configuring.
        while true {
            let m = try await ws.receive()
            guard case .text(let s) = m, let obj = JSONText.decode(s) else { continue }
            let action = obj["action"] as? String
            if action == "session_attached" { break }
            if action == "error" {
                let msg = ((obj["data"] as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
                throw ProviderError(msg ?? "attach failed")
            }
        }

        var session: [String: Any] = [
            "instructions": config.instructions,
            "tools": config.tools.map(Self.toolJSON),
            "scenario": ["preset": options.scenarioPreset],
            "wake_policy": ["type": options.serverWakePolicy],
            "reply_language": config.language ?? options.replyLanguage,
        ]
        if config.tools.isEmpty { session["tools"] = [Any]() }
        let setup: [[String: Any]] = [
            ["action": "session.update", "session": session],
            ["action": "media.mode", "binary_protocol": "tagged-v1"],
            ["action": "media.configure",
             "output_audio": ["format": "pcm16", "sample_rate": options.outputSampleRate],
             "input_audio": ["format": "pcm16"],
             "video": ["interval_ms": options.videoIntervalMs, "max_long_side": options.videoFrameLongSide,
                       "stream": ["codecs": ["h264"]]],
             "playback": "server"],
            ["action": "client_context.update", "context": ["time_zone": TimeZone.current.identifier]],
        ]
        for s in setup { try await ws.send(.text(JSONText.encode(s))) }
        if let v = config.voice { try await ws.send(.text(JSONText.encode(["action": "change_voice", "voice_name": v]))) }

        let serial = lock.withLock { connSerial }
        receiveTask = Task { [weak self] in await self?.receiveLoop(ws, serial: serial) }
        cont.yield(.connected)
    }

    static func toolJSON(_ t: ToolSpec) -> [String: Any] {
        ["type": "function", "name": t.name, "description": t.description,
         "parameters": JSONText.schema(t.parametersJSON), "execution_mode": "sync"]
    }

    // MARK: Send

    private func enqueue(_ m: WSMessage) {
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

    private func sendJSON(_ obj: [String: Any]) { enqueue(.text(JSONText.encode(obj))) }

    public func sendAudio(_ pcm16k: Data) {
        var d = Data([0x00]); d.append(pcm16k)
        lock.withLock { sentSamples += UInt64(pcm16k.count / 2) }
        enqueue(.binary(d))
    }

    /// MOSS only takes encoded video. An on-demand still arrives as a one-frame H.264 IDR
    /// (`frame.h264AnnexB`), stamped with the audio sample clock so it lines up with speech.
    /// Frames without H.264 cannot be sent to MOSS and are dropped.
    public func sendFrame(_ frame: EncodedFrame) {
        guard let annexB = frame.h264AnnexB, !annexB.isEmpty else { return }
        let clock = lock.withLock { sentSamples }
        sendEncodedVideo(annexB, keyframe: true, captureSamples: clock)
    }

    /// Tagged-v1 screen video: 0x06 + uint64 LE capture sample count (16 kHz clock) + flags + Annex-B bytes.
    public func sendEncodedVideo(_ annexB: Data, keyframe: Bool, captureSamples: UInt64) {
        enqueue(.binary(Self.videoPacket(annexB, keyframe: keyframe, captureSamples: captureSamples)))
    }

    static func videoPacket(_ payload: Data, keyframe: Bool, captureSamples: UInt64, source: UInt8 = 0x06) -> Data {
        var d = Data([source])
        withUnsafeBytes(of: captureSamples.littleEndian) { d.append(contentsOf: $0) }
        d.append(keyframe ? 0x01 : 0x00)
        d.append(payload)
        return d
    }

    public func setScreenVideo(enabled: Bool) {
        sendJSON(["action": "video.state", "source": "screen", "enabled": enabled])
    }

    public func injectContext(_ pack: ContextPack) async {
        var text = "【唤醒上下文】唤醒方式：\(pack.wakeSource.rawValue)。"
        if let t = pack.preRollTranscript, !t.isEmpty { text += "\n唤醒前几秒用户说的话：「\(t)」" }
        let tl = pack.timelineSummary()
        if !tl.isEmpty { text += "\n最近的操作时间线：\n\(tl)" }
        if !pack.frames.isEmpty { text += "\n附图：第一张是唤醒时的屏幕，其余是更早的关键画面。" }
        var content: [[String: Any]] = [["type": "input_text", "text": String(text.prefix(7800))]]
        for f in pack.frames.prefix(3) {
            content.append(["type": "input_image", "image_url": "data:image/jpeg;base64,\(f.jpeg.base64EncodedString())"])
        }
        sendJSON(["action": "conversation.item.create", "item": ["type": "message", "role": "user", "content": content]])
    }

    public func injectNotice(_ text: String, priority: NoticePriority) async {
        let t = String(text.prefix(1900))
        switch priority {
        case .ambient:
            sendJSON(["action": "session.thinking.append", "content": t])
        case .normal, .urgent:
            sendJSON(["action": "response.create", "interrupt": priority == .urgent,
                      "response": ["instructions": "用一两句话简短告诉用户这条后台任务进展：\(t)"]])
        }
    }

    public func sendToolResult(callID: String, outputJSON: String) async {
        lock.withLock { _ = awaitingOutputAck.insert(callID) }
        sendJSON(["action": "conversation.item.create",
                  "item": ["type": "function_call_output", "call_id": callID, "output": outputJSON]])
    }

    public func interrupt() { sendJSON(["action": "response.cancel"]) }

    public func close() async {
        sendJSON(["action": "session.close"])
        try? await Task.sleep(nanoseconds: 300_000_000)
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
                handle(m)
            } catch {
                announceDisconnect(String(describing: error), serial: serial)
                return
            }
        }
    }

    func handle(_ m: WSMessage) {
        switch m {
        case .binary(let d):
            let take = lock.withLock { () -> Bool in defer { expectAudioChunk = false }; return expectAudioChunk }
            if take { cont.yield(.audioOut(d, sampleRate: options.outputSampleRate)) }
        case .text(let s):
            guard let obj = JSONText.decode(s), let action = obj["action"] as? String else { return }
            let data = obj["data"] as? [String: Any] ?? [:]
            switch action {
            case "input.speech.started": cont.yield(.userStartedSpeaking)
            case "input.speech.stopped": cont.yield(.userStoppedSpeaking)
            case "input.transcript.updated": cont.yield(.userTranscript(text: data["text"] as? String ?? "", final: false))
            case "input.transcript.done": cont.yield(.userTranscript(text: data["text"] as? String ?? "", final: true))
            case "output.transcript.updated": cont.yield(.assistantTranscript(text: data["text"] as? String ?? "", final: false))
            case "output.transcript.done": cont.yield(.assistantTranscript(text: data["text"] as? String ?? "", final: true))
            case "response.audio.context": lock.withLock { expectAudioChunk = true }
            case "response.audio.stop": cont.yield(.stopPlayback)
            case "response.ended": cont.yield(.assistantTurnDone)
            case "response.function_call_arguments.done":
                guard let callID = data["call_id"] as? String,
                      lock.withLock({ seenCallIDs.insert(callID).inserted }) else { return }
                cont.yield(.toolCall(callID: callID, name: data["name"] as? String ?? "",
                                     argumentsJSON: data["arguments"] as? String ?? "{}"))
            case "conversation.item.created":
                let item = data["item"] as? [String: Any] ?? [:]
                if item["type"] as? String == "function_call_output", let callID = item["call_id"] as? String,
                   lock.withLock({ awaitingOutputAck.remove(callID) != nil }) {
                    sendJSON(["action": "response.create", "response": ["call_ids": [callID]]])
                }
            case "error":
                let e = data["error"] as? [String: Any] ?? obj["error"] as? [String: Any] ?? [:]
                cont.yield(.error("\(e["code"] ?? "error"): \(e["message"] ?? "")"))
            case "session.closing", "session.closed":
                announceDisconnect(data["reason"] as? String ?? action)
            default: break
            }
        }
    }
}

public struct ProviderError: Error, CustomStringConvertible {
    public var description: String
    public init(_ d: String) { description = d }
}
