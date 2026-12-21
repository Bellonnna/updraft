import AVFAudio
import Foundation

/// Confined to the playback worker. A stable player format keeps source-rate
/// changes independent of the running microphone and voice processing graph.
final class PlaybackConverter {
    static let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
    private let target: AVAudioFormat
    private var converter: AVAudioConverter?

    init(target: AVAudioFormat = PlaybackConverter.format) {
        self.target = target
    }

    /// AVAudioConverter invokes the input block synchronously. Each invocation
    /// consumes at most the requested frames, even for a multi-second payload.
    private final class Input: @unchecked Sendable {
        let bytes: Data
        let buffer: AVAudioPCMBuffer
        var offset = 0

        init?(_ bytes: Data, format: AVAudioFormat) {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { return nil }
            self.bytes = bytes
            self.buffer = buffer
        }

        func read(_ requested: AVAudioPacketCount) -> AVAudioPCMBuffer? {
            let frames = min(Int(requested), Int(buffer.frameCapacity), (bytes.count - offset) / 2)
            guard frames > 0, let dst = buffer.int16ChannelData?[0] else { return nil }
            buffer.frameLength = AVAudioFrameCount(frames)
            // macOS PCM16 is native little-endian. Copy bytes instead of binding
            // an incoming Data slice to a potentially unaligned Int16 pointer.
            bytes.withUnsafeBytes { raw in
                UnsafeMutableRawPointer(dst).copyMemory(from: raw.baseAddress! + offset, byteCount: frames * 2)
            }
            offset += frames * 2
            return buffer
        }
    }

    func convert(_ pcm16: Data, sampleRate: Int, emit: (AVAudioPCMBuffer) -> Bool) {
        guard !pcm16.isEmpty, pcm16.count.isMultiple(of: 2), (8_000...384_000).contains(sampleRate) else { return }
        if converter?.inputFormat.sampleRate != Double(sampleRate) {
            // With primeMethod .none the previous pump has already emitted the
            // audio through inputRanDry. Signalling endOfStream here appends
            // filter padding on every rate change (audible gaps between clips).
            guard let source = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(sampleRate),
                                             channels: 1, interleaved: false) else { return }
            converter = AVAudioConverter(from: source, to: target)
            converter?.primeMethod = .none
        }
        guard let converter, let input = Input(pcm16, format: converter.inputFormat) else { return }
        if !pump(converter, input: input, emit: emit) { self.converter = nil }
    }

    private func pump(_ converter: AVAudioConverter, input: Input, emit: (AVAudioPCMBuffer) -> Bool) -> Bool {
        while true {
            // The player retains scheduled buffers. Give it a fresh one for
            // each 20 ms quantum and check for interruption between quanta.
            let frames = AVAudioFrameCount(max(1, target.sampleRate / 50))
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: frames) else { return false }
            let status = converter.convert(to: output, error: nil) { count, status in
                if let buffer = input.read(count) {
                    status.pointee = .haveData
                    return buffer
                }
                // Keep fractional phase and filter history across packets.
                status.pointee = .noDataNow
                return nil
            }
            guard status != .error else { return false }
            if output.frameLength > 0, !emit(output) { return false }
            if status != .haveData || output.frameLength == 0 { return true }
        }
    }
}
