import AppKit
import Overlay
import ScreenCaptureKit
import UniformTypeIdentifiers

/// `open -g build/Updraft.app --args --glass-preview [dir]`: real-screen check of the glass surfaces (spec §6).
/// Glass blurs what is behind it, so an offscreen render cannot show it. This lays a system wallpaper over the screen
/// as a known backdrop (so none of the user's own windows end up in the images), places each surface on top, captures
/// that region with ScreenCaptureKit, then removes everything. Never activates the app or takes key focus.
/// Needs Updraft's screen-recording permission (launch via `open` so Updraft, not the terminal, is responsible).
@MainActor
enum GlassPreview {
    static let wallpapers = ["Sonoma", "Mac Blue"]
    static let settle: Duration = .milliseconds(900)
    static let margin: CGFloat = 48

    static func run(dir: URL) async -> [URL] {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let screen = NSScreen.main else { return [] }
        var out: [URL] = []
        for wallpaper in wallpapers {
            let backdrop = backdropWindow(screen: screen, wallpaper: wallpaper)
            backdrop.orderFrontRegardless()
            for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
                let tag = "\(wallpaper.replacingOccurrences(of: " ", with: "-"))-\(suffix)"
                for step in OnboardingStep.allCases {
                    let wc = OnboardingWindowController(settings: SettingsWindowController.shared.model)
                    wc.model.step = step
                    guard let window = wc.window else { continue }
                    window.appearance = NSAppearance(named: appearance)
                    window.center()
                    window.orderFrontRegardless()
                    try? await Task.sleep(for: settle)
                    let url = dir.appendingPathComponent("onboarding-\(step.rawValue)-\(tag).png")
                    if await capture(window.frame.insetBy(dx: -margin, dy: -margin), screen: screen, to: url) { out.append(url) }
                    window.orderOut(nil)
                }
                // Overlay gallery: HUD states, toasts, approval cards, cursors, placed live on this screen.
                NSApp.appearance = NSAppearance(named: appearance)
                let panels = OverlayGallery.present(on: screen)
                try? await Task.sleep(for: settle)
                let union = panels.map(\.frame).reduce(CGRect.null) { $0.union($1) }
                if !union.isNull {
                    let url = dir.appendingPathComponent("overlay-\(tag).png")
                    if await capture(union.insetBy(dx: -margin, dy: -margin), screen: screen, to: url) { out.append(url) }
                }
                panels.forEach { $0.orderOut(nil) }
                NSApp.appearance = nil
            }
            backdrop.orderOut(nil)
        }
        return out
    }

    private static func backdropWindow(screen: NSScreen, wallpaper: String) -> NSWindow {
        let window = NSWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
        window.level = .normal
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        let view = NSImageView()
        view.imageScaling = .scaleAxesIndependently
        view.image = NSImage(contentsOfFile: "/System/Library/Desktop Pictures/\(wallpaper).heic")
        window.contentView = view
        window.setFrame(screen.frame, display: true)
        return window
    }

    /// Captures a region (AppKit global coordinates) of `screen` to PNG.
    static func capture(_ rect: CGRect, screen: NSScreen, to url: URL) async -> Bool {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            guard let id = screen.deviceDescription[key] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == id }) else { return false }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let config = SCStreamConfiguration()
            // Display-local points, top-left origin.
            let local = CGRect(x: rect.minX - screen.frame.minX, y: screen.frame.maxY - rect.maxY,
                               width: rect.width, height: rect.height)
            config.sourceRect = local
            config.width = Int(local.width * screen.backingScaleFactor)
            config.height = Int(local.height * screen.backingScaleFactor)
            config.showsCursor = false
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return false }
            CGImageDestinationAddImage(dest, image, nil)
            return CGImageDestinationFinalize(dest)
        } catch {
            AppLog(name: "glass-preview", truncate: false).write("截图失败：\(error)")
            return false
        }
    }
}
