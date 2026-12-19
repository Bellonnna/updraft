import AppKit
import Overlay
import QuartzCore

@MainActor
enum OverlayDemo {
    /// Uses a real NSApplication run loop. Manually pumping events under Swift's async main
    /// lets the main CFRunLoop return, and the async-main drain then calls exit(0).
    static func run(_ args: [String]) async {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            await steps(args, app: app)
            exit(0)
        }
        app.run()
    }

    static func steps(_ args: [String], app: NSApplication) async {
        let overlay = OverlayController()
        defer { overlay.close() }
        var stopped = false
        overlay.onStop = { stopped = true }
        overlay.onEmergencyStop = { stopped = true }

        let screen = CGDisplayBounds(CGMainDisplayID())
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: screen.minX + screen.width * x, y: screen.minY + screen.height * y)
        }
        let target = point(0.64, 0.42)
        let focus = point(0.43, 0.65)
        for second in 0..<8 {
            switch second {
            case 0:
                overlay.show(.pointer(at: point(0.25, 0.38), label: "我在这里"))
            case 1:
                overlay.setHUD(.listening)
                overlay.setActiveGlow(true)
                overlay.show(.pointer(at: target, label: "看这里"), duration: 1.1)
            case 2:
                overlay.setHUD(.thinking, taskCount: 1)
                overlay.show(.circle(center: target, radius: 56, label: "目标位置"), duration: 3.5)
            case 3:
                overlay.setHUD(.acting, taskCount: 2)
                overlay.show(.arrow(from: point(0.31, 0.3), to: point(0.58, 0.39), label: "下一步"), duration: 2.5)
            case 4:
                overlay.show(.highlight(rect: CGRect(x: focus.x - 106, y: focus.y - 30, width: 212, height: 60),
                                        label: "已定位控件"), duration: 3)
            case 5:
                overlay.setHUD(.speaking, taskCount: 1)
                overlay.show(.caption(text: "已找到目标，随时可以按停止。"), duration: 2)
                overlay.toast("标注完成")
            case 7:
                overlay.setActiveGlow(false)
                overlay.setHUD(.standby)
            default: break
            }
            CATransaction.flush()
            if second == 2, args.contains("--inspect") {
                for w in app.windows {
                    let kind = String(describing: type(of: w))
                    let layers: Int = w.contentView?.layer?.sublayers?.count ?? 0
                    let joins: Bool = w.collectionBehavior.contains(.canJoinAllSpaces)
                    let visible: Bool = w.isVisible
                    let level: Int = w.level.rawValue
                    let frame: String = NSStringFromRect(w.frame)
                    let ignores: Bool = w.ignoresMouseEvents
                    let sharing: UInt = w.sharingType.rawValue
                    print("window \(kind) visible=\(visible) level=\(level) frame=\(frame) ignoresMouse=\(ignores) sharing=\(sharing) allSpaces=\(joins) layers=\(layers)")
                }
            }
            for _ in 0..<40 {
                if stopped { return }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
    }
}
