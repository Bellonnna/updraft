import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Screenshots taken alongside each read and kept only in memory until the model asks for one.
/// Nothing is written to disk. Entries are bounded by count and age; evicting an entry cancels
/// a capture that is still running and drops the image bytes.
public final class ScreenshotCache<Shot: Sendable>: @unchecked Sendable {
    public struct Hit: Sendable {
        public let id: UInt64
        public let shot: Shot
        public let windowFrame: CGRect?
        public let frames: [Int: CGRect]
    }

    private struct Entry {
        let id: UInt64
        let keys: Set<String>
        let created: Date
        let windowFrame: CGRect?
        let frames: [Int: CGRect]
        let task: Task<Shot, Error>
    }

    public struct Miss: Error, CustomStringConvertible { public let description: String }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private let limit: Int
    private let maxAge: TimeInterval
    private let now: @Sendable () -> Date

    public init(limit: Int = 6, maxAge: TimeInterval = 120, now: @escaping @Sendable () -> Date = { Date() }) {
        self.limit = max(1, limit)
        self.maxAge = maxAge
        self.now = now
    }

    /// Start capturing for a state the model was just shown. `keys` are the spellings the model may
    /// use for the app (as given, bundle id, pid); `frames` lets a later request crop to an element.
    public func store(id: UInt64, keys: Set<String>, windowFrame: CGRect?, frames: [Int: CGRect],
                      capture: @escaping @Sendable () async throws -> Shot) {
        let entry = Entry(id: id, keys: keys, created: now(), windowFrame: windowFrame, frames: frames,
                          task: Task { try await capture() })
        let dropped: [Entry] = lock.withLock {
            var dropped = entries.filter { $0.id == id }
            entries.removeAll { $0.id == id }
            entries.append(entry)
            dropped += expire()
            if entries.count > limit {
                dropped += entries.prefix(entries.count - limit)
                entries.removeFirst(entries.count - limit)
            }
            return dropped
        }
        dropped.forEach { $0.task.cancel() }
    }

    /// The screenshot for `id`, or the newest one for `app` when no id is given.
    public func shot(app: String, id: UInt64?) async throws -> Hit {
        let (match, dropped): (Entry?, [Entry]) = lock.withLock {
            let dropped = expire()
            let candidates = entries.filter { $0.keys.contains(app) }
            return (id.map { id in candidates.last { $0.id == id } } ?? candidates.last, dropped)
        }
        dropped.forEach { $0.task.cancel() }
        guard let match else {
            if let id { throw Miss(description: "没有 screenshot_id=\(id) 的缓存截图（已过期、属于别的应用或从未读取）。请重新 get_app_state。") }
            throw Miss(description: "\(app) 没有缓存截图，请先 get_app_state。")
        }
        return Hit(id: match.id, shot: try await match.task.value, windowFrame: match.windowFrame, frames: match.frames)
    }

    public func clear() {
        let dropped = lock.withLock { defer { entries.removeAll() }; return entries }
        dropped.forEach { $0.task.cancel() }
    }

    public var count: Int { lock.withLock { entries.count } }

    private func expire() -> [Entry] {
        let cutoff = now().addingTimeInterval(-maxAge)
        let old = entries.filter { $0.created < cutoff }
        entries.removeAll { $0.created < cutoff }
        return old
    }
}

public enum JPEGCrop {
    public struct Failure: Error, CustomStringConvertible { public let description: String }

    /// Crop a window screenshot to `region`, both in screen points. The region is clipped to the window.
    public static func crop(_ jpeg: Data, windowFrame: CGRect, region: CGRect, quality: Double = 0.8) throws -> Data {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Failure(description: "截图解码失败") }
        let clipped = region.intersection(windowFrame)
        guard !clipped.isNull, clipped.width >= 1, clipped.height >= 1, windowFrame.width > 0, windowFrame.height > 0 else {
            throw Failure(description: "区域不在窗口内")
        }
        let sx = CGFloat(image.width) / windowFrame.width, sy = CGFloat(image.height) / windowFrame.height
        let pixels = CGRect(x: (clipped.minX - windowFrame.minX) * sx, y: (clipped.minY - windowFrame.minY) * sy,
                            width: clipped.width * sx, height: clipped.height * sy).integral
        guard let part = image.cropping(to: pixels) else { throw Failure(description: "裁剪失败") }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Failure(description: "编码失败")
        }
        CGImageDestinationAddImage(dest, part, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw Failure(description: "编码失败") }
        return out as Data
    }
}
