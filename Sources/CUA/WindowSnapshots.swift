import Foundation
import CoreGraphics
import ImageIO
@preconcurrency import ScreenCaptureKit
import UpdraftCore

// The MCP executable links CUA without the recorder or its capture pipeline.
enum WindowSnapshots {
    private static func size(_ width: CGFloat, _ height: CGFloat) -> (Int, Int) {
        let ratio = min(1, 1280 / max(width, height))
        return (max(1, Int((width * ratio).rounded())), max(1, Int((height * ratio).rounded())))
    }

    static func capture(pid: pid_t) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let target = content.windows.filter({
            $0.owningApplication?.processID == pid && $0.windowLayer == 0 && !$0.frame.isEmpty
        }).max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }),
              let owner = target.owningApplication else { throw CUAError.failure("找不到目标应用的主窗口") }
        guard pid != getpid(), !owner.bundleIdentifier.isEmpty,
              owner.bundleIdentifier != Bundle.main.bundleIdentifier,
              !SafetyGate().deniedApps.contains(owner.bundleIdentifier) else {
            throw CUAError.failure("目标应用不允许截图")
        }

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
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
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
