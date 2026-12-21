import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import ImageIO
@preconcurrency import ScreenCaptureKit
import UpdraftCore

public struct WindowSnapshot: Sendable {
    public let jpeg: Data
    public let windowID: CGWindowID?
    public let windowTitle: String?
    public let isOnScreen: Bool?
    /// Window sizes in points, independent of JPEG resolution.
    public let axSize: CGSize?
    public let scSize: CGSize?
    public var isThumbnail: Bool { WindowChoice.isThumbnail(scSize: scSize, axSize: axSize) }

    init(jpeg: Data, windowID: CGWindowID?, windowTitle: String?, axSize: CGSize? = nil, scSize: CGSize? = nil,
         isOnScreen: Bool? = nil) {
        self.jpeg = jpeg
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.isOnScreen = isOnScreen
        self.axSize = axSize
        self.scSize = scSize
    }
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

    private static func axWindows(pid: pid_t, includeAll: Bool) -> [AXUIElement] {
        guard AXIsProcessTrusted() else { return [] }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        var keys = [kAXFocusedWindowAttribute, kAXMainWindowAttribute]
        if includeAll { keys.append(kAXWindowsAttribute) }
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(app, keys as CFArray, [], &result) == .success,
              let windows = result as? [AnyObject] else { return [] }
        var ordered = windows.prefix(2).compactMap { value -> AXUIElement? in
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        if includeAll, let all = windows.last as? [AXUIElement] { ordered += all }
        return ordered
    }

    static func preferredIDs(pid: pid_t) -> [CGWindowID] {
        axWindows(pid: pid, includeAll: false).compactMap(number)
    }

    static func axSize(pid: pid_t, windowID: CGWindowID) -> CGSize? {
        // The focus may have moved since selection. Only trust this exact window.
        guard let window = axWindows(pid: pid, includeAll: true).first(where: { number($0) == windowID })
        else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.15)
        var value: CFTypeRef?
        var size = CGSize.zero
        guard AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cgSize, &size),
              size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        return size
    }

    // Compare points before applying the display scale or the JPEG size limit.
    static func isThumbnail(scSize: CGSize?, axSize: CGSize?) -> Bool {
        guard let scSize, let axSize, scSize.width > 0, scSize.height > 0,
              axSize.width > 0, axSize.height > 0,
              scSize.width.isFinite, scSize.height.isFinite, axSize.width.isFinite, axSize.height.isFinite
        else { return false }
        return scSize.width < axSize.width / 2 || scSize.height < axSize.height / 2
    }

    static func mostlyOffscreen(_ frame: CGRect, displays: [CGRect]) -> Bool {
        guard !frame.isEmpty, !displays.isEmpty else { return false }
        // Count portions on either side of a display seam, ignoring mirrored duplicates.
        let visible = Set(displays).reduce(CGFloat.zero) { sum, display in
            let part = frame.intersection(display)
            return sum + part.width * part.height
        }
        return visible < frame.width * frame.height / 2
    }

    static func isStrip(_ frame: CGRect, axSize: CGSize?, displays: [CGRect]) -> Bool {
        if isThumbnail(scSize: frame.size, axSize: axSize) { return true }
        // A small palette and a full window on another Space are both valid.
        guard axSize == nil, frame.width < 320, frame.height < 240 else { return false }
        return mostlyOffscreen(frame, displays: displays)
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

/// Bounded to avoid retaining windows indefinitely as the user switches apps.
/// Slow SCK calls run outside the cache. A late failure can't evict a newer entry.
actor ProgressFilterCache<Value: AnyObject & Sendable> {
    private struct Key: Hashable {
        let pid: pid_t
        let id: CGWindowID
    }
    private var entries: [(Key, Value)] = []
    private let current: @Sendable (pid_t, CGWindowID, Value) -> Bool

    init(ownerPID: @escaping @Sendable (CGWindowID) -> pid_t? = WindowSnapshots.ownerPID) {
        self.current = { pid, id, _ in ownerPID(id) == pid }
    }

    init(current: @escaping @Sendable (pid_t, CGWindowID, Value) -> Bool) {
        self.current = current
    }

    func get(pid: pid_t, id: CGWindowID) -> Value? {
        let key = Key(pid: pid, id: id)
        guard let i = entries.firstIndex(where: { $0.0 == key }) else { return nil }
        let item = entries.remove(at: i)
        // A cached SCWindow can outlive the window, even in the same app launch.
        guard current(pid, id, item.1) else { return nil }
        entries.append(item)
        return item.1
    }

    func insert(_ value: Value, pid: pid_t, id: CGWindowID) {
        let key = Key(pid: pid, id: id)
        entries.removeAll { $0.0 == key }
        if entries.count >= 8 { entries.removeFirst() }
        entries.append((key, value))
    }

    func invalidate(_ value: Value) { entries.removeAll { $0.1 === value } }
}

// The MCP executable links CUA without the recorder or its capture pipeline.
enum WindowSnapshots {
    struct ThumbnailError: Error, CustomStringConvertible {
        let windowID: CGWindowID
        var description: String {
            "窗口可能在台前调度侧栏，只有缩略图，无法可靠识别。请让用户把窗口切到前台后重试。"
        }
    }

    /// SCK's output dimensions are configurable. Compare the source in points
    /// before resizing to a JPEG or a 32×32 progress sample.
    struct CaptureGeometry: Sendable {
        let frame: CGRect
        let contentSize: CGSize
        let axSize: CGSize?
        let displays: [CGRect]

        func validate(windowID: CGWindowID, live: WebWindow?) throws {
            if WindowChoice.isStrip(frame, axSize: axSize, displays: displays) ||
                WindowChoice.isThumbnail(scSize: contentSize, axSize: axSize ?? frame.size) {
                throw ThumbnailError(windowID: windowID)
            }
            guard let bounds = live?.bounds, !bounds.isEmpty else {
                throw CUAError.failure("无法核验截图窗口的归属或尺寸")
            }
            if WindowChoice.isStrip(bounds, axSize: axSize, displays: displays) {
                throw ThumbnailError(windowID: windowID)
            }
            guard abs(bounds.width - frame.width) <= 2, abs(bounds.height - frame.height) <= 2 else {
                throw CUAError.failure("截图期间窗口尺寸已变化，请重新读取窗口")
            }
        }
    }

    static func ownerPID(_ id: CGWindowID) -> pid_t? {
        guard id != kCGNullWindowID,
              let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [NSDictionary],
              let row = windows.first,
              (row[kCGWindowNumber] as? NSNumber)?.uint32Value == id else { return nil }
        return (row[kCGWindowOwnerPID] as? NSNumber)?.int32Value
    }

    // The filter is constructed once and never mutated after publication.
    private final class ProgressTarget: @unchecked Sendable {
        let window: SCWindow
        let filter: SCContentFilter
        let launchDate: Date?
        let geometry: CaptureGeometry

        init(_ window: SCWindow, pid: pid_t, launchDate: Date?, displays: [CGRect]) throws {
            self.window = window
            filter = SCContentFilter(desktopIndependentWindow: window)
            self.launchDate = launchDate
            let contentSize = filter.contentRect.isEmpty ? window.frame.size : filter.contentRect.size
            geometry = CaptureGeometry(frame: window.frame, contentSize: contentSize,
                                       axSize: WindowChoice.axSize(pid: pid, windowID: window.windowID),
                                       displays: displays)
            try validate(pid: pid)
        }

        func validate(pid: pid_t) throws {
            try geometry.validate(windowID: window.windowID, live: WebWindow.live(pid: pid, number: window.windowID))
        }
    }

    // A window can enter the strip while retaining its PID and WindowServer ID.
    // Recheck both owner and dimensions in one WindowServer query, never AX on a hit.
    private static let targets = ProgressFilterCache<ProgressTarget>(current: { pid, _, entry in
        (try? entry.validate(pid: pid)) != nil
    })
    private static func size(_ width: CGFloat, _ height: CGFloat) -> (Int, Int) {
        let ratio = min(1, 1280 / max(width, height))
        return (max(1, Int((width * ratio).rounded())), max(1, Int((height * ratio).rounded())))
    }

    private static func targetWindow(pid: pid_t, windowID: CGWindowID?, pinned: Bool,
                                     launchDate: Date?) async throws -> ProgressTarget {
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
        if pinned {
            guard let target = candidates.first(where: { $0.windowID == windowID }),
                  target.owningApplication?.bundleIdentifier == owner.bundleIdentifier
            else { throw CUAError.failure("原窗口已关闭") }
            return try ProgressTarget(target, pid: pid, launchDate: launchDate, displays: content.displays.map(\.frame))
        }
        let preferred = windowID.flatMap { id in candidates.contains { $0.windowID == id } ? [id] : nil }
            ?? WindowChoice.preferredIDs(pid: pid)
        guard let target = WindowChoice.select(candidates, preferred: preferred, displays: content.displays.map(\.frame),
                                               describe: { .init(id: $0.windowID, title: $0.title, frame: $0.frame) }),
              target.owningApplication?.bundleIdentifier == owner.bundleIdentifier
        else { throw CUAError.failure("找不到目标应用的主窗口") }

        return try ProgressTarget(target, pid: pid, launchDate: launchDate, displays: content.displays.map(\.frame))
    }

    static func progressImage(pid: pid_t, windowID: CGWindowID) async throws -> CGImage? {
        guard CGPreflightScreenCaptureAccess(), !SessionState.screenLocked,
              let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
        let launch = app.launchDate
        let size = (WindowSignature.side, WindowSignature.side)
        if let cached = await targets.get(pid: pid, id: windowID) {
            if cached.launchDate == launch, cached.window.owningApplication?.bundleIdentifier == app.bundleIdentifier {
                do { return try await image(cached, pid: pid, size: size) }
                catch is CancellationError { throw CancellationError() }
                catch let error as ThumbnailError {
                    await targets.invalidate(cached)
                    throw error
                }
                catch { /* A closed or invalidated window must be resolved again. */ }
            }
            await targets.invalidate(cached)
        }
        try Task.checkCancellation()
        let target = try await targetWindow(pid: pid, windowID: windowID, pinned: true, launchDate: launch)
        guard !app.isTerminated, target.window.owningApplication?.bundleIdentifier == app.bundleIdentifier else { return nil }
        // Even a cold lookup that outlasts this act can warm the next one.
        await targets.insert(target, pid: pid, id: windowID)
        do { return try await image(target, pid: pid, size: size) }
        catch is CancellationError { throw CancellationError() }
        catch {
            await targets.invalidate(target)
            throw error
        }
    }

    static func capture(pid: pid_t, windowID: CGWindowID?) async throws -> WindowSnapshot {
        let app = NSRunningApplication(processIdentifier: pid)
        let entry = try await targetWindow(pid: pid, windowID: windowID, pinned: false, launchDate: app?.launchDate)
        let target = entry.window
        let scale = CGFloat(entry.filter.pointPixelScale)
        let contentSize = entry.geometry.contentSize
        let width = contentSize.width * scale, height = contentSize.height * scale
        guard width.isFinite, height.isFinite, width > 0, height > 0 else {
            throw CUAError.failure("目标窗口尺寸无效")
        }
        let image = try await image(entry, pid: pid, size: size(width, height))
        // A screenshot requested alongside state also warms the next act's baseline.
        if let app, !app.isTerminated, app.bundleIdentifier == target.owningApplication?.bundleIdentifier {
            await targets.insert(entry, pid: pid, id: target.windowID)
        }
        return try WindowSnapshot(jpeg: jpeg(image), windowID: target.windowID, windowTitle: target.title,
                                  axSize: entry.geometry.axSize, scSize: target.frame.size, isOnScreen: target.isOnScreen)
    }

    private static func image(_ target: ProgressTarget, pid: pid_t, size: (Int, Int)) async throws -> CGImage {
        let config = SCStreamConfiguration()
        (config.width, config.height) = size
        config.preservesAspectRatio = false
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.ignoreGlobalClipSingleWindow = true
        try Task.checkCancellation()
        let image = try await SCScreenshotManager.captureImage(contentFilter: target.filter, configuration: config)
        try Task.checkCancellation()
        // A transition to the strip can race the asynchronous SCK call.
        try target.validate(pid: pid)
        return image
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
