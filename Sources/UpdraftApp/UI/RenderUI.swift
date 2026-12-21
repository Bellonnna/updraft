import AppKit
import SwiftUI
import Overlay

/// `Updraft.app --args --render-ui [dir]`: renders every app window pane offscreen in light and dark appearance to PNG
/// (2x), for design review without screen-recording permission. Default dir: ~/Library/Logs/Updraft/ui.
@MainActor
enum RenderUI {
    static func run(dir: URL) -> [URL] {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var out: [URL] = []
        let model = SettingsWindowController.shared.model
        model.detectExecutorsNow()
        for (appearance, suffix) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            for tab in SettingsWindowController.Tab.allCases {
                let view = SettingsPane(tab: tab).environment(model)
                let url = dir.appendingPathComponent("settings-\(tab.title)-\(suffix).png")
                if render(view, appearance: appearance, to: url) { out.append(url) }
            }
            for step in OnboardingStep.allCases {
                let view = OnboardingView(model: OnboardingModel(start: step, settings: model))
                let url = dir.appendingPathComponent("onboarding-\(step.rawValue)-\(suffix).png")
                if render(view, appearance: appearance, to: url) { out.append(url) }
            }
        }
        // HUD, toasts, approval cards and cursors, light and dark.
        if let overlay = try? OverlayGallery.render(to: dir.appendingPathComponent("overlay")) { out += overlay }
        return out
    }

    /// Hosts the view in an offscreen window (so AppKit-backed controls draw) and caches its display at 2x.
    static func render<V: View>(_ view: V, appearance: NSAppearance.Name, to url: URL) -> Bool {
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: appearance)
        let size = host.fittingSize
        guard size.width > 0, size.height > 0 else { return false }
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10_000, y: -10_000), size: size),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        // Let SwiftUI finish its first layout pass.
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return false }
        rep.size = size
        NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
            host.cacheDisplay(in: host.bounds, to: rep)
        }
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }
}

