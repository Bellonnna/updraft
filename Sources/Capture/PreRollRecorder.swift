import AppKit
import Geometry
import RingBuffer
import Synchronization
import UpdraftCore

/// Audio callbacks never hop through the main actor. Session IDs fence
/// callbacks from stopped sources.
private final class RecordingBuffers: Sendable {
    private struct State {
        var id: UUID?
        var audioID: UUID?
        var active = false
    }
    private let state = Mutex(State())
    let frames: FrameRing<CapturedFrame>
    let timeline = TimelineRing<TimelineEvent>()
    let video = MediaStream<CapturedFrame>(capacity: 2)
    let audio = MediaStream<Data>(capacity: 25)
    let voice = MediaStream<VoiceEvent>(capacity: 8)

    init(seconds: Double, threshold: Double) {
        // Only the changed keyframes are exported. Don't keep every polled JPEG.
        frames = FrameRing(seconds: seconds, threshold: threshold, maxFrames: 1)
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
    private let displaySource: any DisplayCaptureSource
    private let frontmostPID: @MainActor () -> pid_t?
    private var lastExternalPID: pid_t?
    private var liveWork: Task<Void, Never>?
    private var liveFPS = 0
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
    private var screenReady = false
    // Keep subscribers alive across a failed stream and its replacement.
    private var watchers = Set<UUID>()
    private let watchFeed = MediaStream<RawFrame>(capacity: 4)
    private var screenPump: Task<Void, Never>?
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
                displaySource: (any DisplayCaptureSource)? = nil,
                frontmostPID: (@MainActor () -> pid_t?)? = nil,
                layout: @escaping @Sendable () throws -> DisplayLayout = { try DisplayLayout.current() }) {
        self.audio = audio ?? AudioCapture(seconds: seconds, voiceProcessing: voiceProcessing)
        self.audioRetryInterval = audioRetryInterval
        self.displayLayout = layout
        self.screen = screen ?? ScreenCapture(layout: layout, rawOnly: true)
        self.windowSource = windowSource ?? KitWindowSource()
        self.displaySource = displaySource ?? KitDisplaySource()
        self.frontmostPID = frontmostPID ?? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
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
                _ = foregroundPID()
                monitor.start(excluding: excluding, event: { [weak self, buffers] event in
                    if event.kind == .appActivated, self?.id == session { _ = self?.foregroundPID() }
                    buffers.receive(event, id: session)
                }, pause: { [weak self] in
                    if self?.id == session { self?.pause() }
                })
                guard id == session else { throw CancellationError() }
            } else {
                if !active { stopLive() }
                buffers.setActive(active)
                if audioRunning { audio.setActive(active) }
            }
            try Task.checkCancellation()
            guard id == session else { throw CancellationError() }
            mode = requested
            resumeDetectionIfNeeded()
            if isNew {
                startAudio(session)
                await audioWork?.value
            } else if screenReady, let attempt = screenID {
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

    /// The default input or output changed (headphones on/off): reopen the microphone so MicrophoneChoice and echo
    /// cancellation are decided again for the new route. Keeps the mode (standby/active) and the wake-word detector.
    public func restartAudio(voiceProcessing: Bool) {
        audio.setVoiceProcessing(voiceProcessing)
        guard let session = id, mode != .off else { return }
        audioRetry?.cancel()
        audioRetry = nil
        audioRunning = false
        let previous = audioWork
        Task { [weak self] in
            await previous?.value
            guard let self, self.id == session else { return }
            self.audio.stop()
            self.startAudio(session)
        }
    }

    private func resumeDetectionIfNeeded() {
        if audioRunning, mode == .standby, wakeWordError == nil, detection == nil,
           let detector, let source = audio as? any WakeSegmentSource {
            startDetection(detector, source: source)
        }
    }

    private func startScreen() {
        guard !watchers.isEmpty, screenID == nil, mode != .off else { return }
        screenRecovery.cancelRetry()
        let attempt = UUID()
        screenID = attempt
        let previous = screenWork
        screenWork = Task { [weak self, screen, excluding] in
            await previous?.value
            guard self?.screenID == attempt else { return }
            let rawFrames = screen.rawFrames()
            self?.screenPump = Task { [weak self] in
                for await frame in rawFrames {
                    guard self?.screenID == attempt, !Task.isCancelled else { return }
                    self?.watchFeed.yield(frame)
                }
            }
            screen.setFailureHandler { [weak self] error in
                Task { @MainActor in self?.loseScreen(error, attempt: attempt) }
            }
            var active = self?.mode == .active
            do {
                try await screen.start(active: active, excluding: excluding) { _ in }
                // An audio mode switch may have completed while a retry was opening.
                while self?.screenID == attempt, active != (self?.mode == .active) {
                    active = self?.mode == .active
                    try await screen.setActive(active)
                }
                guard self?.screenID == attempt else { return }
                self?.screenReady = true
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
        guard screenID != nil else { return }
        screenWork?.cancel()
        screenID = nil
        screenReady = false
        screenPump?.cancel()
        screenPump = nil
        watchFeed.clear()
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
        let empty = ContextPack(wakeSource: wakeSource, wokeAt: now)
        guard mode != .off, let session = id else { return empty }
        let pcm = audioRunning ? audio.snapshot(lastSeconds: seconds) : Data()
        let transcript = wakeSource == .wakeWord ? pendingTranscript : nil
        pendingTranscript = nil
        let timeline = buffers.timeline.snapshot(at: now)
        let snapshot = try? await foregroundFrame()
        guard id == session, !Task.isCancelled else { return empty }
        return ContextPack(wakeSource: wakeSource, wokeAt: now, preRollAudio: pcm.isEmpty ? nil : pcm,
                           preRollTranscript: transcript,
                           frames: snapshot.map { [$0.frame] } ?? [], timeline: timeline)
    }

    private func foregroundPID() -> pid_t? {
        guard let pid = frontmostPID(), pid > 0 else { return nil }
        if pid != getpid() { lastExternalPID = pid }
        return lastExternalPID
    }

    private func foregroundFrame() async throws -> CapturedFrame {
        let session = id
        func capture(_ request: VisionRequest) async throws -> CapturedFrame {
            let (shot, version) = try await render(request, maxLongEdge: 1280, quality: 0.7)
            let region = shot.regions[0]
            let meta = try FrameMeta(pixelSize: shot.pixelSize, quartzRegion: region.quartzRegion,
                                     displayID: region.displayID, layoutVersion: version)
            return CapturedFrame(frame: try shot.encodedFrame(includeH264: false), meta: meta, gray: shot.gray)
        }
        if let pid = foregroundPID() {
            do { return try await capture(.window(pid: pid)) }
            catch is CancellationError { throw CancellationError() }
            catch VisionError.staleDisplay { throw VisionError.staleDisplay }
            catch {
                // A closed or unavailable window can fall back only in the same session.
                try Task.checkCancellation()
                guard id == session else { throw CancellationError() }
            }
        }
        return try await capture(.display())
    }

    /// Poll the foreground window while active. Zero stops polling and clears queued video.
    public func setLiveFPS(_ fps: Int) async {
        guard fps > 0, mode == .active else { stopLive(); return }
        let rate = min(10, fps)
        liveFPS = rate
        guard liveWork == nil else { return }
        liveWork = Task { [weak self] in
            while !Task.isCancelled {
                let start = ContinuousClock.now
                await self?.pollLiveFrame()
                guard !Task.isCancelled, let fps = self?.liveFPS, fps > 0 else { return }
                let next = start + Duration.seconds(1) / fps
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
            }
        }
    }

    private func pollLiveFrame() async {
        guard mode == .active, let captured = try? await foregroundFrame(), !Task.isCancelled,
              mode == .active, buffers.frames.append(captured, at: captured.frame.capturedAt, gray: captured.gray)
        else { return }
        buffers.video.yield(captured)
    }

    private func stopLive() {
        liveWork?.cancel()
        liveWork = nil
        liveFPS = 0
        buffers.video.clear()
        buffers.frames.wipe()
    }

    public func recentFrames() -> [CapturedFrame] {
        let cutoff = Date().addingTimeInterval(-seconds)
        return buffers.frames.keyframes().filter { $0.frame.capturedAt >= cutoff }
    }

    public func latestRaw() -> RawFrame? { screenReady ? screen.latestRaw() : nil }

    private func shotLayout() throws -> DisplayLayout {
        do { return try displayLayout() }
        catch {
            if let screenID { loseScreen(error, attempt: screenID) }
            throw VisionError.screenUnavailable
        }
    }

    public func shot(_ request: VisionRequest, maxLongEdge: Int = 1280, quality: Double = 0.7) async throws -> VisionShot {
        try await render(request, maxLongEdge: maxLongEdge, quality: quality).0
    }

    private func render(_ request: VisionRequest, maxLongEdge: Int, quality: Double) async throws -> (VisionShot, UInt64) {
        guard mode != .off, let session = id else { throw VisionError.missingFrame }
        let layout = try shotLayout()
        let frames: [UInt32: RawFrame]
        if case .window = request { frames = [:] } else { frames = screenReady ? screen.latestRawFrames() : [:] }
        let shot = try await renderer.render(request, maxLongEdge: maxLongEdge, quality: quality,
                                             layout: layout, frames: frames, currentLayout: displayLayout,
                                             windowSource: windowSource, excluding: excluding, displaySource: displaySource)
        try Task.checkCancellation()
        guard id == session else { throw CancellationError() }
        guard try shotLayout().layoutVersion == shot.layoutVersion else { throw VisionError.staleDisplay }
        return (shot, layout.layoutVersion)
    }

    /// All regions share a single stream lifetime, including display recovery.
    public func watchRegion(_ rect: CGRect, threshold: Double = 0.08,
                            minInterval: Duration = .milliseconds(500)) -> AsyncStream<RegionChange> {
        guard mode != .off, let session = id,
              RegionWatch.isValid(rect: rect, threshold: threshold, minInterval: minInterval)
        else { return AsyncStream { $0.finish() } }
        let token = UUID()
        watchers.insert(token)
        if watchers.count == 1 {
            screenRecovery.start(sleep: { [weak self] in
                guard let self, id == session, let screenID else { return }
                loseScreen(VisionError.screenUnavailable, attempt: screenID)
            }, retry: { [weak self] in
                guard let self, id == session, screenError != nil else { return }
                startScreen()
            })
            startScreen()
        }
        return RegionWatch.stream(rect: rect, threshold: threshold, minInterval: minInterval,
                                  frames: watchFeed.stream(),
                                  initial: screenReady ? screen.latestRawFrames() : [:]) { [weak self] in
            Task { @MainActor in
                guard let self, self.watchers.remove(token) != nil, self.watchers.isEmpty else { return }
                self.stopWatching()
            }
        }
    }

    private func stopWatching() {
        watchers.removeAll()
        watchFeed.finish()
        screenRecovery.stop()
        screenError = nil
        stopScreen()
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
        stopLive()
        stopWatching()
        lastExternalPID = nil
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
        liveWork?.cancel()
        screenPump?.cancel()
        watchFeed.finish()
        let hasStream = screenID != nil
        if hasStream {
            screenWork?.cancel()
            screen.setFailureHandler(nil)
            screen.wipe()
        }
        hits.finish()
        buffers.wipe()
        audio.stop()
        Task { @MainActor [screen, monitor, screenRecovery, screenWork] in
            screenRecovery.stop()
            monitor.stop()
            await screenWork?.value
            if hasStream { await screen.stop() }
        }
    }

    public enum RecorderError: Error { case transitionInProgress }
}
