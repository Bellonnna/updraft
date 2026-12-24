import AVFAudio
import AVFoundation
import Foundation

/// Probe candidates in preference order. Each attempt needs a fresh engine:
/// a failed VoiceProcessingIO initialization can leave the output at 0 Hz.
package enum VoiceProcessingRoute: String, CaseIterable, Sendable {
    case outputFirst, mixerFirst, bothNodes, explicitMixer, hardwarePlayer

    private struct Unavailable: LocalizedError {
        let failures: [String]
        var errorDescription: String? { failures.joined(separator: "；") }
    }

    package static func firstWorking<T>(_ attempt: (Self) throws -> T) throws -> T {
        var failures = [String]()
        for route in allCases {
            do { return try attempt(route) }
            catch is CancellationError { throw CancellationError() }
            catch AudioCaptureError.permission { throw AudioCaptureError.permission }
            catch { failures.append("\(route.rawValue): \(error)") }
        }
        throw Unavailable(failures: failures)
    }

    package func configure(_ engine: AVAudioEngine, input: AVAudioInputNode,
                           checkCancellation: () throws -> Void = {}) throws -> AVAudioFormat {
        switch self {
        case .outputFirst: _ = engine.outputNode
        case .mixerFirst: _ = engine.mainMixerNode
        default: break
        }
        try checkCancellation()
        try input.setVoiceProcessingEnabled(true)
        try checkCancellation()
        if self == .bothNodes {
            try engine.outputNode.setVoiceProcessingEnabled(true)
            try checkCancellation()
        }
        guard input.isVoiceProcessingEnabled else { throw AudioCaptureError.format }
        input.voiceProcessingOtherAudioDuckingConfiguration = .init(
            enableAdvancedDucking: false, duckingLevel: .min)
        switch self {
        case .explicitMixer:
            let output = engine.outputNode
            let format = output.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioCaptureError.format }
            engine.connect(engine.mainMixerNode, to: output, format: format)
        case .hardwarePlayer:
            let format = engine.outputNode.inputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw AudioCaptureError.format }
            return format
        default: break
        }
        return PlaybackConverter.format
    }
}

/// Calls are serialized by AudioCapture. The device owns both sides of the graph.
protocol DuplexAudioDevice: MicrophoneInput {
    var playbackFormat: AVAudioFormat { get }
    func start(voiceProcessing: Bool, receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Double
    func schedule(_ buffer: AVAudioPCMBuffer) throws
    func flush()
}

extension DuplexAudioDevice {
    var playbackFormat: AVAudioFormat { PlaybackConverter.format }

    func start(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Double {
        try start(voiceProcessing: false, receive: receive)
    }
}

final class EngineInput: DuplexAudioDevice, @unchecked Sendable {
    /// The capture graph (and the playback graph too when they share one device).
    private var engine: AVAudioEngine?
    private var tapped: AVAudioInputNode?
    private var player: AVAudioPlayerNode?
    /// The engine the player lives on: `engine` when shared, else an output-only graph on the default output.
    private var playEngine: AVAudioEngine?
    private var playerFormat: AVAudioFormat?
    /// Capture from a non-default microphone (instead of `engine`'s input node).
    private var sessionMic: SessionMicrophone?
    var playbackFormat: AVAudioFormat { playerFormat ?? PlaybackConverter.format }

    func start(voiceProcessing: Bool, receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Double {
        try start(route: voiceProcessing ? .outputFirst : nil, checkCancellation: {}, receive: receive)
    }

    // HAL calls cannot be preempted. If one returns late, don't proceed to
    // enable processing, install a tap, or start a graph that has been retired.
    func start(route: VoiceProcessingRoute?, checkCancellation: () throws -> Void,
               receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Double {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw AudioCaptureError.permission
        }
        // Voice processing must be configured on a stopped graph. Drop any
        // output-only graph, including its outstanding scheduled speech.
        stop()
        try checkCancellation()
        // Bluetooth headset as default input: record from the Mac's mic instead (MicrophoneChoice), without ever
        // opening the headset's. Playback then gets an output-only graph on the default output (`schedule`). Echo
        // cancellation needs input and output on one unit, so it keeps the default devices. If the switch fails,
        // fall back to the default input: call-quality audio beats no microphone.
        if route == nil, let mic = MicrophoneChoice.preferredInput() {
            do {
                let session = try SessionMicrophone(mic, receive: receive)
                sessionMic = session
                try session.start(timeout: 1.2)
                try checkCancellation()
                MicrophoneChoice.noteFailure(nil)
                return session.sampleRate
            } catch is CancellationError {
                stop()
                throw CancellationError()
            } catch {
                MicrophoneChoice.noteFailure("\(error)")
                stop()
                try checkCancellation()
            }
        }
        let engine = AVAudioEngine()
        self.engine = engine
        try checkCancellation()
        let input = engine.inputNode
        try checkCancellation()
        playerFormat = try route?.configure(engine, input: input, checkCancellation: checkCancellation)
        try checkCancellation()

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
        try checkCancellation()
        if route != nil {
            let output = engine.outputNode.outputFormat(forBus: 0)
            guard output.sampleRate > 0, output.channelCount > 0,
                  input.isVoiceProcessingEnabled else { throw AudioCaptureError.format }
        }
        return format.sampleRate
    }

    private func attachPlayer(to engine: AVAudioEngine) {
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
        self.player = player
        playEngine = engine
    }

    func schedule(_ buffer: AVAudioPCMBuffer) throws {
        if playEngine == nil {
            // Output-only graph on the default output. It must never access inputNode, even during teardown.
            attachPlayer(to: AVAudioEngine())
        }
        guard let playEngine, let player else { throw AudioCaptureError.format }
        if !playEngine.isRunning { try playEngine.start() }
        player.scheduleBuffer(buffer)
        if !player.isPlaying { player.play() }
    }

    func flush() {
        player?.stop()
        if let own = playEngine, own !== engine || tapped == nil {
            // An output-only graph is released when speech stops, so the output device can go idle.
            own.stop()
            playEngine = nil
            player = nil
        }
        if tapped == nil {
            engine?.stop()
            engine = nil
            playerFormat = nil
        }
    }

    func stop() {
        sessionMic?.stop()
        sessionMic = nil
        tapped?.removeTap(onBus: 0)
        tapped = nil
        flush()
    }
}
