import CoreVideo
import Foundation
import RingBuffer

public struct RegionChange: Sendable, Equatable {
    public let rect: CGRect
    public let score: Double
    public let at: Date

    public init(rect: CGRect, score: Double, at: Date) {
        self.rect = rect
        self.score = score
        self.at = at
    }
}

/// Shared by screen keyframes and raw region watches.
enum GraySample {
    // SCK delivers BGRA. Sample a 2x2 grid per cell directly in the source,
    // avoiding a GPU readback and a full resolution intermediate per subscriber.
    static func make(_ raw: RawFrame, rect: CGRect) -> [UInt8]? {
        let clipped = raw.meta.quartzRegion.intersection(rect)
        let buffer = raw.buffer
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard !clipped.isEmpty, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              width > 0, height > 0, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let a = raw.meta.quartzToPixel(clipped.origin)
        let b = raw.meta.quartzToPixel(CGPoint(x: clipped.maxX, y: clipped.maxY))
        let xs = (0..<64).map { min(width - 1, max(0, Int(a.x + (CGFloat($0) + 0.5) * (b.x - a.x) / 64))) * 4 }
        var gray = [UInt8](repeating: 0, count: 32 * 32)
        for y in 0..<32 {
            func row(_ n: Int) -> UnsafePointer<UInt8> {
                let v = a.y + (CGFloat(n) + 0.5) * (b.y - a.y) / 64
                return UnsafePointer(base.advanced(by: min(height - 1, max(0, Int(v))) * stride))
            }
            let top = row(2 * y), bottom = row(2 * y + 1)
            func luma(_ p: UnsafePointer<UInt8>, _ x: Int) -> Int {
                29 * Int(p[x]) + 150 * Int(p[x + 1]) + 77 * Int(p[x + 2])
            }
            for x in 0..<32 {
                let l = xs[2 * x], r = xs[2 * x + 1]
                let sum = luma(top, l) + luma(top, r) + luma(bottom, l) + luma(bottom, r)
                gray[32 * y + x] = UInt8(sum >> 10)
            }
        }
        return gray
    }
}

/// Each display intersecting the region has its own baseline so alternating
/// callbacks from adjacent screens never count as a change.
actor RegionWatch {
    private let rect: CGRect
    private let threshold: Double
    private let minInterval: Duration
    private var initial: [UInt32: RawFrame]
    private var histories: [UInt32: FrameRing<[UInt8]>] = [:]
    private var layoutVersion: UInt64?
    private var lastEvent: Date?

    private init(rect: CGRect, threshold: Double, minInterval: Duration, initial: [UInt32: RawFrame]) {
        self.rect = rect
        self.threshold = threshold
        self.minInterval = minInterval
        self.initial = initial
    }

    static func stream(rect: CGRect, threshold: Double, minInterval: Duration, frames: AsyncStream<RawFrame>,
                       initial: [UInt32: RawFrame] = [:]) -> AsyncStream<RegionChange> {
        guard !rect.isEmpty, !rect.isInfinite, (0...1).contains(threshold), minInterval >= .zero else {
            return AsyncStream { $0.finish() }
        }
        let watch = RegionWatch(rect: rect, threshold: threshold, minInterval: minInterval, initial: initial)
        return AsyncStream(bufferingPolicy: .bufferingNewest(8)) { sink in
            let work = Task(priority: .utility) {
                await watch.run(frames: frames, sink: sink)
            }
            sink.onTermination = { _ in work.cancel() }
        }
    }

    private func run(frames: AsyncStream<RawFrame>, sink: AsyncStream<RegionChange>.Continuation) async {
        defer { sink.finish() }
        for raw in initial.values {
            guard !Task.isCancelled else { return }
            _ = process(raw)
        }
        initial.removeAll()
        for await raw in frames {
            guard !Task.isCancelled else { return }
            if let event = autoreleasepool(invoking: { process(raw) }) {
                if case .terminated = sink.yield(event) { return }
            }
        }
    }

    private func process(_ raw: RawFrame) -> RegionChange? {
        guard let gray = GraySample.make(raw, rect: rect) else { return nil }
        if layoutVersion != raw.meta.layoutVersion {
            histories.removeAll()
            layoutVersion = raw.meta.layoutVersion
        }
        let id = raw.meta.displayID
        let history = histories[id] ?? FrameRing<[UInt8]>(threshold: threshold, maxFrames: 1)
        histories[id] = history
        // Let FrameRing decide the threshold against its previous keyframe.
        // Calculate a numeric score only for events we actually deliver.
        guard history.append(gray, at: raw.capturedAt, gray: gray),
              let previous = history.keyframes().dropLast().last else { return nil }
        if let lastEvent, raw.capturedAt >= lastEvent,
           Duration.seconds(raw.capturedAt.timeIntervalSince(lastEvent)) < minInterval { return nil }
        lastEvent = raw.capturedAt
        var sum = 0
        for i in gray.indices { sum += abs(Int(gray[i]) - Int(previous[i])) }
        return RegionChange(rect: rect, score: Double(sum) / (255 * Double(gray.count)), at: raw.capturedAt)
    }
}
