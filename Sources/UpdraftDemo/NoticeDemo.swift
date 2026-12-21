import AppKit
import Overlay
import ScreenCaptureKit

/// `notice-demo <png-dir>`: show a delegated-task notice, then a passing toast, and capture Updraft's own windows,
/// to check on the real screen that the notice stays (and how it looks). Shows on screen for ~3 s.
@MainActor
enum NoticeDemo {
    static func run(_ args: [String]) async {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            await steps(args.first ?? "/tmp", app: app)
            exit(0)
        }
        app.run()
    }

    static func steps(_ dir: String, app: NSApplication) async {
        let overlay = OverlayController()
        defer { overlay.close() }
        overlay.setHUD(.standby)
        overlay.notice("下载文件夹已按类型分好，共 214 个文件", kind: .success) { print("clicked") }
        try? await Task.sleep(for: .milliseconds(700))
        await capture(dir, "notice")
        overlay.toast("调用工具：读文件")
        try? await Task.sleep(for: .milliseconds(700))
        await capture(dir, "notice+toast")
        try? await Task.sleep(for: .seconds(6))   // the toast expires; the notice must still be there
        await capture(dir, "notice-after-toast")
        overlay.dismissNotice()
    }

    static func capture(_ dir: String, _ name: String) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let mine = content.windows.filter { $0.owningApplication?.processID == getpid() && $0.frame.width > 40 && $0.frame.height > 20 }
            print("\(name): \(mine.count) windows: \(mine.map { "\(Int($0.frame.minX)),\(Int($0.frame.minY)) \(Int($0.frame.width))x\(Int($0.frame.height))" })")
            guard let display = content.displays.first(where: { d in mine.contains { d.frame.intersects($0.frame) } }) ?? content.displays.first,
                  var union = mine.first?.frame else { return }
            for w in mine { union = union.union(w.frame) }
            let filter = SCContentFilter(display: display, including: mine)
            let cfg = SCStreamConfiguration()
            let r = union.insetBy(dx: -16, dy: -16).offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            cfg.sourceRect = r
            cfg.width = Int(r.width * 2); cfg.height = Int(r.height * 2)
            let cg: CGImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            try NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])!
                .write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
        } catch { print("capture \(name) failed: \(error)") }
    }
}
