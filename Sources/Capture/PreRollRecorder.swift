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
        var audioID: UUID?
        var screenID: UUID?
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

    func setScreen(_ screenID: UUID?) {
        state.withLock {
            $0.screenID = screenID
            if screenID == nil {
                frames.wipe()
                video.clear()
            }
        }
    }

    func receive(_ captured: CapturedFrame, screenID: UUID) {
        state.withLock {
            guard $0.screenID == screenID else { return }
            frames.append(captured, at: captured.frame.capturedAt, gray: captured.gray)
            if $0.active { video.yield(captured) }
        }
    }

    func enableAudio(_ attempt: UUID) {
        state.withLock { $0.audioID = attempt }
    }

    func receive(_ block: Data, id: UUID) {
        state.withLock { if $0.audioID == id && $0.active { audio.yield(block) } }
    }

    func receive(_ event: VoiceEvent, id: UUID) {
        state.withLock {
            guard $0.audioID == id else { return }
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
    public nonisolated var playback: any AudioPlayback { audio }
    public var voiceProcessingError: Error? { audio.voiceProcessingError }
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
    // Every attempt gets its own ID, including retries within one audio session.
    private var screenID: UUID?
    private var screenWork: Task<Void, Never>?
    var screenRecovery = ScreenRecoveryMonitor()
    public private(set) var screenError: Error?
    public private(set) var audioError: Error?
    private let audioRetryInterval: Duration
    private var audioWork: Task<Void, Never>?
    private var audioRetry: Task<Void, Never>?
    private var audioRunning = false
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
                voiceProcessing: Bool = true,
                audioRetryInterval: Duration = .seconds(30),
                windowSource: (any WindowCaptureSource)? = nil,
                layout: @escaping @Sendable () throws -> DisplayLayout = { try DisplayLayout.current() }) {
        self.audio = audio ?? AudioCapture(seconds: seconds, voiceProcessing: voiceProcessing)
        self.audioRetryInterval = audioRetryInterval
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
            if active {
                stopDetection()
            } else if let detector {
                // Wake words are optional: a missing permission or locale disables them, not capture.
                do {
                    guard audio is any WakeSegmentSource else { throw WakeWordError.unsupportedInput }
                    try detector.validate()
                    wakeWordError = nil
                } catch { wakeWordError = error }
            }
            if isNew {
                await audioWork?.value
                await screenWork?.value
                guard id == session else { throw CancellationError() }
                try Task.checkCancellation()
                screenWork = nil
                buffers.begin(session, active: active)
                monitor.start(excluding: excluding, event: { [buffers] in buffers.receive($0, id: session) },
                              pause: { [weak self] in
                    if self?.id == session { self?.pause() }
                })
                guard id == session else { throw CancellationError() }
                screenRecovery.start(sleep: { [weak self] in
                    guard let self, id == session, let screenID else { return }
                    loseScreen(VisionError.screenUnavailable, attempt: screenID)
                }, retry: { [weak self] in
                    guard let self, id == session, mode != .off, screenError != nil, screenID == nil else { return }
                    startScreen()
                })
            } else {
                buffers.setActive(active)
                if audioRunning { audio.setActive(active) }
            }
            try Task.checkCancellation()
            guard id == session else { throw CancellationError() }
            mode = requested
            resumeDetectionIfNeeded()
            if isNew {
                startScreen()
                startAudio(session)
                await audioWork?.value
                await screenWork?.value
            } else if screenError == nil, let attempt = screenID {
                // A simultaneous display loss must close this stream only after
                // the in-flight FPS change has returned.
                let work = Task { [weak self, screen] in
                    guard self?.screenID == attempt else { return }
                    do { try await screen.setActive(active) }
                    catch { self?.loseScreen(error, attempt: attempt) }
                }
                screenWork = work
                await work.value
            }
            try Task.checkCancellation()
            guard id == session else { throw CancellationError() }
            if let audioError, screenError != nil { throw audioError }
        } catch {
            if id == session { pause() }
            await screenWork?.value
            throw error
        }
    }

    private func startAudio(_ session: UUID) {
        let attempt = UUID()
        let active = mode == .active
        audioWork = Task { [weak self, audio, buffers, audioRetryInterval] in
            guard self?.id == session else { return }
            // Even the bounded wait for AudioCapture.start belongs off the main actor.
            let result: Result<Void, Error> = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(returning: Result {
                        try audio.start(active: active, onAudio: { buffers.receive($0, id: attempt) },
                                        onVoice: { buffers.receive($0, id: attempt) })
                    })
                }
            }
            guard let self, id == session else {
                // A new session waits for this work before reusing the input.
                if case .success = result { audio.stop() }
                return
            }
            switch result {
            case .success:
                if active != (mode == .active) { audio.setActive(mode == .active) }
                buffers.enableAudio(attempt)
                audioRunning = true
                audioError = nil
                resumeDetectionIfNeeded()
            case .failure(let error):
                audioError = error
                audioRetry = Task { [weak self] in
                    do { try await Task.sleep(for: audioRetryInterval) } catch { return }
                    guard let self, id == session, mode != .off else { return }
                    startAudio(session)
                }
            }
        }
    }

    private func resumeDetectionIfNeeded() {
        if audioRunning, mode == .standby, wakeWordError == nil, detection == nil,
           let detector, let source = audio as? any WakeSegmentSource {
            startDetection(detector, source: source)
        }
    }

    private func startScreen() {
        screenRecovery.cancelRetry()
        let attempt = UUID()
        screenID = attempt
        let previous = screenWork
        screenWork = Task { [weak self, buffers, screen, excluding] in
            await previous?.value
            guard self?.screenID == attempt else { return }
            buffers.setScreen(attempt)
            screen.setFailureHandler { [weak self] error in
                Task { @MainActor in self?.loseScreen(error, attempt: attempt) }
            }
            var active = self?.mode == .active
            do {
                try await screen.start(active: active, excluding: excluding) { [buffers] in
                    buffers.receive($0, screenID: attempt)
                }
                // An audio mode switch may have completed while a retry was opening.
                while self?.screenID == attempt, active != (self?.mode == .active) {
                    active = self?.mode == .active
                    try await screen.setActive(active)
                }
                guard self?.screenID == attempt else { return }
                self?.screenError = nil
            } catch {
                self?.loseScreen(error, attempt: attempt)
            }
        }
    }

    private func loseScreen(_ error: Error, attempt: UUID) {
        guard screenID == attempt, mode != .off else { return }
        screenError = error
        stopScreen()
        screenRecovery.scheduleRetry()
    }

    private func stopScreen() {
        if screenID != nil { screenWork?.cancel() }
        screenID = nil
        buffers.setScreen(nil)
        screen.setFailureHandler(nil)
        screen.wipe()
        // A late start must finish closing before another session opens the same source.
        let previous = screenWork
        screenWork = Task { [screen] in
            await previous?.value
            await screen.stop()
        }
    }

    public func contextPack(wakeSource: WakeSource) async -> ContextPack {
        let now = Date()
        guard mode != .off else { return ContextPack(wakeSource: wakeSource, wokeAt: now) }
        let pcm = audioRunning ? audio.snapshot(lastSeconds: seconds) : Data()
        let transcript = wakeSource == .wakeWord ? pendingTranscript : nil
        pendingTranscript = nil
        return ContextPack(wakeSource: wakeSource, wokeAt: now, preRollAudio: pcm.isEmpty ? nil : pcm,
                           preRollTranscript: transcript,
                           frames: screenError == nil ? buffers.frames.context(at: now).map(\.frame) : [],
                           timeline: buffers.timeline.snapshot(at: now))
    }

    /// Pace the live stream while active (1…10 fps). Ignored in standby/off and while the screen is unavailable;
    /// the next standby/active switch resets the rate.
    public func setLiveFPS(_ fps: Int) async {
        guard mode == .active, screenError == nil, !changing else { return }
        try? await screen.setFPS(fps)
        // A mode switch may have landed while this was in flight; it set its own rate, which this one just
        // overwrote. Put the standby rate back.
        if mode == .standby, !changing { try? await screen.setActive(false) }
    }

    public func recentFrames() -> [CapturedFrame] { screenError == nil ? buffers.frames.snapshot() : [] }
    public func latestRaw() -> RawFrame? { mode == .off || screenError != nil ? nil : screen.latestRaw() }

    private func shotLayout(attempt: UUID) throws -> DisplayLayout {
        guard screenID == attempt else { throw VisionError.screenUnavailable }
        do { return try displayLayout() }
        catch {
            loseScreen(error, attempt: attempt)
            throw VisionError.screenUnavailable
        }
    }

    public func shot(_ request: VisionRequest, maxLongEdge: Int = 1280, quality: Double = 0.7) async throws -> VisionShot {
        guard mode != .off, let session = id else { throw VisionError.missingFrame }
        guard screenError == nil, let attempt = screenID else { throw VisionError.screenUnavailable }
        let layout = try shotLayout(attempt: attempt)
        let frames: [UInt32: RawFrame]
        if case .window = request { frames = [:] } else { frames = screen.latestRawFrames() }
        let shot = try await renderer.render(request, maxLongEdge: maxLongEdge, quality: quality,
                                             layout: layout, frames: frames, currentLayout: displayLayout,
                                             windowSource: windowSource, excluding: excluding)
        try Task.checkCancellation()
        guard id == session else { throw CancellationError() }
        guard try shotLayout(attempt: attempt).generation == shot.generation else { throw VisionError.staleDisplay }
        return shot
    }

    /// Watches finish on screen loss or immediately when unavailable. Subscribe again after recovery.
    public func watchRegion(_ rect: CGRect, threshold: Double = 0.08,
                            minInterval: Duration = .milliseconds(500)) -> AsyncStream<RegionChange> {
        guard mode != .off, screenError == nil else { return AsyncStream { $0.finish() } }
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
        guard id != nil else { playback.flush(); return }
        id = nil
        mode = .off
        audioRetry?.cancel()
        audioRetry = nil
        audioRunning = false
        audioError = nil
        screenRecovery.stop()
        screenError = nil
        stopScreen()
        stopDetection()
        pendingTranscript = nil
        hits.finish()
        buffers.wipe()
        monitor.stop()
        audio.stop()
    }

    public func stop() async {
        pause()
        await audioWork?.value
        await screenWork?.value
    }

    deinit {
        guard id != nil else { return }
        audioRetry?.cancel()
        detection?.cancel()
        if screenID != nil { screenWork?.cancel() }
        hits.finish()
        buffers.wipe()
        screen.setFailureHandler(nil)
        screen.wipe()
        audio.stop()
        Task { @MainActor [screen, monitor, screenRecovery, screenWork] in
            screenRecovery.stop()
            monitor.stop()
            await screenWork?.value
            await screen.stop()
        }
    }

    public enum RecorderError: Error { case transitionInProgress }
}
