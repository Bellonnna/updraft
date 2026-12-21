import AppKit
import SwiftUI

/// `Updraft.app --args --render-ui [dir]`: renders every app window pane offscreen in light and dark appearance to PNG
/// (2x), for design review without screen-recording permission. Default dir: ~/Library/Logs/Updraft/ui.
@MainActor
enum RenderUI {
    static func run(dir: URL) -> [URL] {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var out: [URL] = []
        let model = SettingsWindowController.shared.model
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
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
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

/// App icon, drawn from the design tokens on the macOS icon grid (1024 canvas, 824 body, continuous corners).
/// `--render-icon <dir>` writes an .iconset; tools/make-icon.sh turns it into assets/AppIcon.icns.
struct AppIconView: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 185, style: .continuous)
                .fill(LinearGradient(colors: [Color(nsColor: NSColor(hex: 0x46E6D8)), Color(nsColor: NSColor(hex: 0x0B8F8C))],
                                     startPoint: .top, endPoint: .bottom))
                .overlay(
                    RoundedRectangle(cornerRadius: 185, style: .continuous)
                        .fill(LinearGradient(colors: [.white.opacity(0.22), .clear], startPoint: .top, endPoint: .center))
                )
                .overlay(RoundedRectangle(cornerRadius: 185, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 2))
                .frame(width: 824, height: 824)
                .shadow(color: .black.opacity(0.28), radius: 24, y: 12)
            Image(systemName: "wind")
                .font(.system(size: 440, weight: .semibold))
                .foregroundStyle(.white)
                .shadow(color: Color(nsColor: NSColor(hex: 0x062A30)).opacity(0.25), radius: 8, y: 6)
                .offset(y: -8)
        }
        .frame(width: 1024, height: 1024)
    }
}

extension RenderUI {
    static func renderIconset(dir: URL) -> Int {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var n = 0
        for base in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let px = base * scale
                let renderer = ImageRenderer(content: AppIconView().scaleEffect(CGFloat(px) / 1024).frame(width: CGFloat(px), height: CGFloat(px)))
                renderer.scale = 1
                guard let cg = renderer.cgImage else { continue }
                let rep = NSBitmapImageRep(cgImage: cg)
                let name = scale == 1 ? "icon_\(base)x\(base).png" : "icon_\(base)x\(base)@2x.png"
                if let png = rep.representation(using: .png, properties: [:]),
                   (try? png.write(to: dir.appendingPathComponent(name))) != nil { n += 1 }
            }
        }
        return n
    }
}
