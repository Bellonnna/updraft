import AVFAudio
import AVFoundation
import Foundation

/// Calls are serialized by AudioCapture. The device owns both sides of the graph.
protocol DuplexAudioDevice: MicrophoneInput {
    func start(voiceProcessing: Bool, receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Double
    func schedule(_ buffer: AVAudioPCMBuffer) throws
    func flush()
}

extension DuplexAudioDevice {
    func start(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Double {
        try start(voiceProcessing: false, receive: receive)
    }
}

final class EngineInput: DuplexAudioDevice, @unchecked Sendable {
    private var engine: AVAudioEngine?
    private var tapped: AVAudioInputNode?
    private var player: AVAudioPlayerNode?

    func start(voiceProcessing: Bool, receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Double {
        try start(voiceProcessing: voiceProcessing, checkCancellation: {}, receive: receive)
    }

    // HAL calls cannot be preempted. If one returns late, don't proceed to
    // enable processing, install a tap, or start a graph that has been retired.
    func start(voiceProcessing: Bool, checkCancellation: () throws -> Void,
               receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Double {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw AudioCaptureError.permission
        }
        // Voice processing must be configured on a stopped graph. Drop any
        // output-only graph, including its outstanding scheduled speech.
        stop()
        try checkCancellation()
        let engine = AVAudioEngine()
        self.engine = engine
        try checkCancellation()
        let input = engine.inputNode
        try checkCancellation()
        if voiceProcessing {
            try input.setVoiceProcessingEnabled(true)
            try checkCancellation()
            guard input.isVoiceProcessingEnabled else { throw AudioCaptureError.format }
            // The public API has no "off" level. Disable adaptive ducking and
            // request the least attenuation supported by VoiceProcessingIO.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                enableAdvancedDucking: false, duckingLevel: .min)
        }

        attachPlayer(to: engine)
        // Enabling VoiceProcessingIO can change both the sample rate and channel layout.
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0, format.commonFormat == .pcmFormatFloat32 else {
            throw AudioCaptureError.format
        }
        try checkCancellation()
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in receive(buffer) }
        tapped = input
        try checkCancellation()
        try engine.start()
        return format.sampleRate
    }

    private func attachPlayer(to engine: AVAudioEngine) {
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: PlaybackConverter.format)
        self.player = player
    }

    func schedule(_ buffer: AVAudioPCMBuffer) throws {
        if engine == nil {
            // Off mode must never access inputNode, even during teardown.
            let outputOnly = AVAudioEngine()
            attachPlayer(to: outputOnly)
            engine = outputOnly
        }
        guard let engine, let player else { throw AudioCaptureError.format }
        if !engine.isRunning { try engine.start() }
        player.scheduleBuffer(buffer)
        if !player.isPlaying { player.play() }
    }

    func flush() {
        player?.stop()
        if tapped == nil {
            engine?.stop()
            player = nil
            engine = nil
        }
    }

    func stop() {
        tapped?.removeTap(onBus: 0)
        tapped = nil
        flush()
    }
}
