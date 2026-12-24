import Foundation
import Synchronization
import Interaction
import Realtime
import UpdraftCore

/// Append-only app log at ~/Library/Logs/Updraft/<name>.log (0600).
final class AppLog: @unchecked Sendable {
    private let handle: FileHandle?
    private let lock = NSLock()
    private let started = Date()

    init(name: String, truncate: Bool) {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Updraft")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(name).log")
        if truncate || !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
    }

    func write(_ s: String) {
        let t = String(format: "%7.2fs ", Date().timeIntervalSince(started))
        lock.withLock { handle?.write(Data((t + s + "\n").utf8)) }
    }
}

/// Counts finished assistant turns (the synthetic mic waits on it).
final class TurnCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.withLock { n } }
    func bump() { lock.withLock { n += 1 } }
}

/// Tees every provider event and call into the self-test log.
final class LoggingProvider: RealtimeProvider, @unchecked Sendable {
    let base: any RealtimeProvider
    let log: AppLog
    let turns = TurnCounter()
    /// false: only latency, tool names and errors (normal use); true: every event (self-test).
    let verbose: Bool
    var id: String { base.id }
    var acceptsFasterThanRealtimeAudio: Bool { base.acceptsFasterThanRealtimeAudio }
    var wantsLiveVideo: Bool { base.wantsLiveVideo }
    var maxVideoFPS: Int { base.maxVideoFPS }
    var allowsSpeculativeConnect: Bool { base.allowsSpeculativeConnect }

    init(base: any RealtimeProvider, log: AppLog, verbose: Bool = true) {
        self.base = base; self.log = log; self.verbose = verbose
    }

    var events: AsyncStream<RealtimeEvent> {
        let upstream = base.events
        let log = self.log, turns = self.turns, verbose = self.verbose
        return AsyncStream { cont in
            let t = Task {
                var audioBytes = 0
                // Latency: user stopped speaking → final transcript → first reply audio.
                var stoppedAt: Date?, transcriptAt: Date?, firstAudioLogged = true
                func ms(_ d: Date?) -> String { d.map { "\(Int(Date().timeIntervalSince($0) * 1000))ms" } ?? "?" }
                for await e in upstream {
                    switch e {
                    case .userStoppedSpeaking:
                        stoppedAt = Date()
                        if verbose { log.write("事件 userStoppedSpeaking") }
                    case .userTranscript(let text, true):
                        transcriptAt = Date(); firstAudioLogged = false
                        log.write(verbose ? "事件 \(String(describing: e).prefix(300))"
                                          : "用户说完→转写 \(ms(stoppedAt))（\(text.count) 字）")
                    case .audioOut(let d, _):
                        audioBytes += d.count
                        if !firstAudioLogged {
                            firstAudioLogged = true
                            log.write("延迟：用户说完→首音 \(ms(stoppedAt))，转写→首音 \(ms(transcriptAt))")
                        }
                    case .assistantTranscript(_, false), .userTranscript(_, false): break
                    case .assistantTurnDone:
                        if verbose { log.write("事件 assistantTurnDone（本轮合成音频 \(audioBytes / 1000) KB）") }
                        audioBytes = 0; stoppedAt = nil
                        turns.bump()
                    case .toolCall(_, let name, _) where !verbose: log.write("工具 \(name)")
                    case .error, .disconnected: log.write("事件 \(String(describing: e).prefix(300))")
                    default: if verbose { log.write("事件 \(String(describing: e).prefix(300))") }
                    }
                    cont.yield(e)
                }
                cont.finish()
            }
            cont.onTermination = { _ in t.cancel() }
        }
    }

    func connect(_ config: RealtimeSessionConfig) async throws {
        log.write("connect：\(config.tools.count) 个工具 [\(config.tools.map(\.name).joined(separator: ", "))]")
        do {
            try await base.connect(config)
            let n = ConnectionUsage.record(base.id)
            let limit = ConnectionUsage.limit(base.id).map { "/\($0)" } ?? ""
            log.write("connect 成功（今天第 \(n)\(limit) 次）")
        } catch { log.write("connect 失败：\(error)"); throw error }
    }
    func sendAudio(_ pcm16k: Data) {
        uplink.withLock { $0 += pcm16k.count }
        base.sendAudio(pcm16k)
    }
    /// Microphone bytes sent to the model (the typed self-test checks that it stays 0).
    let uplink = Mutex(0)
    func sendUserText(_ text: String) async {
        log.write(verbose ? "sendUserText \(text.prefix(200))" : "打字输入 \(text.count) 字")
        await base.sendUserText(text)
    }
    func sendFrame(_ frame: EncodedFrame) {
        if verbose { log.write("sendFrame \(frame.pixelWidth)×\(frame.pixelHeight) jpeg=\(frame.jpeg.count / 1000)KB")
        }
        base.sendFrame(frame)
    }
    func injectContext(_ pack: ContextPack) async {
        if verbose { log.write("injectContext frames=\(pack.frames.count) preRoll=\((pack.preRollAudio?.count ?? 0) / 32)ms") }
        await base.injectContext(pack)
    }
    func injectNotice(_ text: String, priority: NoticePriority) async {
        if verbose { log.write("injectNotice[\(priority)] \(text.prefix(200))") }
        await base.injectNotice(text, priority: priority)
    }
    func sendToolResult(callID: String, outputJSON: String) async {
        if verbose || outputJSON.contains("\"error\"") { log.write("toolResult \(callID) \(outputJSON.prefix(300))") }
        await base.sendToolResult(callID: callID, outputJSON: outputJSON)
    }
    func interrupt() { log.write("interrupt（插话打断）"); base.interrupt() }
    func close() async { log.write("close"); await base.close() }
    func setTurnFrameSource(_ source: TurnFrameSource?) { base.setTurnFrameSource(source) }
}

/// A microphone that "speaks" scripted phrases with system TTS, waiting for each reply.
/// Playback is muted (counted only), so a night-time self-test makes no sound.
final class SyntheticMic: AudioIO, @unchecked Sendable {
    let phrases: [String]
    let log: AppLog
    let turns: TurnCounter
    let done = AsyncStream<Void>.makeStream()
    /// The script plays once; later streams (after a re-wake) carry room tone only.
    private let played = NSLock()
    private var scriptUsed = false

    init(phrases: [String], log: AppLog, turns: TurnCounter) {
        self.phrases = phrases; self.log = log; self.turns = turns
    }

    func micStream() -> AsyncStream<Data> {
        let first = played.withLock { () -> Bool in defer { scriptUsed = true }; return !scriptUsed }
        let phrases = first ? self.phrases : [], log = self.log, turns = self.turns, done = self.done.continuation
        return AsyncStream { cont in
            let t = Task {
                let tts = AppleTextToSpeech()
                let silence = Data(count: 640)
                for phrase in phrases {
                    // "<pause 3>" in the script: 3 s of room tone (lets quiet-time work such as session rotation run).
                    if phrase.hasPrefix("<pause"), let n = Double(phrase.dropFirst(6).dropLast().trimmingCharacters(in: .whitespaces)) {
                        log.write("——— 停顿 \(n) 秒")
                        let end = Date().addingTimeInterval(n)
                        while Date() < end, !Task.isCancelled { cont.yield(silence); try? await Task.sleep(nanoseconds: 20_000_000) }
                        continue
                    }
                    let speech = await Self.render(phrase, tts)
                    for _ in 0..<25 { cont.yield(silence); try? await Task.sleep(nanoseconds: 20_000_000) }
                    log.write("——— 合成麦克风说：「\(phrase)」")
                    let before = turns.value
                    var i = 0
                    while i < speech.count, !Task.isCancelled {
                        cont.yield(speech.subdata(in: i..<min(i + 640, speech.count))); i += 640
                        try? await Task.sleep(nanoseconds: 20_000_000)
                    }
                    // Keep sending room tone until the assistant finishes (or 25 s).
                    let deadline = Date().addingTimeInterval(25)
                    while turns.value == before, Date() < deadline, !Task.isCancelled {
                        cont.yield(silence)
                        try? await Task.sleep(nanoseconds: 20_000_000)
                    }
                    if turns.value == before { log.write("（25 秒内没有回答）") }
                    if Task.isCancelled { break }
                }
                if first { log.write("——— 脚本结束"); done.yield(()); done.finish() }
                // Keep the line open with room tone so background-task notices can still be spoken.
                while !Task.isCancelled {
                    cont.yield(silence)
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                cont.finish()
            }
            cont.onTermination = { _ in t.cancel() }
        }
    }

    /// Reply audio chunks the controller chose to play (muted: counted only).
    let playedChunks = Mutex(0)
    func play(_ pcm: Data, sampleRate: Int) { playedChunks.withLock { $0 += 1 } }
    func flushPlayback() { log.write("flushPlayback") }

    static func render(_ text: String, _ tts: AppleTextToSpeech) async -> Data {
        var samples: [Int16] = []
        var rate = 22050
        for await chunk in tts.synthesize(text) {
            rate = chunk.sampleRate
            chunk.pcm.withUnsafeBytes { samples.append(contentsOf: $0.bindMemory(to: Int16.self)) }
        }
        guard !samples.isEmpty else { return Data() }
        let ratio = Double(rate) / 16000
        let n = Int(Double(samples.count) / ratio)
        var out = Data(count: n * 2)
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            for i in 0..<n {
                let x = Double(i) * ratio, j = Int(x), f = x - Double(j)
                let a = Double(samples[min(j, samples.count - 1)]), b = Double(samples[min(j + 1, samples.count - 1)])
                dst[i] = Int16(a + (b - a) * f)
            }
        }
        return out
    }
}
