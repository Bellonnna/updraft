import AVFAudio
import CoreGraphics
import Foundation
import RingBuffer
import Synchronization

public enum VoiceEvent: Sendable, Equatable { case speechStart, speechEnd }

public protocol AudioPlayback: Sendable {
    /// Signed little-endian PCM16, one channel. The rate may change between calls.
    func play(_ pcm16: Data, sampleRate: Int)
    func flush()
}

public protocol AudioCapturing: AudioPlayback {
    var voiceProcessingError: Error? { get }
    /// Echo cancellation for the next start (the output route can change while running).
    func setVoiceProcessing(_ on: Bool)
    func start(active: Bool, onAudio: @escaping @Sendable (Data) -> Void,
               onVoice: @escaping @Sendable (VoiceEvent) -> Void) throws
    func setActive(_ active: Bool)
    func stop()
    func snapshot(lastSeconds: Double) -> Data
}

// Existing capture-only adapters can opt into playback independently.
public extension AudioCapturing {
    var voiceProcessingError: Error? { nil }
    func setVoiceProcessing(_ on: Bool) {}
    func play(_ pcm16: Data, sampleRate: Int) {}
    func flush() {}
}

/// Borrowed float PCM, valid only until receive returns. start returns the native sample rate.
public protocol MicrophoneInput: AnyObject, Sendable {
    func start(_ receive: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws -> Double
    func stop()
}

public enum AudioCaptureError: LocalizedError {
    case permission, format, alreadyStarted, deviceTimeout
    public var errorDescription: String? {
        switch self {
        case .permission: "请在「系统设置 → 隐私与安全性 → 麦克风」允许当前应用或终端访问麦克风。"
        case .format: "没有可用的麦克风，或不支持当前采样格式。"
        case .alreadyStarted: "音频采集已启动。"
        case .deviceTimeout: "音频设备启动超时。"
        }
    }
}

/// One tap, one worker. Release/acquire indices transfer ownership of the written region.
/// Producer never calls Dispatch or allocates a data object. Overload drops one input buffer.
private final class MicrophoneFIFO: @unchecked Sendable {
    private let processed: Bool
    private let capacity = 32_768
    private let samples: UnsafeMutablePointer<Float>
    private let head = Atomic<Int>(0)
    private let tail = Atomic<Int>(0)
    // A tap can fire before start returns. Only the winning attempt opens its FIFO.
    private let closed = Atomic<Bool>(true)
    private let writing = Atomic<Bool>(false)

    init(processed: Bool) {
        self.processed = processed
        samples = .allocate(capacity: capacity)
        samples.initialize(repeating: 0, count: capacity)
    }
    deinit { samples.deallocate() }

    func open() { closed.store(false, ordering: .sequentiallyConsistent) }

    func push(_ input: AVAudioPCMBuffer) {
        guard !writing.exchange(true, ordering: .sequentiallyConsistent) else { return }
        defer { writing.store(false, ordering: .sequentiallyConsistent) }
        guard !closed.load(ordering: .sequentiallyConsistent), let planes = input.floatChannelData else { return }
        let start = head.load(ordering: .relaxed)
        let count = Int(input.frameLength)
        guard count <= capacity - (start - tail.load(ordering: .acquiring)) else { return }
        // VoiceProcessingIO delivers processed speech on channel zero. Mixing
        // auxiliary channels back in dilutes it and can reintroduce echo.
        let channels = processed ? min(1, Int(input.format.channelCount)) : Int(input.format.channelCount)
        let stride = input.stride
        guard channels > 0 else { return }
        for i in 0..<count {
            var mixed: Float = 0
            for channel in 0..<channels { mixed += planes[channel][i * stride] }
            samples[(start + i) % capacity] = mixed / Float(channels)
        }
        head.store(start + count, ordering: .releasing)
    }

    func pop(into input: AVAudioPCMBuffer) -> Bool {
        let start = tail.load(ordering: .relaxed)
        let count = min(Int(input.frameCapacity), head.load(ordering: .acquiring) - start)
        guard count > 0, let destination = input.floatChannelData?[0] else { return false }
        input.frameLength = AVAudioFrameCount(count)
        let offset = start % capacity
        let first = min(count, capacity - offset)
        destination.update(from: samples + offset, count: first)
        if first < count { (destination + first).update(from: samples, count: count - first) }
        tail.store(start + count, ordering: .releasing)
        return true
    }

    func close() {
        closed.store(true, ordering: .sequentiallyConsistent)
        // Only the control thread can wait, and only for an in-flight tap copy.
        while writing.load(ordering: .sequentiallyConsistent) { Thread.sleep(forTimeInterval: 0.0001) }
        samples.update(repeating: 0, count: capacity)
        head.store(0, ordering: .relaxed)
        tail.store(0, ordering: .relaxed)
    }
}

/// Converter input block executes synchronously on the worker.
private final class PCMConverter: @unchecked Sendable {
    let source: AVAudioPCMBuffer
    let output: AVAudioPCMBuffer
    private let converter: AVAudioConverter
    private var supplied = false

    init(rate: Double) throws {
        guard (8_000...384_000).contains(rate),
              let from = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let to = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000,
                                     channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: from, to: to),
              let source = AVAudioPCMBuffer(pcmFormat: from, frameCapacity: 4096),
              let output = AVAudioPCMBuffer(pcmFormat: to, frameCapacity: 8448) else {
            throw AudioCaptureError.format
        }
        self.converter = converter
        self.source = source
        self.output = output
        converter.primeMethod = .none
    }

    func convert() -> UnsafeBufferPointer<Int16>? {
        supplied = false
        output.frameLength = 0
        let status = converter.convert(to: output, error: nil) { [self] _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return source
        }
        guard status != .error, let data = output.int16ChannelData?[0] else { return nil }
        return UnsafeBufferPointer(start: data, count: Int(output.frameLength))
    }

    func wipe() {
        converter.reset()
        source.floatChannelData?[0].update(repeating: 0, count: Int(source.frameCapacity))
        output.int16ChannelData?[0].update(repeating: 0, count: Int(output.frameCapacity))
    }
}

/// Three consecutive loud blocks to open, fifteen quiet blocks to close.
private struct EnergyVAD {
    var speaking = false
    var streak = 0
    mutating func detect(_ block: [Int16]) -> VoiceEvent? {
        let meanSquare = block.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(block.count)
        let loud = meanSquare >= (speaking ? 300 * 300 : 600 * 600)
        streak = loud == speaking ? 0 : streak + 1
        guard streak >= (speaking ? 15 : 3) else { return nil }
        streak = 0
        speaking.toggle()
        return speaking ? .speechStart : .speechEnd
    }
}

/// A graph has its own IO queue. Never synchronously enter it from the capture worker.
private final class AudioGraph: @unchecked Sendable {
    let input: any MicrophoneInput
    let output: any DuplexAudioDevice
    let io = DispatchQueue(label: "updraft.audio.device", qos: .userInitiated)
    private let generation = Atomic<UInt64>(0)
    private var converter: PlaybackConverter?

    init(_ input: any MicrophoneInput) {
        self.input = input
        output = (input as? any DuplexAudioDevice) ?? EngineInput()
    }

    func play(_ data: Data, rate: Int) {
        let ticket = generation.load(ordering: .acquiring)
        io.async { [self] in
            guard generation.load(ordering: .acquiring) == ticket else { return }
            if converter == nil { converter = PlaybackConverter(target: output.playbackFormat) }
            guard let converter else { return }
            converter.convert(data, sampleRate: rate) { buffer in
                guard generation.load(ordering: .acquiring) == ticket else { return false }
                do { try output.schedule(buffer); return true }
                catch { return false }
            }
        }
    }

    @discardableResult
    func reset(stopInput: Bool) -> DispatchSemaphore {
        generation.wrappingAdd(1, ordering: .releasing)
        let done = DispatchSemaphore(value: 0)
        io.async { [self] in
            converter = nil
            if stopInput { input.stop() }
            if !stopInput || !(input is any DuplexAudioDevice) { output.flush() }
            done.signal()
        }
        return done
    }
}

/// Two-phase handoff. A stuck driver retains only its attempt, never the recorder.
/// Keep the graph exclusively owned until the worker accepts or abandons it.
private final class AudioStartup: Sendable {
    struct Ready: Sendable {
        let graph: AudioGraph
        let fifo: MicrophoneFIFO
        let converter: PCMConverter
    }
    let result = Mutex<Result<Ready, Error>?>(nil)
    let processingError = Mutex<Error?>(nil)
    let ready = DispatchSemaphore(value: 0)
    private let cancelled = Atomic<Bool>(false)
    private let decision = DispatchSemaphore(value: 0)

    func cancel() {
        cancelled.store(true, ordering: .releasing)
        ready.signal()
        decision.signal()
    }

    func accept() { decision.signal() }

    func run(_ graph: AudioGraph, processed: Bool) {
        graph.io.sync {
            guard !cancelled.load(ordering: .acquiring) else { return }
            do {
                let opened: Ready
                if processed, graph.input is any DuplexAudioDevice {
                    do {
                        if graph.input is EngineInput {
                            opened = try VoiceProcessingRoute.firstWorking { route in
                                try open(graph, processed: true, route: route)
                            }
                        } else {
                            opened = try open(graph, processed: true)
                        }
                    }
                    catch AudioCaptureError.permission { throw AudioCaptureError.permission }
                    catch {
                        processingError.withLock { $0 = error }
                        graph.input.stop()
                        guard !cancelled.load(ordering: .acquiring) else { return }
                        opened = try open(graph, processed: false)
                    }
                } else {
                    opened = try open(graph, processed: false)
                }
                result.withLock { $0 = .success(opened) }
                ready.signal()
                decision.wait()
                if cancelled.load(ordering: .acquiring) { graph.input.stop() }
            } catch {
                result.withLock { $0 = .failure(error) }
                ready.signal()
                graph.input.stop()
            }
        }
    }

    private func open(_ graph: AudioGraph, processed: Bool, route: VoiceProcessingRoute? = nil) throws -> Ready {
        guard !cancelled.load(ordering: .acquiring) else { throw CancellationError() }
        let fifo = MicrophoneFIFO(processed: processed)
        let rate: Double
        if let engine = graph.input as? EngineInput {
            rate = try engine.start(route: route, checkCancellation: {
                if cancelled.load(ordering: .acquiring) { throw CancellationError() }
            }) { fifo.push($0) }
        } else if let device = graph.input as? any DuplexAudioDevice {
            rate = try device.start(voiceProcessing: processed) { fifo.push($0) }
        } else {
            rate = try graph.input.start { fifo.push($0) }
        }
        guard !cancelled.load(ordering: .acquiring) else { throw CancellationError() }
        return try Ready(graph: graph, fifo: fifo, converter: PCMConverter(rate: rate))
    }
}

/// The worker owns microphone conversion and VAD, never the CoreAudio device.
public final class AudioCapture: AudioCapturing, WakeSegmentSource, @unchecked Sendable {
    private let makeGraph: @Sendable () -> AudioGraph
    private let fixedGraph: AudioGraph?
    private let isScreenLocked: @Sendable () -> Bool
    private let deviceTimeout: TimeInterval
    private var opening: AudioStartup?
    private var graph: AudioGraph?
    // Bound abandoned HAL threads while still permitting an independent retry.
    private let startupSlots = DispatchSemaphore(value: 2)
    private var voiceProcessing: Bool
    public func setVoiceProcessing(_ on: Bool) { serialized { voiceProcessing = on } }
    private var processingError: Error?
    public private(set) var voiceProcessingError: Error? {
        get { serialized { processingError } }
        set { serialized { processingError = newValue } }
    }
    private let ring: PCMRing
    private let worker = DispatchQueue(label: "updraft.microphone", qos: .userInitiated)
    private let workerKey = DispatchSpecificKey<Bool>()
    private var fifo: MicrophoneFIFO?
    private var timer: DispatchSourceTimer?
    private var converter: PCMConverter?
    private var active = false
    private var draining = false
    private var block = [Int16](repeating: 0, count: 320)
    private var index = 0
    private var vad = EnergyVAD()
    private var segmenter = WakeWordDetector.Segmenter()
    private var wakeHandler: (@Sendable (Data) -> Void)?
    private var audio: (@Sendable (Data) -> Void)?
    private var voice: (@Sendable (VoiceEvent) -> Void)?
    private let audioStream = MediaStream<Data>(capacity: 10)
    private let voiceStream = MediaStream<VoiceEvent>(capacity: 4)

    public init(input: (any MicrophoneInput)? = nil, seconds: Double = 10, voiceProcessing: Bool = true,
                deviceTimeout: Duration = .seconds(3),
                isScreenLocked: (@Sendable () -> Bool)? = nil,
                inputFactory: (@Sendable () -> any MicrophoneInput)? = nil) {
        if let input {
            let fixed = AudioGraph(input)
            makeGraph = { fixed }
            fixedGraph = fixed
        } else {
            fixedGraph = nil
            makeGraph = { AudioGraph(inputFactory?() ?? EngineInput()) }
        }
        let parts = deviceTimeout.components
        self.deviceTimeout = max(0, Double(parts.seconds) + Double(parts.attoseconds) / 1e18)
        self.isScreenLocked = isScreenLocked ?? {
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            return session?["CGSSessionScreenIsLocked"] as? Bool == true
        }
        self.voiceProcessing = voiceProcessing
        ring = PCMRing(seconds: seconds)
        worker.setSpecific(key: workerKey, value: true)
    }

    private func serialized<T>(_ body: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: workerKey) == true { return try body() }
        return try worker.sync(execute: body)
    }

    public func start(active: Bool, onAudio: @escaping @Sendable (Data) -> Void = { _ in },
                      onVoice: @escaping @Sendable (VoiceEvent) -> Void = { _ in }) throws {
        let deadline = DispatchTime.now() + deviceTimeout
        let attempt = AudioStartup()
        let processing = serialized { voiceProcessing }
        try serialized {
            guard fifo == nil, opening == nil else { throw AudioCaptureError.alreadyStarted }
            processingError = nil
            guard startupSlots.wait(timeout: .now()) == .success else { throw AudioCaptureError.deviceTimeout }
            opening = attempt
            graph?.reset(stopInput: false)
            graph = nil
        }
        Thread.detachNewThread { [makeGraph, isScreenLocked, startupSlots] in
            defer { startupSlots.signal() }
            Thread.current.name = "updraft.audio.start"
            attempt.run(makeGraph(), processed: processing && !isScreenLocked())
        }
        let status = attempt.ready.wait(timeout: deadline)
        try serialized {
            guard opening === attempt else { throw CancellationError() }
            opening = nil
            processingError = attempt.processingError.withLock { $0 }
            guard status == .success, let result = attempt.result.withLock({ $0 }) else {
                attempt.cancel()
                throw AudioCaptureError.deviceTimeout
            }
            let opened = try result.get()
            if graph !== opened.graph { graph?.reset(stopInput: false) }
            graph = opened.graph
            fifo = opened.fifo
            converter = opened.converter
            self.active = active
            audio = onAudio
            voice = onVoice
            opened.fifo.open()
            attempt.accept()
            let timer = DispatchSource.makeTimerSource(queue: worker)
            timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
            timer.setEventHandler { [weak self] in self?.drain() }
            self.timer = timer
            timer.resume()
        }
    }

    public func play(_ pcm16: Data, sampleRate: Int) {
        serialized {
            if graph == nil { graph = fixedGraph ?? AudioGraph(EngineInput()) }
            graph?.play(pcm16, rate: sampleRate)
        }
    }

    public func flush() {
        let done = serialized { graph?.reset(stopInput: false) }
        // Preserve immediate flush on healthy devices, but never wait on the tap worker.
        if DispatchQueue.getSpecific(key: workerKey) == nil {
            _ = done?.wait(timeout: .now() + .milliseconds(15))
        }
    }

    private func drain() {
        // Voice callbacks can activate recording synchronously. Do not re-enter
        // the converter or send the pre-wake block as live audio in that case.
        guard !draining, let fifo, let converter else { return }
        draining = true
        defer { draining = false }
        let startedActive = active
        // At most one FIFO's worth per tick, even if the input outpaces us.
        for _ in 0..<8 {
            guard self.fifo === fifo, fifo.pop(into: converter.source) else { return }
            guard let pcm = converter.convert() else { continue }
            ring.write(pcm)
            for sample in pcm {
                block[index] = sample
                index += 1
                guard index == block.count else { continue }
                index = 0
                let event = vad.detect(block)
                if !startedActive, !active, let wakeHandler {
                    let pcm = block.withUnsafeBytes { Data($0) }
                    if let segment = segmenter.consume(pcm, event: event) { wakeHandler(segment) }
                }
                if let event {
                    voiceStream.yield(event)
                    voice?(event)
                    guard self.fifo === fifo else { return }
                }
                if startedActive && active {
                    let chunk = block.withUnsafeBytes { Data($0) }
                    audioStream.yield(chunk)
                    audio?(chunk)
                    guard self.fifo === fifo else { return }
                }
            }
        }
    }

    func setWakeHandler(_ handler: (@Sendable (Data) -> Void)?) {
        serialized {
            wakeHandler = handler
            segmenter = .init()
        }
    }

    public func setActive(_ active: Bool) {
        serialized {
            guard self.active != active else { return }
            if active { drain() }
            else { audioStream.clear() }
            index = 0
            segmenter = .init()
            self.active = active
        }
    }

    public func snapshot(lastSeconds: Double = 10) -> Data { ring.snapshot(lastSeconds: lastSeconds) }

    public func micStream() -> AsyncStream<Data> { audioStream.stream() }
    public func voiceEvents() -> AsyncStream<VoiceEvent> { voiceStream.stream() }

    public func stop() {
        serialized {
            opening?.cancel()
            opening = nil
            graph?.reset(stopInput: fifo != nil)
            graph = nil
            timer?.cancel()
            timer = nil
            fifo?.close()
            fifo = nil
            ring.wipe()
            converter?.wipe()
            converter = nil
            block.withUnsafeMutableBufferPointer { $0.update(repeating: 0) }
            index = 0
            vad = EnergyVAD()
            segmenter = .init()
            wakeHandler = nil
            audio = nil
            voice = nil
            audioStream.finish()
            voiceStream.finish()
        }
    }

    deinit { stop() }
}
