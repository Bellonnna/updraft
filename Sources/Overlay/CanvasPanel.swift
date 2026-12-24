import AppKit
import Geometry
import QuartzCore
import DesignSystem

@MainActor
class FloatingPanel: NSPanel {
    /// Whether screenshots and screen recordings (the user's, or another app's) include Updraft's overlays.
    /// Updraft's own captures never see them either way: they exclude this process by pid and bundle.
    static var capturable: Bool {
        get { UserDefaults.standard.object(forKey: "overlayInScreenshots") as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: "overlayInScreenshots")
            for window in NSApp.windows where window is FloatingPanel { window.sharingType = newValue ? .readOnly : .none }
        }
    }

    init(rect: CGRect, interactive: Bool) {
        super.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = DS.Color.clear
        hasShadow = interactive
        hidesOnDeactivate = false
        ignoresMouseEvents = !interactive
        sharingType = Self.capturable ? .readOnly : .none
        level = interactive ? NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1) : .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
    }

    required init?(coder: NSCoder) { fatalError("Programmatic panel") }
}

@MainActor
final class CanvasPanel: FloatingPanel {
    private let geometry: DisplayLayout
    private let info: DisplayInfo
    private let root = CALayer()
    private var accent: NSColor { DS.Color.brand }
    private var labels: [UUID: ToastCard] = [:]
    private var marks: [UUID: CALayer] = [:]
    private var glow: CALayer?

    init(display: DisplayInfo, layout: DisplayLayout) {
        geometry = layout
        info = display
        let rect = layout.quartzToAppKit(display.frame)
        super.init(rect: rect, interactive: false)
        let view = NSView(frame: CGRect(origin: .zero, size: rect.size))
        root.frame = view.bounds
        root.masksToBounds = true
        root.contentsScale = display.backingScale
        view.wantsLayer = true
        view.layer?.addSublayer(root)
        contentView = view
        setFrame(rect, display: false)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic panel") }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    private func local(_ point: CGPoint) -> CGPoint {
        let app = geometry.quartzToAppKit(point)
        return CGPoint(x: app.x - frame.minX, y: app.y - frame.minY)
    }

    var quartzFrame: CGRect { info.frame }

    func agentPosition(_ id: UUID) -> CGPoint? {
        guard let p = marks[id]?.presentation()?.position else { return nil }
        return geometry.appKitToQuartz(CGPoint(x: p.x + frame.minX, y: p.y + frame.minY))
    }

    func drawAgent(_ id: UUID, at point: CGPoint, from origin: CGPoint?, style: AgentCursor.Style,
                   now: TimeInterval) {
        let p = local(point), start = local(origin ?? point)
        let flight = CGRect(origin: start, size: .zero).union(CGRect(origin: p, size: .zero))
        guard root.bounds.intersects(flight.insetBy(dx: -42, dy: -42)) else { return }
        let cursor = Self.cursorLayer(style: style, scale: info.backingScale)
        cursor.position = p
        cursor.zPosition = 5
        if start != p && !DS.Motion.reduced {
            let fly = DS.Motion.spring(keyPath: "position")
            fly.fromValue = NSValue(point: start)
            fly.toValue = NSValue(point: p)
            fly.beginTime = now
            fly.duration = AgentCursor.flight
            cursor.add(fly, forKey: "flight")
        }
        mount(cursor, id: id)
    }

    static func cursorLayer(style: AgentCursor.Style, scale: CGFloat) -> CALayer {
        let cursor = CALayer()
        let accent = DS.Color.brand
        func dot(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ color: NSColor) -> CALayer {
            let layer = CALayer()
            layer.frame = CGRect(x: x-radius, y: y-radius, width: radius*2, height: radius*2)
            layer.cornerRadius = radius
            layer.cornerCurve = .circular
            layer.backgroundColor = color.cgColor
            cursor.addSublayer(layer)
            return layer
        }
        _ = dot(-14, -9, DS.Space.xxs, DS.Color.cursorTail)
        _ = dot(-9, -6, DS.Overlay.stroke, accent)
        let orb = dot(0, 0, DS.Space.s, DS.Color.brandInk)
        orb.borderWidth = DS.Overlay.outline * DS.Overlay.contrast
        orb.borderColor = DS.Color.white.cgColor
        if style == .typing {
            let beam = CGMutablePath()
            for y: CGFloat in [-4, 4] {
                beam.move(to: CGPoint(x: -3, y: y))
                beam.addLine(to: CGPoint(x: 3, y: y))
            }
            beam.move(to: CGPoint(x: 0, y: -4))
            beam.addLine(to: CGPoint(x: 0, y: 4))
            let glyph = CAShapeLayer()
            glyph.bounds = CGRect(x: -5, y: -5, width: 10, height: 10)
            glyph.path = beam
            glyph.strokeColor = accent.cgColor
            glyph.lineWidth = DS.Space.xxs
            glyph.contentsScale = scale
            cursor.addSublayer(glyph)
        } else {
            _ = dot(0, 0, DS.Space.xs, accent)
        }
        return cursor
    }

    static func pressRing(at p: CGPoint) -> CALayer {
        let ring = CALayer()
        let r = DS.Overlay.rippleRadius
        ring.frame = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
        ring.cornerRadius = r
        ring.cornerCurve = .circular
        ring.borderColor = DS.Color.brand.cgColor
        ring.borderWidth = DS.Overlay.outline * DS.Overlay.contrast
        return ring
    }

    func pressRipple(_ id: UUID, at point: CGPoint, landing: TimeInterval) {
        let p = local(point)
        guard root.bounds.insetBy(dx: -32, dy: -32).contains(p) else { return }
        let ring = Self.pressRing(at: p)
        ring.opacity = 0
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.8
        grow.toValue = 2.6
        let vanish = CABasicAnimation(keyPath: "opacity")
        vanish.fromValue = 1
        vanish.toValue = 0
        let ripple = CAAnimationGroup()
        ripple.animations = DS.Motion.reduced ? [vanish] : [grow, vanish]
        ripple.beginTime = landing
        ripple.duration = DS.Motion.slow
        ripple.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(ripple, forKey: "ripple")
        mount(ring, id: id)
    }

    func fadeAgent(_ id: UUID, at time: TimeInterval, flashAt: TimeInterval?) {
        guard let cursor = marks[id] else { return }
        if let flashAt {
            let flash = CALayer()
            let r = DS.Overlay.flashRadius
            flash.frame = CGRect(x: -r, y: -r, width: 2*r, height: 2*r)
            flash.cornerRadius = r
            flash.cornerCurve = .circular
            flash.backgroundColor = DS.Color.danger.cgColor
            flash.opacity = 0
            cursor.addSublayer(flash)
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0
            pulse.beginTime = flashAt
            pulse.duration = DS.Motion.slow
            flash.add(pulse, forKey: "failure")
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.beginTime = time
        fade.duration = AgentCursor.fade
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        cursor.add(fade, forKey: "idle")
    }

    private func group() -> CALayer {
        let layer = CALayer()
        layer.anchorPoint = .zero
        layer.frame = root.bounds
        return layer
    }

    private func mount(_ mark: CALayer, id: UUID) {
        marks[id] = mark
        root.addSublayer(mark)
        if !isVisible { orderFrontRegardless() }
    }

    func removeMark(_ id: UUID) {
        labels.removeValue(forKey: id)?.removeFromSuperview()
        marks.removeValue(forKey: id)?.removeFromSuperlayer()
        if marks.isEmpty && glow == nil { orderOut(nil) }
    }

    func clearMarks() {
        for label in labels.values { label.removeFromSuperview() }
        labels.removeAll()
        for layer in marks.values { layer.removeFromSuperlayer() }
        marks.removeAll()
        if glow == nil { orderOut(nil) }
    }

    func setGlow(_ on: Bool) {
        glow?.removeFromSuperlayer()
        glow = nil
        guard on else {
            if marks.isEmpty { orderOut(nil) }
            return
        }
        let edges = group()
        let w = root.bounds.width, h = root.bounds.height
        let depth = DS.Overlay.edge
        for (rect, start, end) in [
            (CGRect(x: 0, y: 0, width: depth, height: h), CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5)),
            (CGRect(x: w-depth, y: 0, width: depth, height: h), CGPoint(x: 1, y: 0.5), CGPoint(x: 0, y: 0.5)),
            (CGRect(x: 0, y: 0, width: w, height: depth), CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1)),
            (CGRect(x: 0, y: h-depth, width: w, height: depth), CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0))
        ] {
            let edge = CAGradientLayer()
            edge.frame = rect
            edge.colors = [accent.cgColor, DS.Color.clear.cgColor]
            edge.startPoint = start
            edge.endPoint = end
            edges.addSublayer(edge)
        }
        edges.opacity = DS.Overlay.bright
        if !DS.Motion.reduced {
            let breath = CABasicAnimation(keyPath: "opacity")
            breath.fromValue = DS.Overlay.bright
            breath.toValue = DS.Overlay.dim
            breath.duration = DS.Motion.slow
            breath.autoreverses = true
            breath.repeatCount = .infinity
            breath.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            edges.add(breath, forKey: "breath")
        }
        glow = edges
        root.insertSublayer(edges, at: 0)
        orderFrontRegardless()
    }

    private func shape(_ path: CGPath, fill: NSColor = DS.Color.clear, stroke: NSColor? = nil,
                       animate: Bool = true) -> CAShapeLayer {
        let line = CAShapeLayer()
        line.frame = root.bounds
        line.path = path
        line.contentsScale = info.backingScale
        line.lineCap = .round
        line.lineJoin = .round
        line.lineWidth = DS.Overlay.stroke * DS.Overlay.contrast
        line.fillColor = fill.cgColor
        line.strokeColor = (stroke ?? accent).cgColor
        if animate {
            let reveal = CABasicAnimation(keyPath: DS.Motion.reduced ? "opacity" : "strokeEnd")
            reveal.fromValue = 0
            reveal.toValue = 1
            reveal.duration = DS.Motion.slow
            reveal.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            line.add(reveal, forKey: "draw")
        }
        return line
    }

    private func bubble(_ text: String, at center: CGPoint, id: UUID) {
        guard let contentView else { return }
        let label = ToastCard(text)
        let area = root.bounds.insetBy(dx: DS.Space.m, dy: DS.Space.m)
        let size = label.cardSize
        let x = max(area.minX, min(center.x - size.width / 2, area.maxX - size.width))
        let y = max(area.minY, min(center.y - size.height / 2, area.maxY - size.height))
        label.frame = CGRect(origin: CGPoint(x: x, y: y), size: size).integral
        contentView.addSubview(label)
        labels[id] = label
        label.appear()
    }

    func draw(_ annotation: OverlayAnnotation, id: UUID, previous: CGPoint?) {
        let mark = group()
        let bounds = root.bounds
        func label(_ text: String?, at point: CGPoint) {
            guard let text, !text.isEmpty else { return }
            bubble(text, at: point, id: id)
        }

        switch annotation {
        case let .pointer(at, text):
            let p = local(at)
            let start = local(previous ?? at)
            let flight = CGRect(origin: start, size: .zero).union(CGRect(origin: p, size: .zero))
            guard bounds.intersects(flight.insetBy(dx: -44, dy: -44)) else { return }
            let path = CGMutablePath()
            path.move(to: p)
            for (x, y) in [(9, -28), (14, -16), (27, -12)] {
                path.addLine(to: CGPoint(x: p.x + CGFloat(x), y: p.y + CGFloat(y)))
            }
            path.closeSubpath()
            mark.addSublayer(shape(path, fill: accent, stroke: DS.Color.brandInk, animate: false))
            if bounds.contains(p) { label(text, at: CGPoint(x: p.x + DS.Space.xxxl, y: p.y - DS.Overlay.labelOffset * 2)) }
            if start != p && !DS.Motion.reduced {
                let fly = DS.Motion.spring(keyPath: "position")
                fly.fromValue = NSValue(point: CGPoint(x: start.x - p.x, y: start.y - p.y))
                fly.toValue = NSValue(point: .zero)
                mark.add(fly, forKey: "flight")
                if let layer = labels[id]?.layer {
                    fly.isAdditive = true
                    layer.add(fly, forKey: "flight")
                }
            }
        case let .circle(center, radius, text):
            let p = local(center)
            guard radius > 0, radius.isFinite, bounds.insetBy(dx: -radius, dy: -radius).contains(p) else { return }
            let path = CGMutablePath()
            for i in 0...104 {
                let angle = CGFloat(i) * .pi / 50 + 0.7
                let r = radius * (1 + 0.024 * sin(3 * angle) + 0.012 * sin(7 * angle))
                let point = CGPoint(x: p.x + r * cos(angle), y: p.y + r * sin(angle))
                if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            mark.addSublayer(shape(path))
            if bounds.contains(p) { label(text, at: CGPoint(x: p.x, y: p.y - radius - DS.Overlay.labelOffset)) }
        case let .arrow(from, to, text):
            let a = local(from), b = local(to)
            let path = CGMutablePath()
            path.move(to: a)
            path.addLine(to: b)
            let angle = atan2(a.y - b.y, a.x - b.x)
            for delta: CGFloat in [-0.48, 0.48] {
                path.move(to: b)
                path.addLine(to: CGPoint(x: b.x + 17 * cos(angle + delta), y: b.y + 17 * sin(angle + delta)))
            }
            guard bounds.intersects(path.boundingBox.insetBy(dx: -3, dy: -3)) else { return }
            mark.addSublayer(shape(path))
            if bounds.contains(a) { label(text, at: CGPoint(x: a.x, y: a.y + DS.Space.xxl)) }
        case let .highlight(rect, text):
            let box = geometry.quartzToAppKit(rect).offsetBy(dx: -frame.minX, dy: -frame.minY)
            guard bounds.intersects(box) else { return }
            let path = CGPath(roundedRect: box, cornerWidth: DS.Radius.control, cornerHeight: DS.Radius.control, transform: nil)
            mark.addSublayer(shape(path, fill: DS.Color.highlight))
            if bounds.contains(CGPoint(x: box.midX, y: box.midY)) {
                label(text, at: CGPoint(x: box.midX, y: box.maxY + DS.Overlay.labelOffset))
            }
        case .caption(let text):
            guard info.displayID == geometry.primary.displayID else { return }
            bubble(text, at: CGPoint(x: bounds.midX, y: max(DS.Overlay.captionInset, bounds.height * 0.12)), id: id)
        }
        mount(mark, id: id)
    }
}
