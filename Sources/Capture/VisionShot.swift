import CoreGraphics
import CoreText
import CoreVideo
import Foundation
import Geometry
import ImageIO
import UpdraftCore

public enum VisionRequest: Sendable, Equatable {
    case aroundPoint(CGPoint, size: CGSize = CGSize(width: 640, height: 400))
    case rect(CGRect, padding: CGFloat = 24)
    case display(containing: CGPoint? = nil)
    case window(pid: Int32, windowID: CGWindowID? = nil)
    case composite
}

public enum VisionError: Error, Equatable {
    case staleDisplay, missingFrame, screenUnavailable, outsideImage, invalidRequest, encodingFailed
}

public struct ShotRegion: Sendable, Equatable {
    public let displayID: UInt32
    public let imageRect: CGRect
    public let quartzRegion: CGRect
    /// Pixels per global point. Independent axes account for integer raster sizes.
    public var scale: CGSize {
        CGSize(width: imageRect.width / quartzRegion.width, height: imageRect.height / quartzRegion.height)
    }
}

public struct VisionShot: Sendable {
    public let jpeg: Data
    /// Row-major 32×32 luminance of the rendered shot, before JPEG compression.
    public let gray: [UInt8]
    public let generation: UInt64
    /// Display geometry (frames and scales) when captured. Coordinates stay valid while it is unchanged —
    /// unlike `generation`, which also moves when the pointer crosses to another display.
    public let layoutVersion: UInt64
    public let regions: [ShotRegion]
    public let pixelSize: CGSize
    public let windowID: CGWindowID?
    public let windowTitle: String?
    /// Window sizes in points, independent of JPEG resolution.
    public let axSize: CGSize?
    public let scSize: CGSize?
    public var isThumbnail: Bool { WindowChoice.isThumbnail(scSize: scSize, axSize: axSize) }
    public var note: String? {
        isThumbnail ? "窗口可能在台前调度侧栏，只有缩略图，请以元素树为准" : nil
    }
    fileprivate let capturedAt: Date
    fileprivate let currentLayout: @Sendable () throws -> DisplayLayout
    fileprivate let coordinatesValid: Bool

    public func toGlobal(_ imagePoint: CGPoint) throws -> CGPoint {
        // Only a real geometry change invalidates pixels→points. The user moving the mouse to the other screen
        // while we annotate must not (two displays: every overlay used to fail with staleDisplay).
        guard let layout = try? currentLayout(), layout.layoutVersion == layoutVersion else {
            throw VisionError.staleDisplay
        }
        guard coordinatesValid, !isThumbnail,
              let region = regions.first(where: { $0.imageRect.contains(imagePoint) }) else {
            throw VisionError.outsideImage
        }
        return CGPoint(x: region.quartzRegion.minX + (imagePoint.x - region.imageRect.minX) / region.scale.width,
                       y: region.quartzRegion.minY + (imagePoint.y - region.imageRect.minY) / region.scale.height)
    }

    /// EncodedFrame carries only the primary tile's scale. For targeting, retain
    /// this shot and call toGlobal so the generation and tile bounds are checked.
    public func encodedFrame(includeH264: Bool) throws -> EncodedFrame {
        try encodedFrame(includeH264: includeH264, encodeStill: H264Encoder.encodeStill)
    }

    func encodedFrame(includeH264: Bool, encodeStill: (CVPixelBuffer) throws -> Data) throws -> EncodedFrame {
        let primary = regions[0]
        return EncodedFrame(jpeg: jpeg, capturedAt: capturedAt, displayID: primary.displayID,
                            pixelWidth: Int(pixelSize.width), pixelHeight: Int(pixelSize.height),
                            pointsPerPixel: 1 / primary.scale.width,
                            h264AnnexB: includeH264 ? try videoStill(encodeStill) : nil)
    }

    private func videoStill(_ encodeStill: (CVPixelBuffer) throws -> Data) throws -> Data {
        // Never retain SCK buffers in an exported shot. Decode only for video-only consumers.
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw VisionError.encodingFailed }
        let w = max(16, (Int(pixelSize.width) + 1) & ~1)
        let h = max(16, (Int(pixelSize.height) + 1) & ~1)
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess,
              let buffer else { throw VisionError.encodingFailed }
        // Pad only the right/bottom edges for 4:2:0. Never shift the image's top-left origin.
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { throw VisionError.encodingFailed }
        do {
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            guard let base = CVPixelBufferGetBaseAddress(buffer),
                  let context = CGContext(data: base, width: w, height: h, bitsPerComponent: 8,
                                          bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bgra.rawValue)
            else { throw VisionError.encodingFailed }
            context.fill(CGRect(x: 0, y: 0, width: w, height: h))
            context.draw(image, in: CGRect(origin: CGPoint(x: 0, y: CGFloat(h) - pixelSize.height), size: pixelSize))
        }
        return try encodeStill(buffer)
    }
}

private let bgra = CGBitmapInfo.byteOrder32Little.union(CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue))

extension RawFrame {
    /// The provider borrows SCK memory only while the synchronous bitmap draw holds the lock.
    func draw(crop: CGRect, into target: CGRect, context: CGContext) throws {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { throw VisionError.encodingFailed }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let provider = CGDataProvider(dataInfo: nil, data: base, size: h * stride, releaseData: { _, _, _ in }),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: stride,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bgra, provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent),
              let part = image.cropping(to: crop.integral) else { throw VisionError.encodingFailed }
        let sx = target.width / crop.width, sy = target.height / crop.height
        context.saveGState()
        context.clip(to: target)
        context.draw(part, in: CGRect(x: target.minX - (crop.minX - crop.integral.minX) * sx,
                                      y: target.minY - (crop.integral.maxY - crop.maxY) * sy,
                                      width: CGFloat(part.width) * sx, height: CGFloat(part.height) * sy))
        context.restoreGState()
    }
}

actor VisionRenderer {
    private struct Tile {
        let raw: RawFrame
        let crop: CGRect
        let region: ShotRegion
        let number: Int
    }

    func render(_ request: VisionRequest, maxLongEdge: Int, quality: Double,
                layout: DisplayLayout, frames: [UInt32: RawFrame],
                currentLayout: @escaping @Sendable () throws -> DisplayLayout,
                windowSource: any WindowCaptureSource, excluding: Set<String>,
                displaySource: any DisplayCaptureSource) async throws -> VisionShot {
        try Task.checkCancellation()
        guard maxLongEdge > 0, (0...1).contains(quality) else { throw VisionError.invalidRequest }
        let selected: DisplayInfo
        let crop: CGRect
        switch request {
        case .window(let pid, let windowID):
            guard pid > 0 else { throw VisionError.invalidRequest }
            let policy = ScreenPolicy(excluding: excluding)
            let windows = try await windowSource.windows(pid: pid)
            let candidates = windows.filter {
                $0.pid == pid && $0.layer == 0 && !$0.frame.isEmpty && !$0.frame.isInfinite &&
                $0.area.isFinite && policy.allows(pid: $0.pid, bundle: $0.bundleID)
            }
            guard !candidates.isEmpty else { throw VisionError.missingFrame }
            let preferred = windowID.flatMap { id in candidates.contains { $0.windowID == id } ? [id] : nil }
                ?? windowSource.preferredWindowIDs(pid: pid)
            guard let window = WindowChoice.select(candidates, preferred: preferred, displays: layout.displays.map(\.frame),
                                                   describe: { .init(id: $0.windowID, title: $0.title, frame: $0.frame) })
            else { throw VisionError.missingFrame }
            try Task.checkCancellation()
            let axSize = window.windowID.flatMap { windowSource.axSize(pid: pid, windowID: $0) }
            let original = try await window.capture(maxLongEdge)
            try Task.checkCancellation()
            let canvas = try Self.windowCanvas(original, maxLongEdge: maxLongEdge)
            let gray = try GraySample.make(bgra: canvas)
            guard let image = canvas.makeImage() else { throw VisionError.encodingFailed }
            let size = CGSize(width: image.width, height: image.height)
            func overlap(_ display: DisplayInfo) -> CGFloat {
                let rect = window.frame.intersection(display.frame)
                return rect.isEmpty ? 0 : rect.width * rect.height
            }
            let display = layout.displays.max { overlap($0) < overlap($1) } ?? layout.primary
            let region = ShotRegion(displayID: display.displayID, imageRect: CGRect(origin: .zero, size: size),
                                    quartzRegion: window.frame)
            let valid = window.isOnScreen && overlap(display) > 0
            return VisionShot(jpeg: try Self.jpeg(image, quality: quality), gray: gray, generation: layout.generation, layoutVersion: layout.layoutVersion,
                              regions: [region], pixelSize: size, windowID: window.windowID, windowTitle: window.title,
                              axSize: axSize, scSize: window.frame.size,
                              capturedAt: Date(), currentLayout: currentLayout,
                              coordinatesValid: valid)
        case .composite, .display(nil):
            selected = layout.pointerDisplay
            crop = selected.frame
        case .display(let point?):
            guard let display = layout.displays.first(where: { $0.frame.contains(point) }) else {
                throw VisionError.outsideImage
            }
            selected = display
            crop = display.frame
        case .aroundPoint(let point, let size):
            guard size.width > 0, size.height > 0, size.width.isFinite, size.height.isFinite else {
                throw VisionError.invalidRequest
            }
            guard let display = layout.displays.first(where: { $0.frame.contains(point) }) else {
                throw VisionError.outsideImage
            }
            selected = display
            crop = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                          width: size.width, height: size.height)
        case .rect(let rect, let padding):
            guard !rect.isEmpty, !rect.isInfinite, rect.maxX.isFinite, rect.maxY.isFinite,
                  padding.isFinite, padding >= 0 else { throw VisionError.invalidRequest }
            crop = rect.insetBy(dx: -padding, dy: -padding)
            // A straddling AX element belongs to the display with the largest overlap.
            func area(_ display: DisplayInfo) -> CGFloat {
                let overlap = rect.intersection(display.frame)
                return overlap.isEmpty ? 0 : overlap.width * overlap.height
            }
            guard let display = layout.displays.max(by: { area($0) < area($1) }), area(display) > 0 else {
                throw VisionError.outsideImage
            }
            selected = display
        }

        var available = frames
        let requested = request == .composite ? layout.displays : [selected]
        let now = Date()
        let needed = requested.filter { display in
            guard let raw = frames[display.displayID] else { return true }
            return !(0...0.5).contains(now.timeIntervalSince(raw.capturedAt))
        }
        if !needed.isEmpty {
            let fresh = try await displaySource.capture(needed, excluding: excluding)
            try Task.checkCancellation()
            // A failed tile must not fall back to a stale frame.
            for display in needed { available[display.displayID] = fresh[display.displayID] }
        }

        func tile(_ display: DisplayInfo, rect: CGRect, origin: CGPoint, thumbnail: Bool) throws -> Tile {
            guard let raw = available[display.displayID] else { throw VisionError.missingFrame }
            guard layout.isCurrent(raw.meta), raw.meta.displayID == display.displayID else {
                throw VisionError.staleDisplay
            }
            let clipped = rect.intersection(display.frame).intersection(raw.meta.quartzRegion)
            guard !clipped.isEmpty, raw.meta.pixelSize == CGSize(width: CVPixelBufferGetWidth(raw.buffer),
                                                                  height: CVPixelBufferGetHeight(raw.buffer))
            else { throw VisionError.missingFrame }
            let a = raw.meta.quartzToPixel(clipped.origin)
            let b = raw.meta.quartzToPixel(CGPoint(x: clipped.maxX, y: clipped.maxY))
            let size = CGSize(width: b.x - a.x, height: b.y - a.y)
            guard size.width > 0, size.height > 0 else { throw VisionError.invalidRequest }
            let factor = min(1, thumbnail ? 180 / size.height : CGFloat(maxLongEdge) / max(size.width, size.height))
            let pixels = CGSize(width: max(1, (size.width * factor).rounded()),
                                height: max(1, (size.height * factor).rounded()))
            let region = ShotRegion(displayID: display.displayID, imageRect: CGRect(origin: origin, size: pixels),
                                    quartzRegion: clipped)
            return Tile(raw: raw, crop: CGRect(origin: a, size: size), region: region,
                        number: (layout.displays.firstIndex(of: display) ?? 0) + 1)
        }
        let main = try tile(selected, rect: crop, origin: .zero, thumbnail: false)
        var tiles = [main]
        if request == .composite {
            var y: CGFloat = 0
            for display in layout.displays where display.displayID != selected.displayID {
                let origin = CGPoint(x: main.region.imageRect.maxX, y: y)
                let thumb = try tile(display, rect: display.frame, origin: origin, thumbnail: true)
                tiles.append(thumb)
                y = thumb.region.imageRect.maxY
            }
        }
        let bounds = tiles.reduce(CGRect.null) { $0.union($1.region.imageRect) }
        guard let canvas = CGContext(data: nil, width: Int(bounds.width), height: Int(bounds.height),
                                     bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: bgra.rawValue) else { throw VisionError.encodingFailed }
        canvas.fill(bounds)
        canvas.interpolationQuality = .high
        for (index, tile) in tiles.enumerated() {
            let rect = tile.region.imageRect
            let target = CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height)
            try tile.raw.draw(crop: tile.crop, into: target, context: canvas)
            if index > 0 { Self.badge(tile.number, target: target, context: canvas) }
        }
        let gray = try GraySample.make(bgra: canvas)
        guard let image = canvas.makeImage() else { throw VisionError.encodingFailed }
        return VisionShot(jpeg: try Self.jpeg(image, quality: quality), gray: gray, generation: layout.generation, layoutVersion: layout.layoutVersion,
                          regions: tiles.map(\.region), pixelSize: bounds.size, windowID: nil, windowTitle: nil,
                          axSize: nil, scSize: nil, capturedAt: main.raw.capturedAt,
                          currentLayout: currentLayout, coordinatesValid: true)
    }

    private static func windowCanvas(_ image: CGImage, maxLongEdge: Int) throws -> CGContext {
        let edge = max(image.width, image.height)
        let scale = min(1, CGFloat(maxLongEdge) / CGFloat(edge))
        let width = max(1, Int((CGFloat(image.width) * scale).rounded()))
        let height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bgra.rawValue)
        else { throw VisionError.encodingFailed }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context
    }

    private static func jpeg(_ image: CGImage, quality: Double) throws -> Data {
        let jpeg = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil)
        else { throw VisionError.encodingFailed }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw VisionError.encodingFailed }
        return jpeg as Data
    }

    private static func badge(_ number: Int, target: CGRect, context: CGContext) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: target)
        context.translateBy(x: target.minX, y: target.maxY - 22)
        context.setFillColor(gray: 0, alpha: 0.85)
        context.fill(CGRect(x: 0, y: 0, width: 30, height: 22))
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("Helvetica-Bold" as CFString, 15, nil),
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1)
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: String(number), attributes: attributes))
        context.textPosition = CGPoint(x: 15 - CTLineGetTypographicBounds(line, nil, nil, nil) / 2, y: 5)
        CTLineDraw(line, context)
    }
}
