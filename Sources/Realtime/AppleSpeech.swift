import AVFoundation
import Foundation
import Speech

/// On-device speech recognition (SFSpeechRecognizer). Falls back to Apple's server only if the
/// locale has no on-device model and `allowServer` is true.
public final class AppleSpeechToText: SpeechToText, @unchecked Sendable {
    private let recognizer: SFSpeechRecognizer?
    private let allowServer: Bool
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false)!

    public init(locale: Locale = Locale(identifier: "zh-CN"), allowServer: Bool = false) {
        recognizer = SFSpeechRecognizer(locale: locale)
        self.allowServer = allowServer
    }

    public var isOnDevice: Bool { recognizer?.supportsOnDeviceRecognition ?? false }

    public func begin(onResult: @escaping @Sendable (String, Bool) -> Void) throws {
        cancel()
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw SpeechError("没有语音识别权限（系统设置 → 隐私与安全性 → 语音识别）")
        }
        guard let r = recognizer, r.isAvailable else { throw SpeechError("语音识别当前不可用") }
        guard r.supportsOnDeviceRecognition || allowServer else { throw SpeechError("这个语言没有本机识别模型") }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = r.supportsOnDeviceRecognition
        req.addsPunctuation = true
        req.taskHint = .dictation
        var finished = false
        let t = r.recognitionTask(with: req) { result, error in
            if let result {
                if finished { return }
                if result.isFinal { finished = true }
                onResult(result.bestTranscription.formattedString, result.isFinal)
            } else if error != nil, !finished {
                finished = true
                onResult("", true)   // nothing recognized; the provider ignores empty finals
            }
        }
        lock.withLock { request = req; task = t }
    }

    public func append(_ pcm16k: Data) {
        guard let req = lock.withLock({ request }) else { return }
        let n = pcm16k.count / 2
        guard n > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(n)) else { return }
        buf.frameLength = AVAudioFrameCount(n)
        pcm16k.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            let dst = buf.floatChannelData![0]
            for i in 0..<n { dst[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        req.append(buf)
    }

    public func end() { lock.withLock { request }?.endAudio() }

    public func cancel() {
        let t = lock.withLock { () -> SFSpeechRecognitionTask? in
            let t = task; task = nil; request = nil; return t
        }
        t?.cancel()
    }
}

/// System speech synthesis rendered to PCM (so it goes through the app's player and barge-in path).
public final class AppleTextToSpeech: TextToSpeech, @unchecked Sendable {
    private let synth = AVSpeechSynthesizer()
    private let voice: AVSpeechSynthesisVoice?
    private let rate: Float
    private let lock = NSLock()
    private var open: [UUID: AsyncStream<(pcm: Data, sampleRate: Int)>.Continuation] = [:]

    /// Picks the best installed voice for the language (premium > enhanced > default).
    public init(language: String = "zh-CN", rate: Float = AVSpeechUtteranceDefaultSpeechRate * 1.08) {
        let candidates = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == language }
        // Settings → 语音 → 朗读声音 stores an identifier; empty means "best installed voice".
        let chosen = UserDefaults.standard.string(forKey: "voiceIdentifier").flatMap { $0.isEmpty ? nil : AVSpeechSynthesisVoice(identifier: $0) }
        voice = chosen ?? candidates.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: language)
        self.rate = rate
    }

    public var voiceName: String { voice?.name ?? "默认" }

    public func synthesize(_ text: String) -> AsyncStream<(pcm: Data, sampleRate: Int)> {
        let (stream, cont) = AsyncStream<(pcm: Data, sampleRate: Int)>.makeStream()
        let key = UUID()
        lock.withLock { open[key] = cont }
        cont.onTermination = { [weak self] _ in _ = self?.lock.withLock { self?.open.removeValue(forKey: key) } }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = rate
        // `[self]`: the synthesizer must outlive the write even if the caller dropped us (e.g. `AppleTextToSpeech().synthesize`);
        // AVSpeechSynthesizer releases this block once the last buffer is delivered, which breaks the cycle.
        synth.write(utterance) { [self] buffer in
            _ = self
            guard let pcm = buffer as? AVAudioPCMBuffer, pcm.frameLength > 0 else { cont.finish(); return }
            cont.yield((Self.int16(pcm), Int(pcm.format.sampleRate)))
        }
        return stream
    }

    public func stop() {
        synth.stopSpeaking(at: .immediate)
        let conts = lock.withLock { () -> [AsyncStream<(pcm: Data, sampleRate: Int)>.Continuation] in
            let c = Array(open.values); open.removeAll(); return c
        }
        for c in conts { c.finish() }
    }

    static func int16(_ b: AVAudioPCMBuffer) -> Data {
        let n = Int(b.frameLength)
        var out = Data(count: n * 2)
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to: Int16.self)
            if let f = b.floatChannelData?[0] {
                for i in 0..<n { dst[i] = Int16(max(-1, min(1, f[i])) * 32767).littleEndian }
            } else if let s = b.int16ChannelData?[0] {
                for i in 0..<n { dst[i] = s[i].littleEndian }
            } else if let s = b.int32ChannelData?[0] {
                for i in 0..<n { dst[i] = Int16(truncatingIfNeeded: s[i] >> 16).littleEndian }
            }
        }
        return out
    }
}

public struct SpeechError: Error, CustomStringConvertible, LocalizedError {
    public let description: String
    public init(_ d: String) { description = d }
    public var errorDescription: String? { description }
}
