import Foundation
import ApplicationServices
import CoreGraphics
import ImageIO
@preconcurrency import ScreenCaptureKit
import UpdraftCore

public struct WindowSnapshot: Sendable {
    public let jpeg: Data
    public let windowID: CGWindowID?
    public let windowTitle: String?
}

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

// The MCP executable links CUA without the recorder or its capture pipeline.
enum WindowSnapshots {
    private static func size(_ width: CGFloat, _ height: CGFloat) -> (Int, Int) {
        let ratio = min(1, 1280 / max(width, height))
        return (max(1, Int((width * ratio).rounded())), max(1, Int((height * ratio).rounded())))
    }

    static func capture(pid: pid_t, windowID: CGWindowID?) async throws -> WindowSnapshot {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let candidates = content.windows.filter {
            $0.owningApplication?.processID == pid && $0.windowLayer == 0 && !$0.frame.isEmpty && !$0.frame.isInfinite
        }
        // Check the process before asking AX for any of its window attributes.
        guard let owner = candidates.first?.owningApplication else { throw CUAError.failure("找不到目标应用的主窗口") }
        guard pid != getpid(), !owner.bundleIdentifier.isEmpty,
              owner.bundleIdentifier != Bundle.main.bundleIdentifier,
              !SafetyGate().deniedApps.contains(owner.bundleIdentifier) else {
            throw CUAError.failure("目标应用不允许截图")
        }
        let preferred = windowID.flatMap { id in candidates.contains { $0.windowID == id } ? [id] : nil }
            ?? WindowChoice.preferredIDs(pid: pid)
        guard let target = WindowChoice.select(candidates, preferred: preferred, displays: content.displays.map(\.frame),
                                               describe: { .init(id: $0.windowID, title: $0.title, frame: $0.frame) }),
              target.owningApplication?.bundleIdentifier == owner.bundleIdentifier
        else { throw CUAError.failure("找不到目标应用的主窗口") }

        let filter = SCContentFilter(desktopIndependentWindow: target)
        let scale = CGFloat(filter.pointPixelScale)
        let contentSize = filter.contentRect.isEmpty ? target.frame.size : filter.contentRect.size
        let width = contentSize.width * scale, height = contentSize.height * scale
        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            throw CUAError.failure("目标窗口尺寸无效")
        }
        let config = SCStreamConfiguration()
        (config.width, config.height) = size(width, height)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        try Task.checkCancellation()
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        try Task.checkCancellation()
        return try WindowSnapshot(jpeg: jpeg(image), windowID: target.windowID, windowTitle: target.title)
    }

    static func jpeg(_ image: CGImage) throws -> Data {
        let (w, h) = size(CGFloat(image.width), CGFloat(image.height))
        let output: CGImage
        if w != image.width || h != image.height {
            guard let canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
                throw CUAError.failure("无法创建截图画布")
            }
            canvas.interpolationQuality = .high
            canvas.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let scaled = canvas.makeImage() else { throw CUAError.failure("窗口截图缩放失败") }
            output = scaled
        } else {
            output = image
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)
        else { throw CUAError.failure("无法创建 JPEG 编码器") }
        CGImageDestinationAddImage(destination, output, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CUAError.failure("窗口截图编码失败") }
        return data as Data
    }
}
