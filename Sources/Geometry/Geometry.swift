import CoreGraphics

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

public struct DisplayLayout: Sendable {
    public let displays: [DisplayInfo]
    public var primary: DisplayInfo { displays[0] }
    public var layoutVersion: UInt64 { primary.layoutVersion }

    public static func current() throws -> DisplayLayout {
        var count: UInt32 = 0
        let query = CGGetActiveDisplayList(0, nil, &count)
        guard query == .success else { throw GeometryError.displayQueryFailed(query) }
        guard count > 0 else { throw GeometryError.invalidLayout }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        let result = CGGetActiveDisplayList(count, &ids, &count)
        guard result == .success else { throw GeometryError.displayQueryFailed(result) }
        let screens = try ids.prefix(Int(count)).map { id in
            guard let mode = CGDisplayCopyDisplayMode(id), mode.width > 0 else {
                throw GeometryError.invalidLayout
            }
            return (id, CGDisplayBounds(id), CGFloat(mode.pixelWidth) / CGFloat(mode.width))
        }
        return try DisplayLayout(primaryID: CGMainDisplayID(), screens: screens)
    }

    public init(primaryID: CGDirectDisplayID,
                screens: [(id: CGDirectDisplayID, frame: CGRect, scale: CGFloat)]) throws {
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
        displays = ordered.map {
            DisplayInfo(displayID: $0.id, frame: $0.frame, backingScale: $0.scale, layoutVersion: version)
        }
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
