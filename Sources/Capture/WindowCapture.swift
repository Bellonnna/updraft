import Foundation
import CoreGraphics
@preconcurrency import ScreenCaptureKit

/// Enumeration is separate from pixel access so exclusions can be checked first.
public protocol WindowCaptureSource: Sendable {
    func windows(pid: Int32) async throws -> [CaptureWindow]
}

public struct CaptureWindow: Sendable {
    let pid: Int32
    let bundleID: String
    let layer: Int
    let frame: CGRect
    let isOnScreen: Bool
    let capture: @Sendable (Int) async throws -> CGImage

    public init(pid: Int32, bundleID: String, layer: Int, frame: CGRect, isOnScreen: Bool,
                capture: @escaping @Sendable (_ maxLongEdge: Int) async throws -> CGImage) {
        self.pid = pid
        self.bundleID = bundleID
        self.layer = layer
        self.frame = frame
        self.isOnScreen = isOnScreen
        self.capture = capture
    }

    var area: CGFloat { frame.width * frame.height }
}

struct KitWindowSource: WindowCaptureSource {
    func windows(pid: Int32) async throws -> [CaptureWindow] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.windows.compactMap { window in
            guard let app = window.owningApplication, app.processID == pid else { return nil }
            return CaptureWindow(pid: pid, bundleID: app.bundleIdentifier, layer: Int(window.windowLayer),
                                 frame: window.frame, isOnScreen: window.isOnScreen) { limit in
                let filter = SCContentFilter(desktopIndependentWindow: window)
                // Stage Manager can shrink the desktop representation. Size the
                // screenshot from the independent content, not the desktop frame.
                let size = filter.contentRect.isEmpty ? window.frame.size : filter.contentRect.size
                let scale = min(CGFloat(filter.pointPixelScale), CGFloat(limit) / max(size.width, size.height))
                guard scale > 0, scale.isFinite else { throw VisionError.missingFrame }
                let config = SCStreamConfiguration()
                config.width = max(1, Int((size.width * scale).rounded()))
                config.height = max(1, Int((size.height * scale).rounded()))
                config.showsCursor = false
                config.ignoreShadowsSingleWindow = true
                config.ignoreGlobalClipSingleWindow = true
                try Task.checkCancellation()
                return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            }
        }
    }
}
