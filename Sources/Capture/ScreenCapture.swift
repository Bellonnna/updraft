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

public protocol ScreenCapturing: Sendable {
    func start(active: Bool, excluding: Set<String>, onFrame: @escaping @Sendable (CapturedFrame) -> Void) async throws
    func setActive(_ active: Bool) async throws
    func stop() async
    func wipe()
    func latestRaw() -> RawFrame?
}

enum ScreenError: Error { case alreadyRunning, missingDisplay, noAllowedApplications, notRunning }

protocol ScreenSource: Sendable {
    func start(displayID: UInt32?, fps: Int, excluding: Set<String>,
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
    private let source: any ScreenSource
    private let encoder: any ScreenEncoding
    private let worker = DispatchQueue(label: "updraft.screen.jpeg", qos: .utility)

    private struct State {
        var session: UUID?
        var latest: RawFrame?
        var encoded: CapturedFrame?
        var pending: RawFrame?
        var busy = false
    }
    private let state = Mutex(State())

    public convenience init(displayID: UInt32? = nil) {
        self.init(displayID: displayID, source: KitScreenSource(), encoder: JPEGEncoder())
    }

    init(displayID: UInt32? = nil, source: any ScreenSource, encoder: any ScreenEncoding) {
        self.displayID = displayID
        self.source = source
        self.encoder = encoder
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
                                   idle: { [weak self] date, layout in
                if let frame = self?.unchanged(at: date, layout: layout, session: id) { onFrame(frame) }
            }) { [weak self] raw in
                self?.receive(raw, session: id, onFrame: onFrame)
            }
            guard state.withLock({ $0.session == id }) else { throw CancellationError() }
        } catch {
            state.withLock { if $0.session == id { $0 = State() } }
            throw error
        }
    }

    // An SCK idle sample explicitly reports unchanged pixels. Reuse the
    // completed JPEG without re-encoding or inventing frames during silence.
    private func unchanged(at date: Date, layout: UInt64, session: UUID) -> CapturedFrame? {
        state.withLock { s in
            guard s.session == session, !s.busy, let last = s.encoded,
                  last.meta.layoutVersion == layout, last.frame.capturedAt == s.latest?.capturedAt
            else { return nil }
            var frame = last.frame
            frame.capturedAt = date
            return CapturedFrame(frame: frame, meta: last.meta, gray: last.gray)
        }
    }

    private func receive(_ raw: RawFrame, session: UUID,
                         onFrame: @escaping @Sendable (CapturedFrame) -> Void) {
        // A single pending slot replaces stale frames, including while JPEG is in flight.
        let schedule = state.withLock { s in
            guard s.session == session else { return false }
            s.latest = raw
            s.pending = raw
            guard !s.busy else { return false }
            s.busy = true
            return true
        }
        guard schedule else { return }
        worker.async { [weak self] in
            guard let self else { return }
            while let raw = state.withLock({ s -> RawFrame? in
                guard s.session == session else { return nil }
                guard let next = s.pending else { s.busy = false; return nil }
                s.pending = nil
                return next
            }) {
                let result = autoreleasepool { encoder.encode(raw) }
                let current = state.withLock { s in
                    guard s.session == session else { return false }
                    s.encoded = result
                    return true
                }
                if current, let result { onFrame(result) }
            }
        }
    }

    public func latestRaw() -> RawFrame? { state.withLock { $0.latest } }
    public func setActive(_ active: Bool) async throws { try await source.setFPS(active ? 5 : 2) }
    public func wipe() { state.withLock { $0 = State() } }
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
        let thumb = image.transformed(by: CGAffineTransform(scaleX: 32 / size.width, y: 32 / size.height))
        var gray = [UInt8](repeating: 0, count: 32 * 32)
        gray.withUnsafeMutableBytes { bytes in
            context.render(thumb, toBitmap: bytes.baseAddress!, rowBytes: 32,
                           bounds: CGRect(x: 0, y: 0, width: 32, height: 32),
                           format: .L8, colorSpace: CGColorSpaceCreateDeviceGray())
        }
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

private final class ScreenOutput: NSObject, SCStreamOutput, Sendable {
    let displayID: UInt32
    let deliver: @Sendable (RawFrame) -> Void
    let idle: @Sendable (Date, UInt64) -> Void
    private let valid = Mutex(false)

    init(displayID: UInt32, idle: @escaping @Sendable (Date, UInt64) -> Void,
         deliver: @escaping @Sendable (RawFrame) -> Void) {
        self.displayID = displayID
        self.idle = idle
        self.deliver = deliver
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              let screen = try? DisplayLayout.current().displays.first(where: { $0.displayID == displayID })
        else { return }
        if status == SCFrameStatus.idle.rawValue {
            if valid.withLock({ $0 }) { idle(Date(), screen.layoutVersion) }
            return
        }
        valid.withLock { $0 = false }
        guard status == SCFrameStatus.complete.rawValue, let image = sample.imageBuffer else { return }
        let size = CGSize(width: CVPixelBufferGetWidth(image), height: CVPixelBufferGetHeight(image))
        guard size == ScreenPolicy.size(for: screen),
              let meta = try? FrameMeta(pixelSize: size, quartzRegion: screen.frame, displayID: displayID,
                                        layoutVersion: screen.layoutVersion) else { return }
        valid.withLock { $0 = true }
        deliver(RawFrame(buffer: image, meta: meta, capturedAt: Date()))
    }
}

private actor KitScreenSource: ScreenSource {
    private var stream: SCStream?
    private var output: ScreenOutput?
    private var session: UUID?
    private var watch: Task<Void, Never>?
    private var fps = 2

    private static func filter(for displayID: UInt32, policy: ScreenPolicy) async throws -> SCContentFilter {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            throw ScreenError.missingDisplay
        }
        // Include only already checked processes. New sensitive apps cannot appear between refreshes.
        let allowed = content.applications.filter { policy.allows(pid: $0.processID, bundle: $0.bundleIdentifier) }
        guard !allowed.isEmpty else { throw ScreenError.noAllowedApplications }
        return SCContentFilter(display: display, including: allowed, exceptingWindows: [])
    }

    private static func config(display: DisplayInfo, fps: Int) -> SCStreamConfiguration {
        let size = ScreenPolicy.size(for: display)
        let config = SCStreamConfiguration()
        config.width = Int(size.width)
        config.height = Int(size.height)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.queueDepth = 5
        config.showsCursor = false
        config.capturesAudio = false
        return config
    }

    private static func runningPIDs() -> Set<pid_t> {
        Set(NSWorkspace.shared.runningApplications.map(\.processIdentifier))
    }

    func start(displayID: UInt32?, fps: Int, excluding: Set<String>,
               idle: @escaping @Sendable (Date, UInt64) -> Void,
               deliver: @escaping @Sendable (RawFrame) -> Void) async throws {
        guard session == nil else { throw ScreenError.alreadyRunning }
        let id = UUID()
        session = id
        let target = displayID ?? CGMainDisplayID()
        var blocked = excluding
        if let bundle = Bundle.main.bundleIdentifier { blocked.insert(bundle) }
        let policy = ScreenPolicy(excluded: blocked, ownPID: getpid())
        do {
            let pids = Self.runningPIDs()
            let filter = try await Self.filter(for: target, policy: policy)
            guard session == id else { throw CancellationError() }
            guard let display = try DisplayLayout.current().displays.first(where: { $0.displayID == target })
            else { throw ScreenError.missingDisplay }
            self.fps = fps
            let stream = SCStream(filter: filter, configuration: Self.config(display: display, fps: fps), delegate: nil)
            let output = ScreenOutput(displayID: target, idle: idle, deliver: deliver)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: DispatchQueue(label: "updraft.screen"))
            self.stream = stream
            self.output = output
            try await stream.startCapture()
            guard session == id else {
                try? await stream.stopCapture()
                throw CancellationError()
            }
            watch = Task { [weak self] in
                var known = pids
                var layout = display.layoutVersion
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(2)) } catch { return }
                    guard let self else { return }
                    let next = Self.runningPIDs()
                    if next != known, let filter = try? await Self.filter(for: target, policy: policy),
                       !Task.isCancelled, (try? await stream.updateContentFilter(filter)) != nil {
                        known = next
                    }
                    if let latest = try? DisplayLayout.current(), latest.layoutVersion != layout,
                       !Task.isCancelled, (try? await self.refreshSize(id: id)) != nil {
                        layout = latest.layoutVersion
                    }
                }
            }
        } catch {
            if session == id { await stop() }
            throw error
        }
    }

    private func refreshSize(id: UUID) async throws {
        guard session == id else { throw CancellationError() }
        try await setFPS(fps)
    }

    func setFPS(_ fps: Int) async throws {
        guard let stream, let output else { throw ScreenError.notRunning }
        guard let display = try DisplayLayout.current().displays.first(where: { $0.displayID == output.displayID })
        else { throw ScreenError.missingDisplay }
        try await stream.updateConfiguration(Self.config(display: display, fps: fps))
        self.fps = fps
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
}
