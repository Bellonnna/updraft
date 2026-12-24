import AppKit
import CoreImage
import CoreMedia
import CoreVideo
import Geometry
import ImageIO
@preconcurrency import ScreenCaptureKit
import Synchronization
import UpdraftCore

public struct CapturedFrame: Sendable {
    public let frame: EncodedFrame
    public let meta: FrameMeta
    /// Row-major 32×32 luminance sample for change detection.
    public let gray: [UInt8]

    public init(frame: EncodedFrame, meta: FrameMeta, gray: [UInt8]) {
        self.frame = frame
        self.meta = meta
        self.gray = gray
    }
}

/// Read-only, retained SCK buffer. Consumers must never mutate its pixels.
public struct RawFrame: @unchecked Sendable {
    public let buffer: CVPixelBuffer
    public let meta: FrameMeta
    public let capturedAt: Date

    public init(buffer: CVPixelBuffer, meta: FrameMeta, capturedAt: Date) {
        self.buffer = buffer
        self.meta = meta
        self.capturedAt = capturedAt
    }
}

/// One snapshot per requested display, without a persistent stream.
public protocol DisplayCaptureSource: Sendable {
    func capture(_ displays: [DisplayInfo], excluding: Set<String>) async throws -> [UInt32: RawFrame]
}

public protocol ScreenCapturing: Sendable {
    func setFailureHandler(_ handler: (@Sendable (Error) -> Void)?)
    func start(active: Bool, excluding: Set<String>, onFrame: @escaping @Sendable (CapturedFrame) -> Void) async throws
    func setActive(_ active: Bool) async throws
    /// Pace the stream while active (live-video providers). Default: keep the current rate.
    func setFPS(_ fps: Int) async throws
    func stop() async
    func wipe()
    func latestRaw() -> RawFrame?
    func latestRawFrames() -> [UInt32: RawFrame]
    func rawFrames() -> AsyncStream<RawFrame>
}

public extension ScreenCapturing {
    func setFailureHandler(_ handler: (@Sendable (Error) -> Void)?) {}
    func setFPS(_ fps: Int) async throws {}

    func latestRawFrames() -> [UInt32: RawFrame] {
        guard let raw = latestRaw() else { return [:] }
        return [raw.meta.displayID: raw]
    }

    func rawFrames() -> AsyncStream<RawFrame> { AsyncStream { $0.finish() } }
}

enum ScreenError: Error { case alreadyRunning, missingDisplay, noAllowedApplications, notRunning }

protocol ScreenSource: Sendable {
    func start(displayID: UInt32?, fps: Int, excluding: Set<String>,
               failure: @escaping @Sendable (Error) -> Void,
               idle: @escaping @Sendable (Date, UInt64) -> Void,
               deliver: @escaping @Sendable (RawFrame) -> Void) async throws
    func setFPS(_ fps: Int) async throws
    func stop() async
}

protocol ScreenEncoding: Sendable {
    func encode(_ raw: RawFrame) -> CapturedFrame?
}

public final class ScreenCapture: ScreenCapturing {
    private let displayID: UInt32?
    private let source: DisplayStreams
    private let encoder: (any ScreenEncoding)?
    private let rawFeed = MediaStream<RawFrame>(capacity: 2)
    private let worker = DispatchQueue(label: "updraft.screen.jpeg", qos: .utility)

    private struct State {
        var session: UUID?
        var failure: (@Sendable (Error) -> Void)?
        var latest: [UInt32: RawFrame] = [:]
        var selected: UInt32?
        var layoutVersion: UInt64?
        var encoded: CapturedFrame?
        var pending: RawFrame?
        var busy = false
    }
    private let state = Mutex(State())

    public convenience init(displayID: UInt32? = nil,
                            layout: @escaping @Sendable () throws -> DisplayLayout = { try DisplayLayout.current() }) {
        self.init(displayID: displayID, layout: layout, rawOnly: false)
    }

    convenience init(displayID: UInt32? = nil, layout: @escaping @Sendable () throws -> DisplayLayout, rawOnly: Bool) {
        self.init(displayID: displayID, layout: layout, factory: { _ in KitScreenSource() },
                  encoder: rawOnly ? nil : JPEGEncoder())
    }

    convenience init(displayID: UInt32? = nil, source: any ScreenSource, encoder: any ScreenEncoding) {
        self.init(displayID: displayID, layout: nil, factory: { _ in source }, encoder: encoder)
    }

    init(displayID: UInt32? = nil, layout: (@Sendable () throws -> DisplayLayout)?,
         factory: @escaping @Sendable (UInt32?) -> any ScreenSource, encoder: (any ScreenEncoding)?) {
        self.displayID = displayID
        self.source = DisplayStreams(layout: layout, factory: factory)
        self.encoder = encoder
    }

    public func setFailureHandler(_ handler: (@Sendable (Error) -> Void)?) {
        state.withLock { $0.failure = handler }
    }

    public func start(active: Bool, excluding: Set<String>,
                      onFrame: @escaping @Sendable (CapturedFrame) -> Void) async throws {
        let id = UUID()
        try state.withLock {
            guard $0.session == nil else { throw ScreenError.alreadyRunning }
            $0.session = id
        }
        do {
            try await source.start(displayID: displayID, fps: active ? 5 : 2, excluding: excluding,
                                   failure: { [weak self] error in
                let handler = self?.state.withLock { $0.session == id ? $0.failure : nil }
                handler?(error)
            },
                                   select: { [weak self] display, version in
                self?.select(display, version: version, session: id, onFrame: onFrame)
            }, idle: { [weak self] display, date, layout in
                if let frame = self?.unchanged(display: display, at: date, layout: layout, session: id) {
                    onFrame(frame)
                }
            }) { [weak self] raw in
                self?.receive(raw, session: id, onFrame: onFrame)
            }
            guard state.withLock({ $0.session == id }) else { throw CancellationError() }
        } catch {
            state.withLock { if $0.session == id { $0 = State(); rawFeed.finish() } }
            throw error
        }
    }

    // An SCK idle sample explicitly reports unchanged pixels. Reuse the
    // completed JPEG without re-encoding or inventing frames during silence.
    private func unchanged(display: UInt32?, at date: Date, layout: UInt64, session: UUID) -> CapturedFrame? {
        state.withLock { s in
            guard s.session == session, !s.busy, let last = s.encoded,
                  display == nil || display == s.selected, last.meta.layoutVersion == layout,
                  last.frame.capturedAt == s.latest[last.meta.displayID]?.capturedAt
            else { return nil }
            var frame = last.frame
            frame.capturedAt = date
            return CapturedFrame(frame: frame, meta: last.meta, gray: last.gray)
        }
    }

    private func select(_ display: UInt32?, version: UInt64?, session: UUID,
                        onFrame: @escaping @Sendable (CapturedFrame) -> Void) {
        let schedule = state.withLock { s in
            guard s.session == session else { return false }
            if s.layoutVersion != version {
                s.latest.removeAll()
                rawFeed.clear()
            }
            s.layoutVersion = version
            s.selected = display
            s.encoded = nil
            guard encoder != nil else { return false }
            // Static screens may only produce idle samples after the pointer crosses.
            s.pending = display.flatMap { s.latest[$0] }
            guard s.pending != nil, !s.busy else { return false }
            s.busy = true
            return true
        }
        if schedule { encodePending(session: session, onFrame: onFrame) }
    }

    private func receive(_ raw: RawFrame, session: UUID,
                         onFrame: @escaping @Sendable (CapturedFrame) -> Void) {
        // A single pending slot replaces stale frames, including while JPEG is in flight.
        let schedule = state.withLock { s in
            guard s.session == session else { return false }
            guard s.layoutVersion == nil || s.layoutVersion == raw.meta.layoutVersion else { return false }
            let display = raw.meta.displayID
            s.latest[display] = raw
            rawFeed.yield(raw)
            if s.selected == nil { s.selected = display }
            guard encoder != nil, s.selected == display else { return false }
            s.pending = raw
            guard !s.busy else { return false }
            s.busy = true
            return true
        }
        if schedule { encodePending(session: session, onFrame: onFrame) }
    }

    private func encodePending(session: UUID, onFrame: @escaping @Sendable (CapturedFrame) -> Void) {
        worker.async { [weak self] in
            guard let self, let encoder else { return }
            while let raw = state.withLock({ s -> RawFrame? in
                guard s.session == session else { return nil }
                guard let next = s.pending else { s.busy = false; return nil }
                s.pending = nil
                return next
            }) {
                let result = autoreleasepool { encoder.encode(raw) }
                let current = state.withLock { s in
                    guard s.session == session, s.selected == raw.meta.displayID,
                          s.layoutVersion == nil || s.layoutVersion == raw.meta.layoutVersion else { return false }
                    s.encoded = result
                    return true
                }
                if current, let result { onFrame(result) }
            }
        }
    }

    public func latestRaw() -> RawFrame? {
        state.withLock { s in s.selected.flatMap { s.latest[$0] } }
    }
    public func latestRawFrames() -> [UInt32: RawFrame] { state.withLock { $0.latest } }
    public func rawFrames() -> AsyncStream<RawFrame> { rawFeed.stream() }
    public func setActive(_ active: Bool) async throws { try await source.setFPS(active ? 5 : 2) }
    /// Live-video pacing while active (Claude): full rate while someone talks or acts, lower when idle.
    public func setFPS(_ fps: Int) async throws { try await source.setFPS(max(1, min(fps, 10))) }
    public func wipe() { state.withLock { $0 = State(); rawFeed.finish() } }
    public func stop() async {
        wipe()
        await source.stop()
    }
}

/// CIContext is thread-safe and used only on the serial JPEG queue.
final class JPEGEncoder: ScreenEncoding, @unchecked Sendable {
    private let context = CIContext(options: [.cacheIntermediates: false])

    func encode(_ raw: RawFrame) -> CapturedFrame? {
        let image = CIImage(cvPixelBuffer: raw.buffer)
        let size = raw.meta.pixelSize
        guard let gray = GraySample.make(raw, rect: raw.meta.quartzRegion) else { return nil }
        let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let jpeg = context.jpegRepresentation(of: image, colorSpace: CGColorSpaceCreateDeviceRGB(),
                                                    options: [quality: 0.75]) else { return nil }
        let frame = EncodedFrame(jpeg: jpeg, capturedAt: raw.capturedAt, displayID: raw.meta.displayID,
                                 pixelWidth: Int(size.width), pixelHeight: Int(size.height),
                                 pointsPerPixel: raw.meta.quartzRegion.width / size.width)
        return CapturedFrame(frame: frame, meta: raw.meta, gray: gray)
    }
}

struct ScreenPolicy: Sendable {
    let excluded: Set<String>
    let ownPID: pid_t

    func allows(pid: pid_t, bundle: String) -> Bool {
        pid != ownPID && !bundle.isEmpty && !excluded.contains(bundle)
    }

    static func size(for display: DisplayInfo) -> CGSize {
        let rect = display.frame
        let scale = min(display.backingScale, 1280 / max(rect.width, rect.height))
        // Round to even pixels so the raw frame can be passed to H.264 unchanged.
        return CGSize(width: max(2, (rect.width * scale / 2).rounded() * 2),
                      height: max(2, (rect.height * scale / 2).rounded() * 2))
    }
}

private final class ScreenOutput: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    let screen: DisplayInfo
    let failure: @Sendable (Error) -> Void
    let deliver: @Sendable (RawFrame) -> Void
    let idle: @Sendable (Date, UInt64) -> Void
    private let valid = Mutex(false)

    init(screen: DisplayInfo, failure: @escaping @Sendable (Error) -> Void,
         idle: @escaping @Sendable (Date, UInt64) -> Void,
         deliver: @escaping @Sendable (RawFrame) -> Void) {
        self.screen = screen
        self.failure = failure
        self.idle = idle
        self.deliver = deliver
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        failure(error)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int
        else { return }
        if status == SCFrameStatus.idle.rawValue {
            if valid.withLock({ $0 }) { idle(Date(), screen.layoutVersion) }
            return
        }
        valid.withLock { $0 = false }
        guard status == SCFrameStatus.complete.rawValue, let image = sample.imageBuffer else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        guard size == ScreenPolicy.size(for: screen),
              let meta = try? FrameMeta(pixelSize: size, quartzRegion: screen.frame, displayID: screen.displayID,
                                        layoutVersion: screen.layoutVersion) else { return }
        valid.withLock { $0 = true }
        deliver(RawFrame(buffer: image, meta: meta, capturedAt: Date()))
    }
}

extension ScreenPolicy {
    init(excluding: Set<String>) {
        var blocked = excluding
        if let bundle = Bundle.main.bundleIdentifier { blocked.insert(bundle) }
        self.init(excluded: blocked, ownPID: getpid())
    }

    func filter(for displayID: UInt32, in content: SCShareableContent) throws -> SCContentFilter {
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenError.missingDisplay
        }
        // Include only already checked processes. New sensitive apps cannot appear between refreshes.
        let allowed = content.applications.filter { allows(pid: $0.processID, bundle: $0.bundleIdentifier) }
        guard !allowed.isEmpty else { throw ScreenError.noAllowedApplications }
        return SCContentFilter(display: display, including: allowed, exceptingWindows: [])
    }

    static func config(display: DisplayInfo, fps: Int? = nil) -> SCStreamConfiguration {
        let size = ScreenPolicy.size(for: display)
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        if let fps {
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
            config.queueDepth = 5
        }
        config.showsCursor = false
        config.capturesAudio = false
        return config
    }
}

struct KitDisplaySource: DisplayCaptureSource {
    func capture(_ displays: [DisplayInfo], excluding: Set<String>) async throws -> [UInt32: RawFrame] {
        let policy = ScreenPolicy(excluding: excluding)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        var frames = [UInt32: RawFrame]()
        for display in displays {
            try Task.checkCancellation()
            let filter = try policy.filter(for: display.displayID, in: content)
            let sample = try await SCScreenshotManager.captureSampleBuffer(
                contentFilter: filter, configuration: ScreenPolicy.config(display: display))
            guard sample.isValid, let image = sample.imageBuffer else { throw VisionError.missingFrame }
            let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
            let meta = try FrameMeta(pixelSize: size, quartzRegion: display.frame, displayID: display.displayID,
                                     layoutVersion: display.layoutVersion)
            frames[display.displayID] = RawFrame(buffer: image, meta: meta, capturedAt: Date())
        }
        return frames
    }
}

private actor KitScreenSource: ScreenSource {
    private var stream: SCStream?
    private var output: ScreenOutput?
    private var session: UUID?
    private var watch: Task<Void, Never>?

    private static func filter(for displayID: UInt32, policy: ScreenPolicy) async throws -> SCContentFilter {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return try policy.filter(for: displayID, in: content)
    }

    private static func runningPIDs() -> Set<pid_t> {
        Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
    }

    func start(displayID: UInt32?, fps: Int, excluding: Set<String>,
               failure: @escaping @Sendable (Error) -> Void,
               idle: @escaping @Sendable (Date, UInt64) -> Void,
               deliver: @escaping @Sendable (RawFrame) -> Void) async throws {
        guard session == nil else { throw ScreenError.alreadyRunning }
        let id = UUID()
        session = id
        let target = displayID ?? CGMainDisplayID()
        let policy = ScreenPolicy(excluding: excluding)
        do {
            let pids = Self.runningPIDs()
            let filter = try await Self.filter(for: target, policy: policy)
            guard session == id else { throw CancellationError() }
            guard let display = try DisplayLayout.current().displays.first(where: { $0.displayID == target })
            else { throw ScreenError.missingDisplay }
            let output = ScreenOutput(screen: display, failure: failure, idle: idle, deliver: deliver)
            let config = ScreenPolicy.config(display: display, fps: fps)
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "updraft.screen"))
            self.stream = stream
            self.output = output
            try await stream.startCapture()
            guard session == id else {
                try? await stream.stopCapture()
                throw CancellationError()
            }
            watch = Task {
                var known = pids
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    let next = Self.runningPIDs()
                    if next != known, let filter = try? await Self.filter(for: target, policy: policy),
                       !Task.isCancelled, (try? await stream.updateContentFilter(filter)) != nil {
                        known = next
                    }
                }
            }
        } catch {
            if session == id { await stop() }
            throw error
        }
    }

    func setFPS(_ fps: Int) async throws {
        guard let stream, let output else { throw ScreenError.notRunning }
        try await stream.updateConfiguration(ScreenPolicy.config(display: output.screen, fps: fps))
    }

    func stop() async {
        watch?.cancel()
        watch = nil
        session = nil
        let previous = stream
        stream = nil
        output = nil
        try? await previous?.stopCapture()
    }

    deinit { watch?.cancel() }
}
