import Foundation
import Geometry
import RingBuffer
import Synchronization
import UpdraftCore

/// The producer queues never hop through the main actor. Session IDs fence
/// callbacks from stopped sources, including a JPEG still encoding at pause.
private final class RecordingBuffers: Sendable {
    private struct State {
        var id: UUID?
        var active = false
    }
    private let state = Mutex(State())
    let frames: FrameRing<CapturedFrame>
    let timeline = TimelineRing<TimelineEvent>()
    let video = MediaStream<CapturedFrame>(capacity: 2)
    let audio = MediaStream<Data>(capacity: 25)
    let voice = MediaStream<VoiceEvent>(capacity: 8)

    init(seconds: Double, threshold: Double) {
        frames = FrameRing(seconds: seconds, threshold: threshold)
    }

    func begin(_ id: UUID, active: Bool) {
        state.withLock { $0 = State(id: id, active: active) }
    }

    func setActive(_ active: Bool) {
        state.withLock {
            $0.active = active
            if !active {
                video.clear()
                audio.clear()
            }
        }
    }

    func receive(_ captured: CapturedFrame, id: UUID) {
        state.withLock {
            guard $0.id == id else { return }
            frames.append(captured, at: captured.frame.capturedAt, gray: captured.gray)
            if $0.active { video.yield(captured) }
        }
    }

    func receive(_ block: Data, id: UUID) {
        state.withLock { if $0.id == id && $0.active { audio.yield(block) } }
    }

    func receive(_ event: VoiceEvent, id: UUID) {
        state.withLock {
            guard $0.id == id else { return }
            let detail = event == .speechStart ? "speechStart" : "speechEnd"
            let now = Date()
            timeline.append(.init(kind: .userSpeech, at: now, detail: detail), at: now)
            voice.yield(event)
        }
    }

    func receive(_ event: TimelineEvent, id: UUID) {
        state.withLock { if $0.id == id { timeline.append(event, at: event.at) } }
    }

    func wipe() {
        state.withLock { $0 = State() }
        frames.wipe()
        timeline.wipe()
        audio.finish()
        video.finish()
        voice.finish()
    }
}

@MainActor
public final class PreRollRecorder {
    public private(set) var mode: InteractionMode = .off
    private let audio: any AudioCapturing
    private let screen: any ScreenCapturing
    private let windowSource: any WindowCaptureSource
    private let displayLayout: @Sendable () throws -> DisplayLayout
    private let renderer = VisionRenderer()
    private let monitor: any TimelineMonitoring
    private let excluding: Set<String>
    private let buffers: RecordingBuffers
    private let seconds: Double
    private var id: UUID?
    private var changing = false
    private var shutdown: Task<Void, Never>?
    private let detector: WakeWordDetector?
    private let hits = MediaStream<WakeHit>(capacity: 1)
    private var detection: Task<Void, Never>?
    private var pendingTranscript: String?
    /// Why local wake words are off (permission, locale), if they were requested.
    public private(set) var wakeWordError: Error?

    public init(excluding: Set<String> = SafetyGate().deniedApps,
                seconds: Double = 10, changeThreshold: Double = 0.06,
                audio: (any AudioCapturing)? = nil, screen: (any ScreenCapturing)? = nil,
                monitor: any TimelineMonitoring = TimelineMonitor(),
                wakeWords: WakeWordDetector.Config? = nil,
                windowSource: (any WindowCaptureSource)? = nil,
                layout: @escaping @Sendable () throws -> DisplayLayout = { try DisplayLayout.current() }) {
        self.audio = audio ?? AudioCapture(seconds: seconds)
        self.displayLayout = layout
        self.screen = screen ?? ScreenCapture(layout: layout)
        self.windowSource = windowSource ?? KitWindowSource()
        self.monitor = monitor
        self.excluding = excluding
        self.seconds = seconds
        detector = wakeWords.map { WakeWordDetector(config: $0) }
        buffers = RecordingBuffers(seconds: seconds, threshold: changeThreshold)
    }

    public func start(mode requested: InteractionMode) async throws {
        if requested == .off { await stop(); return }
        guard !changing else { throw RecorderError.transitionInProgress }
        if mode == requested { return }
        changing = true
        defer { changing = false }
        let active = requested == .active
        let isNew = id == nil
        let session = id ?? UUID()
        id = session
        do {
            var wakeReady = false
            if active {
                stopDetection()
            } else if let detector {
                // Wake words are optional: a missing permission or locale disables them, not capture.
                do {
                    guard audio is any WakeSegmentSource else { throw WakeWordError.unsupportedInput }
                    try detector.validate()
                    wakeReady = true
                    wakeWordError = nil
                } catch { wakeWordError = error }
            }
            if isNew {
                await shutdown?.value
                guard id == session else { throw CancellationError() }
                try Task.checkCancellation()
                shutdown = nil
                buffers.begin(session, active: false)
                monitor.start(excluding: excluding, event: { [buffers] in buffers.receive($0, id: session) },
                              pause: { [weak self] in
                    if self?.id == session { self?.pause() }
                })
                guard id == session else { throw CancellationError() }
                try audio.start(active: active, onAudio: { [buffers] in buffers.receive($0, id: session) },
                                onVoice: { [buffers] in buffers.receive($0, id: session) })
                try await screen.start(active: active, excluding: excluding) { [buffers] in
                    buffers.receive($0, id: session)
                }
                guard id == session else { throw CancellationError() }
                buffers.setActive(active)
            } else {
                // Disable output before awaiting the FPS switch, enable only after it succeeds.
                if !active {
                    buffers.setActive(false)
                    audio.setActive(false)
                }
                try await screen.setActive(active)
                guard id == session else { throw CancellationError() }
                if active {
                    audio.setActive(true)
                    buffers.setActive(true)
                }
            }
            try Task.checkCancellation()
            guard id == session else { throw CancellationError() }
            mode = requested
            if !active, wakeReady, detection == nil, let detector, let source = audio as? any WakeSegmentSource {
                startDetection(detector, source: source)
            }
        } catch {
            let interrupted = id != session
            if !interrupted { pause() }
            await shutdown?.value
            // A suspended source may have finished opening after pause already
            // stopped it. A new start cannot enter until this transition exits.
            if interrupted { await screen.stop() }
            throw error
        }
    }

    public func contextPack(wakeSource: WakeSource) async -> ContextPack {
        let now = Date()
        guard mode != .off else { return ContextPack(wakeSource: wakeSource, wokeAt: now) }
        let pcm = audio.snapshot(lastSeconds: seconds)
        let transcript = wakeSource == .wakeWord ? pendingTranscript : nil
        pendingTranscript = nil
        return ContextPack(wakeSource: wakeSource, wokeAt: now, preRollAudio: pcm.isEmpty ? nil : pcm,
                           preRollTranscript: transcript,
                           frames: buffers.frames.context(at: now).map(\.frame),
                           timeline: buffers.timeline.snapshot(at: now))
    }

    public func recentFrames() -> [CapturedFrame] { buffers.frames.snapshot() }
    public func latestRaw() -> RawFrame? { mode == .off ? nil : screen.latestRaw() }
    public func shot(_ request: VisionRequest, maxLongEdge: Int = 1280, quality: Double = 0.7) async throws -> VisionShot {
        guard mode != .off, let session = id else { throw VisionError.missingFrame }
        let layout = try displayLayout()
        let frames: [UInt32: RawFrame]
        if case .window = request { frames = [:] } else { frames = screen.latestRawFrames() }
        let shot = try await renderer.render(request, maxLongEdge: maxLongEdge, quality: quality,
                                             layout: layout, frames: frames, currentLayout: displayLayout,
                                             windowSource: windowSource, excluding: excluding)
        try Task.checkCancellation()
        guard id == session else { throw CancellationError() }
        guard try displayLayout().generation == shot.generation else { throw VisionError.staleDisplay }
        return shot
    }

    public func watchRegion(_ rect: CGRect, threshold: Double = 0.08,
                            minInterval: Duration = .milliseconds(500)) -> AsyncStream<RegionChange> {
        guard mode != .off else { return AsyncStream { $0.finish() } }
        return RegionWatch.stream(rect: rect, threshold: threshold, minInterval: minInterval,
                                  frames: screen.rawFrames(), initial: screen.latestRawFrames())
    }
    public func liveFrames() -> AsyncStream<CapturedFrame> { buffers.video.stream() }
    public func micStream() -> AsyncStream<Data> { buffers.audio.stream() }
    public func voiceEvents() -> AsyncStream<VoiceEvent> { buffers.voice.stream() }
    public func wakeHits() -> AsyncStream<WakeHit> { hits.stream() }

    private func startDetection(_ detector: WakeWordDetector, source: any WakeSegmentSource) {
        pendingTranscript = nil
        let (segments, sink) = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(1))
        source.setWakeHandler { sink.yield($0) }
        detection = Task { [weak self] in
            for await segment in segments {
                if Task.isCancelled { return }
                // A failed local transcription is a miss. Never retry against a remote service.
                guard let hit = try? await detector.detect(segment), !Task.isCancelled,
                      let self, mode == .standby else { continue }
                pendingTranscript = hit.transcript
                hits.yield(hit)
            }
        }
    }

    private func stopDetection() {
        guard let detection else { return }
        detection.cancel()
        self.detection = nil
        (audio as? any WakeSegmentSource)?.setWakeHandler(nil)
        hits.clear()
    }

    /// Invalidate synchronously, then let ScreenCaptureKit finish stopping asynchronously.
    public func pause() {
        guard id != nil else { return }
        id = nil
        mode = .off
        stopDetection()
        pendingTranscript = nil
        hits.finish()
        buffers.wipe()
        screen.wipe()
        monitor.stop()
        audio.stop()
        let previous = shutdown
        shutdown = Task { [screen] in
            await previous?.value
            await screen.stop()
        }
    }

    public func stop() async {
        pause()
        await shutdown?.value
    }

    deinit {
        guard id != nil else { return }
        detection?.cancel()
        hits.finish()
        buffers.wipe()
        screen.wipe()
        audio.stop()
        Task { @MainActor [screen, monitor] in
            monitor.stop()
            await screen.stop()
        }
    }

    public enum RecorderError: Error { case transitionInProgress }
}
