import Foundation
import ApplicationServices
import CoreGraphics
@preconcurrency import ScreenCaptureKit

// CUA and Capture are independent targets. Keep their window selection rules in sync.
struct WindowChoice {
    let id: CGWindowID?
    let title: String?
    let frame: CGRect

    // The symbol is optional. Never use an AX handle's hash as a WindowServer ID.
    private typealias GetWindow = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private static let getWindow: GetWindow? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: GetWindow.self)
    }()

    static func number(_ window: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        if getWindow?(window, &id) == .success, id != 0 { return id }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXWindowNumber" as CFString, &value) == .success,
              let number = (value as? NSNumber)?.uint32Value, number != 0 else { return nil }
        return number
    }

    static func preferredIDs(pid: pid_t) -> [CGWindowID] {
        guard AXIsProcessTrusted() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        let keys = [kAXFocusedWindowAttribute, kAXMainWindowAttribute]
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(app, keys as CFArray, [], &result) == .success,
              let windows = result as? [AnyObject] else { return [] }
        return windows.compactMap { value in
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return number(value as! AXUIElement)
        }
    }

    static func select<T>(_ windows: [T], preferred: [CGWindowID], displays: [CGRect],
                          describe: (T) -> WindowChoice) -> T? {
        // Stage Manager may report tiny frames even for real document windows.
        for id in preferred where id != 0 {
            if let match = windows.first(where: { describe($0).id == id }) { return match }
        }
        return windows.filter { window in
            let info = describe(window), rect = info.frame
            guard rect.width >= 60, rect.height >= 60 else { return false }
            if info.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
               rect.width >= 5 * rect.height,
               displays.contains(where: { abs(rect.minY - $0.minY) <= 2 &&
                   abs(rect.minX - $0.minX) <= 2 && abs(rect.width - $0.width) <= 2 }) { return false }
            return true
        }.max {
            let a = describe($0).frame, b = describe($1).frame
            return a.width * a.height < b.width * b.height
        }
    }
}

/// Enumeration is separate from pixel access so exclusions can be checked first.
public protocol WindowCaptureSource: Sendable {
    func windows(pid: Int32) async throws -> [CaptureWindow]
    func preferredWindowIDs(pid: Int32) -> [CGWindowID]
}

public extension WindowCaptureSource {
    func preferredWindowIDs(pid: Int32) -> [CGWindowID] { [] }
}

public struct CaptureWindow: Sendable {
    let pid: Int32
    let bundleID: String
    let layer: Int
    let frame: CGRect
    let isOnScreen: Bool
    let windowID: CGWindowID?
    let title: String?
    let capture: @Sendable (Int) async throws -> CGImage

    public init(pid: Int32, bundleID: String, layer: Int, frame: CGRect, isOnScreen: Bool,
                windowID: CGWindowID? = nil, title: String? = nil,
                capture: @escaping @Sendable (_ maxLongEdge: Int) async throws -> CGImage) {
        self.pid = pid
        self.bundleID = bundleID
        self.layer = layer
        self.frame = frame
        self.isOnScreen = isOnScreen
        self.windowID = windowID
        self.title = title
        self.capture = capture
    }

    var area: CGFloat { frame.width * frame.height }
}

struct KitWindowSource: WindowCaptureSource {
    func preferredWindowIDs(pid: Int32) -> [CGWindowID] { WindowChoice.preferredIDs(pid: pid) }

    func windows(pid: Int32) async throws -> [CaptureWindow] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        return content.windows.compactMap { window in
            guard let app = window.owningApplication, app.processID == pid else { return nil }
            return CaptureWindow(pid: pid, bundleID: app.bundleIdentifier, layer: Int(window.windowLayer),
                                 frame: window.frame, isOnScreen: window.isOnScreen,
                                 windowID: window.windowID, title: window.title) { limit in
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
