import AVFAudio
import Foundation
import Speech

public protocol SpeechTranscriber: Sendable {
    /// Check local availability without requesting permission or starting capture.
    func validate() throws
    func transcribe(_ pcm16: Data) async throws -> String
}

public extension SpeechTranscriber {
    func validate() throws {}
}

public enum WakeWordError: LocalizedError {
    case permission, unsupportedLocale(String), invalidPCM, timeout, unsupportedInput

    public var errorDescription: String? {
        switch self {
        case .permission: "请先授予语音识别权限。"
        case .unsupportedLocale(let locale): "设备不支持 \(locale) 本地语音识别。"
        case .invalidPCM: "需要 16 kHz 单声道 PCM16 音频。"
        case .timeout: "本地语音识别超时。"
        case .unsupportedInput: "音频源不支持待机语音分段。"
        }
    }
}

public struct OnDeviceSpeechTranscriber: SpeechTranscriber {
    private let localeIdentifier: String

    public init(localeIdentifier: String = "zh-CN") {
        self.localeIdentifier = localeIdentifier
    }

    private func recognizer() throws -> SFSpeechRecognizer {
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else { throw WakeWordError.permission }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)),
              recognizer.supportsOnDeviceRecognition else {
            throw WakeWordError.unsupportedLocale(localeIdentifier)
        }
        return recognizer
    }

    public func validate() throws { _ = try recognizer() }

    public func transcribe(_ pcm16: Data) async throws -> String {
        try Task.checkCancellation()
        let recognizer = try recognizer()
        guard !pcm16.isEmpty, pcm16.count.isMultiple(of: 2),
              let count = AVAudioFrameCount(exactly: pcm16.count / 2),
              let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                         channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: count),
              let channel = buffer.int16ChannelData?[0] else { throw WakeWordError.invalidPCM }
        buffer.frameLength = count
        pcm16.copyBytes(to: UnsafeMutableRawBufferPointer(start: channel, count: pcm16.count))

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        let (results, sink) = AsyncThrowingStream<String, Error>.makeStream()
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                sink.yield(result.bestTranscription.formattedString)
                sink.finish()
            } else if let error {
                sink.finish(throwing: error)
            }
        }
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            sink.finish(throwing: WakeWordError.timeout)
        }
        defer {
            timeout.cancel()
            task.cancel()
            withExtendedLifetime(recognizer) {}
        }
        request.append(buffer)
        request.endAudio()
        for try await text in results { return text }
        throw CancellationError()
    }
}

public struct WakeHit: Equatable, Sendable {
    public let transcript: String
    public let phrase: String

    public init(transcript: String, phrase: String) {
        self.transcript = transcript
        self.phrase = phrase
    }
}

public actor WakeWordDetector {
    public struct Config: Sendable {
        public var phrases: [String]
        public var localeIdentifier: String
        public var transcriber: (any SpeechTranscriber)?

        public init(phrases: [String] = ["updraft", "嘿 updraft", "小伞", "伞兵"],
                    localeIdentifier: String = "zh-CN", transcriber: (any SpeechTranscriber)? = nil) {
            self.phrases = phrases
            self.localeIdentifier = localeIdentifier
            self.transcriber = transcriber
        }
    }

    private let transcriber: any SpeechTranscriber
    private let phrases: [(original: String, normalized: String)]
    private let now: @Sendable () -> ContinuousClock.Instant
    private var lastHit: ContinuousClock.Instant?

    public init(config: Config = .init(), now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        transcriber = config.transcriber ?? OnDeviceSpeechTranscriber(localeIdentifier: config.localeIdentifier)
        phrases = config.phrases.map { ($0, Self.normalize($0)) }
            .filter { !$0.1.isEmpty }.sorted { $0.1.count > $1.1.count }
        self.now = now
    }

    nonisolated func validate() throws { try transcriber.validate() }

    private static func normalize(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
    }

    private var coolingDown: Bool {
        guard let lastHit else { return false }
        return now() < lastHit.advanced(by: .seconds(3))
    }

    /// Consume one complete VAD segment. Never include its text in logs or the timeline.
    public func detect(_ segment: Data) async throws -> WakeHit? {
        try Task.checkCancellation()
        guard !segment.isEmpty, !phrases.isEmpty, !coolingDown else { return nil }
        let transcript = try await transcriber.transcribe(segment.prefix(Segmenter.limit))
        try Task.checkCancellation()
        let text = Self.normalize(transcript)
        guard !coolingDown, let phrase = phrases.first(where: { text.contains($0.normalized) }) else { return nil }
        lastHit = now()
        return WakeHit(transcript: transcript, phrase: phrase.original)
    }

    /// Runs synchronously on the conversion worker, never the real-time tap.
    /// Start includes the triggering block; end includes the last quiet block.
    struct Segmenter {
        static let limit = 6 * 16_000 * 2
        // Keep exactly fifteen 20 ms blocks. Dropping old blocks also releases
        // their backing storage during hours of continuous standby.
        private static let leadBlocks = 300 / 20
        private var history: [Data] = []
        private var segment: Data?

        mutating func consume(_ pcm: Data, event: VoiceEvent?) -> Data? {
            if event == .speechStart, segment == nil {
                var speech = Data(capacity: Self.limit)
                for block in history { speech.append(block) }
                segment = speech
            }
            if let count = segment?.count, count < Self.limit {
                segment?.append(pcm.prefix(Self.limit - count))
            }
            if history.count == Self.leadBlocks { history.removeFirst() }
            history.append(pcm)
            guard event == .speechEnd else { return nil }
            defer { segment = nil }
            return segment
        }
    }
}

/// Optional capability for capture sources that can pair PCM blocks with VAD
/// boundaries before asynchronous consumers receive them.
protocol WakeSegmentSource: AudioCapturing {
    func setWakeHandler(_ handler: (@Sendable (Data) -> Void)?)
}
