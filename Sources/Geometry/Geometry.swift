import CoreGraphics
import Synchronization

public enum GeometryError: Error {
    case invalidFrame, invalidLayout, displayQueryFailed(CGError)
}

public struct DisplayInfo: Sendable, Equatable {
    public let displayID: CGDirectDisplayID
    /// Global logical points, with the origin at the upper left of the primary display.
    public let frame: CGRect
    public let backingScale: CGFloat
    public let layoutVersion: UInt64

    public init(displayID: CGDirectDisplayID, frame: CGRect, backingScale: CGFloat, layoutVersion: UInt64) {
        self.displayID = displayID
        self.frame = frame
        self.backingScale = backingScale
        self.layoutVersion = layoutVersion
    }
}

/// Pixel coordinates refer to the delivered image, after cropping and resizing.
/// Both axes start at the top left. No backing scale is applied a second time.
public struct FrameMeta: Sendable, Equatable {
    public let pixelSize: CGSize
    public let quartzRegion: CGRect
    public let displayID: CGDirectDisplayID
    public let layoutVersion: UInt64

    public init(pixelSize: CGSize, quartzRegion: CGRect, displayID: CGDirectDisplayID,
                layoutVersion: UInt64) throws {
        guard pixelSize.isUsable, quartzRegion.isUsable else { throw GeometryError.invalidFrame }
        self.pixelSize = pixelSize
        self.quartzRegion = quartzRegion
        self.displayID = displayID
        self.layoutVersion = layoutVersion
    }

    public func pixelToQuartz(_ p: CGPoint) -> CGPoint {
        CGPoint(x: quartzRegion.minX + p.x * quartzRegion.width / pixelSize.width,
                y: quartzRegion.minY + p.y * quartzRegion.height / pixelSize.height)
    }

    public func quartzToPixel(_ p: CGPoint) -> CGPoint {
        CGPoint(x: (p.x - quartzRegion.minX) * pixelSize.width / quartzRegion.width,
                y: (p.y - quartzRegion.minY) * pixelSize.height / quartzRegion.height)
    }
}

/// Tracks observed transitions, including A -> B -> A. The layout hash alone
/// cannot distinguish a returned configuration from a never-changed one.
public final class DisplayFrameFence: Sendable {
    private struct State {
        var version: UInt64?
        var pointerID: CGDirectDisplayID?
        var generation: UInt64 = 0
    }
    private let state = Mutex(State())
    public init() {}

    fileprivate func observe(version: UInt64, pointerID: CGDirectDisplayID) -> UInt64 {
        state.withLock {
            if $0.version != version || $0.pointerID != pointerID {
                $0.version = version
                $0.pointerID = pointerID
                $0.generation += 1
            }
            return $0.generation
        }
    }

    public static let synthetic = DisplayFrameFence()
    fileprivate static let live = DisplayFrameFence()
}

public struct DisplayLayout: Sendable {
    public let displays: [DisplayInfo]
    public let pointerDisplay: DisplayInfo
    public let generation: UInt64
    public var primary: DisplayInfo { displays[0] }
    public var layoutVersion: UInt64 { primary.layoutVersion }

    public static func current() throws -> DisplayLayout {
        // Sleeping displays are online but not "active"; with every display asleep (user away, night)
        // the active list is empty. Fall back to the online list so the layout stays valid.
        var count: UInt32 = 0
        let query = CGGetActiveDisplayList(0, nil, &count)
        guard query == .success else { throw GeometryError.displayQueryFailed(query) }
        var ids: [CGDirectDisplayID]
        if count > 0 {
            ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            let result = CGGetActiveDisplayList(count, &ids, &count)
            guard result == .success else { throw GeometryError.displayQueryFailed(result) }
        } else {
            let q = CGGetOnlineDisplayList(0, nil, &count)
            guard q == .success else { throw GeometryError.displayQueryFailed(q) }
            guard count > 0 else { throw GeometryError.invalidLayout }
            ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
            let result = CGGetOnlineDisplayList(count, &ids, &count)
            guard result == .success else { throw GeometryError.displayQueryFailed(result) }
            // Mirrored secondaries share the primary's pixels; keep one per mirror set.
            ids = ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }
            count = UInt32(ids.count)
        }
        let screens = try ids.prefix(Int(count)).map { id in
            guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else {
                throw GeometryError.invalidLayout
            }
            return (id, CGDisplayBounds(id), CGFloat(mode.pixelWidth) / CGFloat(mode.width))
        }
        return try DisplayLayout(primaryID: CGMainDisplayID(), screens: screens,
                                 pointer: CGEvent(source: nil)?.location, fence: .live)
    }

    public init(primaryID: CGDirectDisplayID,
                screens: [(id: CGDirectDisplayID, frame: CGRect, scale: CGFloat)],
                pointer: CGPoint? = nil, fence: DisplayFrameFence = .synthetic) throws {
        guard let primary = screens.first(where: { $0.id == primaryID }),
              Set(screens.map(\.id)).count == screens.count,
              screens.allSatisfy({ $0.frame.isUsable && $0.scale.isFinite && $0.scale > 0 })
        else { throw GeometryError.invalidLayout }

        let ordered = [primary] + screens.filter { $0.id != primaryID }.sorted { $0.id < $1.id }
        // Stable across repeated queries, regardless of CG's enumeration order.
        var version: UInt64 = 0xcbf29ce484222325
        for screen in ordered {
            let f = screen.frame
            version = (version ^ UInt64(screen.id)) &* 0x100000001b3
            for v in [f.minX, f.minY, f.width, f.height, screen.scale] {
                version = (version ^ Double(v).bitPattern) &* 0x100000001b3
            }
        }
        let displays = ordered.map {
            DisplayInfo(displayID: $0.id, frame: $0.frame, backingScale: $0.scale, layoutVersion: version)
        }
        self.displays = displays
        pointerDisplay = pointer.flatMap { point in displays.first { $0.frame.contains(point) } } ?? displays[0]
        generation = fence.observe(version: version, pointerID: pointerDisplay.displayID)
    }

    public func isCurrent(_ frame: FrameMeta) -> Bool {
        frame.layoutVersion == layoutVersion && displays.contains { $0.displayID == frame.displayID }
    }

    // The global coordinate spaces differ by a reflection about the primary
    // display's horizontal midline. This is its own inverse, even on other screens.
    public func quartzToAppKit(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: primary.frame.height - point.y)
    }

    public func appKitToQuartz(_ point: CGPoint) -> CGPoint { quartzToAppKit(point) }

    public func quartzToAppKit(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: primary.frame.height - rect.maxY, width: rect.width, height: rect.height)
    }

    public func appKitToQuartz(_ rect: CGRect) -> CGRect { quartzToAppKit(rect) }
}

private extension CGSize {
    var isUsable: Bool { width.isFinite && height.isFinite && width > 0 && height > 0 }
}

private extension CGRect {
    var isUsable: Bool { size.isUsable && !isInfinite && maxX.isFinite && maxY.isFinite }
}
