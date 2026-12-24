import Foundation
import UpdraftCore

/// Local speech recognition for one utterance at a time.
public protocol SpeechToText: AnyObject, Sendable {
    /// Starts a new utterance. Results (partial, then one final) arrive through `onResult`.
    func begin(onResult: @escaping @Sendable (_ text: String, _ final: Bool) -> Void) throws
    func append(_ pcm16k: Data)
    /// No more audio for this utterance; a final result follows soon.
    func end()
    func cancel()
}

/// Local speech synthesis.
public protocol TextToSpeech: AnyObject, Sendable {
    /// PCM16 mono chunks of one sentence, with their sample rate.
    func synthesize(_ text: String) -> AsyncStream<(pcm: Data, sampleRate: Int)>
    func stop()
}

/// Energy VAD on 16 kHz PCM16, 20 ms frames, with an adaptive noise floor.
/// While the assistant is talking it is stricter, because without echo cancellation the mic hears the speaker.
public struct EnergyVAD: Sendable {
    public enum Edge: Equatable, Sendable { case none, start, end }
    public var minSpeechRMS: Double = 450          // ≈ -37 dBFS
    public var startFrames = 4                     // 80 ms above threshold
    public var endFrames = 25                      // 500 ms below threshold
    public var bargeInFactor = 1.8
    public var bargeInFrames = 8                   // 160 ms while assistant talks
    public private(set) var inSpeech = false
    private var noise: Double = 200
    private var above = 0
    private var below = 0
    private var carry = Data()

    public init() {}

    /// Feeds audio; returns the edges found, in order, with the frames that belong to speech.
    public mutating func process(_ pcm: Data, assistantTalking: Bool) -> [Edge] {
        carry.append(pcm)
        var edges: [Edge] = []
        let frameBytes = 640
        while carry.count >= frameBytes {
            let frame = carry.prefix(frameBytes)
            carry.removeFirst(frameBytes)
            let rms = Self.rms(frame)
            let threshold = max(minSpeechRMS, noise * 2.5) * (assistantTalking && !inSpeech ? bargeInFactor : 1)
            if inSpeech {
                if rms < threshold * 0.7 { below += 1 } else { below = 0 }
                if below >= endFrames { inSpeech = false; below = 0; above = 0; edges.append(.end) }
            } else {
                if rms > threshold { above += 1 } else { above = 0; noise = noise * 0.95 + rms * 0.05 }
                if above >= (assistantTalking ? bargeInFrames : startFrames) {
                    inSpeech = true; above = 0; below = 0; edges.append(.start)
                }
            }
        }
        return edges
    }

    public static func rms(_ pcm: Data) -> Double {
        pcm.withUnsafeBytes { raw -> Double in
            let s = raw.bindMemory(to: Int16.self)
            guard !s.isEmpty else { return 0 }
            var sum = 0.0
            for v in s { let d = Double(Int16(littleEndian: v)); sum += d * d }
            return (sum / Double(s.count)).squareRoot()
        }
    }
}

/// Cuts streamed text into speakable sentences.
public enum SentenceCutter {
    static let enders: Set<Character> = ["。", "！", "？", "!", "?", "；", ";", "…", "\n"]
    static let softEnders: Set<Character> = ["，", ",", "、", "：", ":"]
    /// Returns complete sentences from the front of `buffer` and leaves the rest.
    /// `soft` also cuts at commas (used for the first phrase of a turn, to start talking sooner).
    public static func take(_ buffer: inout String, minLength: Int = 6, soft: Bool = false) -> [String] {
        var out: [String] = []
        var start = buffer.startIndex
        var i = buffer.startIndex
        while i < buffer.endIndex {
            let c = buffer[i]
            let next = buffer.index(after: i)
            // "." ends a sentence only before whitespace (not 3.14 or a URL).
            let isEnd = enders.contains(c) || (c == "." && next < buffer.endIndex && buffer[next].isWhitespace)
                || (soft && softEnders.contains(c) && out.isEmpty)
            if isEnd, buffer.distance(from: start, to: next) >= minLength {
                let s = buffer[start..<next].trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { out.append(s) }
                start = next
            }
            i = next
        }
        buffer = String(buffer[start...])
        return out
    }
}

/// "Cascade" realtime provider: local VAD + speech recognition → a text `ChatBrain` (subscription or any
/// API) → local speech synthesis. Works without any realtime API; trades ~1–3 s extra latency for that.
public final class CascadeProvider: RealtimeProvider, @unchecked Sendable {
    public let id: String
    public let acceptsFasterThanRealtimeAudio = true
    /// Frames come only from explicit looks; a text model pays for every image.
    public var wantsLiveVideo: Bool { false }

    private let brain: ChatBrain
    private let stt: SpeechToText
    private let tts: TextToSpeech
    private let lock = NSLock()
    private var outputs = AsyncStream<RealtimeEvent>.makeStream()
    private var vad = EnergyVAD()
    private var connected = false
    private var preRoll = Data()                 // last ~300 ms, so the first syllable is not lost
    private var utterance = 0
    private var lastPartial = ""
    private var pendingContext: [String] = []
    private var latestFrame: Data?
    private let turnFrames = TurnFramePrefetch()
    private var turn: Task<Void, Never>?
    private var speakingUntil = Date.distantPast
    private var turnActive = false
    private var turnGeneration = 0

    public var events: AsyncStream<RealtimeEvent> { lock.withLock { outputs.stream } }

    public init(brain: ChatBrain, stt: SpeechToText, tts: TextToSpeech) {
        self.brain = brain; self.stt = stt; self.tts = tts
        id = "cascade:\(brain.id)"
    }

    private func emit(_ e: RealtimeEvent) { lock.withLock { outputs.continuation }.yield(e) }

    public func connect(_ config: RealtimeSessionConfig) async throws {
        lock.withLock { outputs = AsyncStream<RealtimeEvent>.makeStream(); vad = EnergyVAD(); connected = false }
        try await brain.start(instructions: config.instructions, tools: config.tools)
        lock.withLock { connected = true }
        emit(.connected)
    }

    // MARK: Audio in

    private var assistantTalking: Bool { turnActive || Date() < speakingUntil }

    public func sendAudio(_ pcm16k: Data) {
        let (edges, talking, feed) = lock.withLock { () -> ([EnergyVAD.Edge], Bool, Bool) in
            guard connected else { return ([], false, false) }
            let talking = assistantTalking
            let wasIn = vad.inSpeech
            // The pre-roll always holds the newest ~300 ms, including this chunk, so a start edge
            // hands the recognizer the onset that triggered it.
            preRoll.append(pcm16k)
            if preRoll.count > 9600 { preRoll.removeFirst(preRoll.count - 9600) }
            let edges = vad.process(pcm16k, assistantTalking: talking)
            return (edges, talking, wasIn && !edges.contains(.start))
        }
        if feed { stt.append(pcm16k) }
        for edge in edges {
            switch edge {
            case .start: speechStarted(barge: talking)
            case .end: speechEnded()
            case .none: break
            }
        }
    }

    private func speechStarted(barge: Bool) {
        if barge { interrupt() }
        turnFrames.discard()   // a new utterance: the screen is read again when it ends
        emit(.userStartedSpeaking)
        let (n, head) = lock.withLock { () -> (Int, Data) in
            utterance += 1; lastPartial = ""
            let h = preRoll; preRoll = Data()
            return (utterance, h)
        }
        do {
            try stt.begin { [weak self] text, final in self?.recognized(text, final: final, utterance: n) }
            stt.append(head)
        } catch {
            emit(.error("语音识别启动失败：\(error)"))
        }
    }

    private func speechEnded() {
        turnFrames.start()   // runs while the recognizer finalizes, so the turn doesn't wait for it
        emit(.userStoppedSpeaking)
        stt.end()
        let n = lock.withLock { utterance }
        // If the recognizer never sends a final result, use the last partial.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self else { return }
            let text = self.lock.withLock { self.utterance == n ? self.lastPartial : "" }
            if !text.isEmpty { self.recognized(text, final: true, utterance: n) }
        }
    }

    private func recognized(_ text: String, final: Bool, utterance n: Int) {
        let fresh = lock.withLock { () -> Bool in
            guard utterance == n else { return false }
            if final { utterance += 1 } else { lastPartial = text }   // a final result closes the utterance
            return true
        }
        guard fresh else { return }
        emit(.userTranscript(text: text, final: final))
        if final, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { startTurn(userText: text) }
    }

    // MARK: Turns

    private func startTurn(userText: String) {
        let (context, frame) = lock.withLock { () -> (String, Data?) in
            let c = pendingContext.joined(separator: "\n"); pendingContext.removeAll()
            let f = latestFrame; latestFrame = nil
            return (c, f)
        }
        let text = context.isEmpty ? userText : "【新的背景信息】\n\(context)\n\n【用户说】\(userText)"
        let frames = turnFrames
        lock.withLock {
            turn?.cancel()
            turnGeneration += 1
            let g = turnGeneration
            turnActive = true
            turn = Task { [weak self] in
                // An explicit look (or wake keyframe) wins; otherwise attach the screen if it changed.
                var text = text, image = frame
                if image == nil, let tf = await frames.take() {
                    guard !Task.isCancelled else { self?.abandonTurn(g); return }   // barged in during the fetch
                    image = tf.frame.jpeg
                    text = "\(tf.note)\n\(text)"
                    tf.delivered()
                }
                guard !Task.isCancelled else { self?.abandonTurn(g); return }
                await self?.runTurn(text: text, image: image, generation: g)
            }
        }
    }

    /// A turn cancelled before it reached the model: nothing was sent, so only the bookkeeping is undone.
    private func abandonTurn(_ generation: Int) {
        lock.withLock { if turnGeneration == generation { turnActive = false } }
    }

    private func runTurn(text: String, image: Data?, generation: Int) async {
        defer { lock.withLock { if turnGeneration == generation { turnActive = false } } }
        let (sentences, sentenceSink) = AsyncStream<String>.makeStream()
        let speaker = Task { [weak self] in
            for await s in sentences {
                guard let self, !Task.isCancelled else { return }
                for await chunk in self.tts.synthesize(s) {
                    if Task.isCancelled { return }
                    self.emit(.audioOut(chunk.pcm, sampleRate: chunk.sampleRate))
                    let seconds = Double(chunk.pcm.count / 2) / Double(max(chunk.sampleRate, 1))
                    self.lock.withLock { self.speakingUntil = max(self.speakingUntil, Date()) + seconds }
                }
            }
        }
        // A failed model call is said out loud: otherwise the user just hears nothing.
        let sorry = "抱歉，模型那边暂时没有响应，请稍后再试。"
        let stream: AsyncStream<BrainEvent>
        do { stream = try await brain.send(text: text, imageJPEG: image) } catch {
            emit(.error("模型请求失败：\(error)"))
            if !Task.isCancelled { sentenceSink.yield(sorry) }
            sentenceSink.finish()
            await withTaskCancellationHandler { await speaker.value } onCancel: { speaker.cancel() }
            if !Task.isCancelled { emit(.assistantTranscript(text: sorry, final: true)) }
            emit(.assistantTurnDone); return
        }
        var full = "", pending = ""
        var spokeFirst = false
        var failed = false
        // Held until we know whether the reply is the silence token (speech not addressed to the assistant).
        var silent: Bool? = nil
        for await event in stream {
            if Task.isCancelled { break }
            switch event {
            case .textDelta(let d):
                full += d
                if silent == nil {
                    silent = SilenceGate.decide(full)
                    if silent == false { pending = full; emit(.assistantTranscript(text: full, final: false)) }
                } else if silent == false {
                    pending += d
                    emit(.assistantTranscript(text: d, final: false))
                }
                guard silent == false else { continue }
                for s in SentenceCutter.take(&pending, soft: !spokeFirst) { sentenceSink.yield(s); spokeFirst = true }
            case .toolCall(let id, let name, let args):
                // The model went straight to a tool: say a short local filler so the user hears something within
                // ~0.5 s instead of waiting for the tool round trip (was up to 3.6 s to first audio).
                if !spokeFirst, silent != true {
                    let said = pending.trimmingCharacters(in: .whitespacesAndNewlines)
                    if silent == false, !said.isEmpty {
                        sentenceSink.yield(said); pending = ""; spokeFirst = true      // flush a half sentence instead
                    } else if let filler = ToolFiller.phrase(for: name) {
                        sentenceSink.yield(filler); spokeFirst = true
                    }
                }
                emit(.toolCall(callID: id, name: name, argumentsJSON: args))
            case .error(let e):
                emit(.error(e)); failed = true
            case .turnDone:
                break
            }
        }
        if silent == nil, !full.isEmpty {
            silent = SilenceGate.decide(full, final: true)
            if silent == false { pending = full; emit(.assistantTranscript(text: full, final: false)) }
        }
        if silent != false { full = "" }   // silent or empty: nothing to speak or show
        if failed, full.isEmpty, !Task.isCancelled { silent = false; pending = sorry; full = sorry }
        if silent == false, !Task.isCancelled {
            let rest = pending.trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { sentenceSink.yield(rest) }
        }
        sentenceSink.finish()
        await withTaskCancellationHandler { await speaker.value } onCancel: { speaker.cancel() }
        if Task.isCancelled { return }
        if !full.isEmpty { emit(.assistantTranscript(text: full, final: true)) }
        emit(.assistantTurnDone)
    }

    /// Same path as a recognized utterance (the screen is attached the same way), without speech recognition.
    public func sendUserText(_ text: String) async {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        startTurn(userText: text)
    }

    public func sendToolResult(callID: String, outputJSON: String) async {
        await brain.submitToolResult(callID: callID, outputJSON: outputJSON)
    }

    // MARK: Context

    public func sendFrame(_ frame: EncodedFrame) {
        lock.withLock { latestFrame = frame.jpeg }
    }

    public func setTurnFrameSource(_ source: TurnFrameSource?) { turnFrames.setSource(source) }

    public func injectContext(_ pack: ContextPack) async {
        var lines: [String] = []
        if let t = pack.preRollTranscript, !t.isEmpty { lines.append("唤醒前几秒用户说的话：\(t)") }
        if let f = pack.frames.first { lock.withLock { latestFrame = f.jpeg } }
        guard !lines.isEmpty else { return }
        lock.withLock { pendingContext.append(contentsOf: lines) }
    }

    public func injectNotice(_ text: String, priority: NoticePriority) async {
        let idle = lock.withLock { () -> Bool in
            pendingContext.append(text)
            return !turnActive && !vad.inSpeech && Date() >= speakingUntil
        }
        // Normal/urgent notices (finished tasks, fired watches) are spoken right away when nobody is talking,
        // like the realtime providers do; ambient ones only ride along with the next user turn.
        if priority >= .normal, idle {
            startTurn(userText: "（这是一条系统通知，不是用户说的话。用一句话告诉用户。）")
        }
    }

    // MARK: Control

    public func interrupt() {
        let t = lock.withLock { () -> Task<Void, Never>? in
            let t = turn; turn = nil; turnActive = false; speakingUntil = .distantPast; return t
        }
        t?.cancel()
        tts.stop()
        Task { await brain.cancelTurn() }
        emit(.stopPlayback)
    }

    public func close() async {
        let t = lock.withLock { () -> Task<Void, Never>? in connected = false; let t = turn; turn = nil; return t }
        t?.cancel()
        tts.stop()
        stt.cancel()
        await brain.close()
        emit(.disconnected(reason: nil))
        lock.withLock { outputs.continuation }.finish()
    }
}

/// Decides, from the reply's opening text, whether it is the silence token.
enum SilenceGate {
    /// true = silent, false = speak, nil = still ambiguous (a prefix of the token).
    static func decide(_ text: String, final: Bool = false) -> Bool? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = VoiceStyle.silenceToken
        if t.hasPrefix(token) { return true }
        if t.isEmpty { return nil }
        if token.hasPrefix(t) { return final ? false : nil }
        return false
    }
}

/// Spoken before a tool call when the model has not said anything yet. Short, matched to what the tool does.
enum ToolFiller {
    static func phrase(for tool: String) -> String? {
        switch tool {
        case let t where t.contains("look") || t.contains("screen") || t.contains("state"): "我看一下。"
        case let t where t.contains("act") || t.contains("click") || t.contains("type"): "好，我来操作。"
        case let t where t.contains("delegate"): "好，交给后台去做。"
        case let t where t.contains("remember") || t.contains("note"): "好，记下了。"
        case let t where t.contains("cancel") || t.contains("stop"): "好。"
        case let t where t.contains("standby") || t.contains("sleep"): nil
        default: "好的，稍等。"
        }
    }
}
