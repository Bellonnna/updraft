import AppKit
import Geometry
import QuartzCore

@MainActor
class FloatingPanel: NSPanel {
    init(rect: CGRect, interactive: Bool) {
        super.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = interactive
        hidesOnDeactivate = false
        ignoresMouseEvents = !interactive
        sharingType = .none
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
    private let accent = NSColor(srgbRed: 0.17, green: 0.92, blue: 0.84, alpha: 1)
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
        view.layer = root
        view.wantsLayer = true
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
        let cursor = CALayer()
        cursor.position = p
        cursor.zPosition = 5
        let ink = NSColor(srgbRed: 0.03, green: 0.11, blue: 0.18, alpha: 1)
        func dot(_ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ color: NSColor) -> CALayer {
            let layer = CALayer()
            layer.frame = CGRect(x: x-radius, y: y-radius, width: radius*2, height: radius*2)
            layer.cornerRadius = radius
            layer.backgroundColor = color.cgColor
            cursor.addSublayer(layer)
            return layer
        }
        let duration = start == p ? 0 : AgentCursor.flight
        _ = dot(-14, -9, 1.8, accent.withAlphaComponent(0.7))
        _ = dot(-9, -6, 3, accent)
        let orb = dot(0, 0, 8, ink)
        orb.borderWidth = 1.5
        orb.borderColor = NSColor.white.cgColor
        orb.shadowOpacity = 0.45
        orb.shadowRadius = 3
        orb.shadowOffset = CGSize(width: 0, height: -1)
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
            glyph.lineWidth = 2
            glyph.contentsScale = info.backingScale
            cursor.addSublayer(glyph)
        } else {
            _ = dot(0, 0, 4, accent)
        }
        if duration > 0 {
            let fly = CASpringAnimation(keyPath: "position")
            fly.fromValue = NSValue(point: start)
            fly.toValue = NSValue(point: p)
            fly.mass = 0.65
            fly.stiffness = 850
            fly.damping = 43
            fly.beginTime = now
            fly.duration = duration
            cursor.add(fly, forKey: "flight")
        }
        mount(cursor, id: id)
    }

    func pressRipple(_ id: UUID, at point: CGPoint, landing: TimeInterval) {
        let p = local(point)
        guard root.bounds.insetBy(dx: -32, dy: -32).contains(p) else { return }
        let ring = CALayer()
        ring.frame = CGRect(x: p.x - 11, y: p.y - 11, width: 22, height: 22)
        ring.cornerRadius = 11
        ring.borderColor = accent.cgColor
        ring.borderWidth = 1.5
        ring.opacity = 0
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.8
        grow.toValue = 2.6
        let vanish = CABasicAnimation(keyPath: "opacity")
        vanish.fromValue = 1
        vanish.toValue = 0
        let ripple = CAAnimationGroup()
        ripple.animations = [grow, vanish]
        ripple.beginTime = landing
        ripple.duration = 0.32
        ripple.timingFunction = CAMediaTimingFunction(name: .easeOut)
        ring.add(ripple, forKey: "ripple")
        mount(ring, id: id)
    }

    func fadeAgent(_ id: UUID, at time: TimeInterval, flashAt: TimeInterval?) {
        guard let cursor = marks[id] else { return }
        if let flashAt {
            let flash = CALayer()
            flash.frame = CGRect(x: -10, y: -10, width: 20, height: 20)
            flash.cornerRadius = 10
            flash.backgroundColor = NSColor.systemRed.cgColor
            flash.opacity = 0
            cursor.addSublayer(flash)
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 1
            pulse.toValue = 0
            pulse.beginTime = flashAt
            pulse.duration = 0.32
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
        marks.removeValue(forKey: id)?.removeFromSuperlayer()
        if marks.isEmpty && glow == nil { orderOut(nil) }
    }

    func clearMarks() {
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
        let depth: CGFloat = 22
        for (rect, start, end) in [
            (CGRect(x: 0, y: 0, width: depth, height: h), CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5)),
            (CGRect(x: w-depth, y: 0, width: depth, height: h), CGPoint(x: 1, y: 0.5), CGPoint(x: 0, y: 0.5)),
            (CGRect(x: 0, y: 0, width: w, height: depth), CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1)),
            (CGRect(x: 0, y: h-depth, width: w, height: depth), CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0))
        ] {
            let edge = CAGradientLayer()
            edge.frame = rect
            edge.colors = [0.70, 0.20, 0.0].map { accent.withAlphaComponent(CGFloat($0)).cgColor }
            edge.locations = [0, 0.28, 1]
            edge.startPoint = start
            edge.endPoint = end
            edges.addSublayer(edge)
        }
        glow = edges
        root.insertSublayer(edges, at: 0)
        orderFrontRegardless()
    }

    private func shape(_ path: CGPath, fill: NSColor = .clear, stroke: NSColor? = nil,
                       animate: Bool = true) -> CAShapeLayer {
        let line = CAShapeLayer()
        line.frame = root.bounds
        line.path = path
        line.contentsScale = info.backingScale
        line.lineCap = .round
        line.lineJoin = .round
        line.lineWidth = 3
        line.fillColor = fill.cgColor
        line.strokeColor = (stroke ?? accent).cgColor
        line.shadowColor = NSColor.black.cgColor
        line.shadowOpacity = 0.52
        line.shadowOffset = CGSize(width: 0, height: -1)
        line.shadowRadius = 2
        if animate {
            let reveal = CABasicAnimation(keyPath: "strokeEnd")
            reveal.fromValue = 0
            reveal.toValue = 1
            reveal.duration = 0.38
            reveal.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            line.add(reveal, forKey: "draw")
        }
        return line
    }

    private func bubble(_ text: String, at center: CGPoint, in layer: CALayer, size: CGFloat = 14) {
        let font = NSFont.systemFont(ofSize: size, weight: .medium)
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.white])
        let width = min(root.bounds.width - 24, ceil(string.size().width) + 28)
        let height = ceil(string.size().height) + 14
        let pill = CALayer()
        let x = max(12, min(center.x - width / 2, root.bounds.width - width - 12))
        let y = max(12, min(center.y - height / 2, root.bounds.height - height - 12))
        pill.frame = CGRect(x: x, y: y, width: width, height: height).integral
        pill.backgroundColor = NSColor(srgbRed: 0.04, green: 0.08, blue: 0.13, alpha: 0.94).cgColor
        pill.cornerRadius = height / 2
        pill.borderWidth = 1
        pill.borderColor = accent.withAlphaComponent(0.56).cgColor
        let label = CATextLayer()
        label.string = string
        label.frame = pill.bounds.insetBy(dx: 12, dy: 7)
        label.contentsScale = info.backingScale
        label.alignmentMode = .center
        label.truncationMode = .end
        pill.addSublayer(label)
        layer.addSublayer(pill)
    }

    func toast(_ text: String, below hud: CGRect, id: UUID) {
        let mark = group()
        bubble(text, at: CGPoint(x: hud.midX - frame.minX, y: hud.minY - frame.minY - 30), in: mark)
        mount(mark, id: id)
    }

    func draw(_ annotation: OverlayAnnotation, id: UUID, previous: CGPoint?) {
        let mark = group()
        let bounds = root.bounds
        func label(_ text: String?, at point: CGPoint) {
            guard let text, !text.isEmpty else { return }
            bubble(text, at: point, in: mark)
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
            mark.addSublayer(shape(path, fill: accent, stroke: .white, animate: false))
            if bounds.contains(p) { label(text, at: CGPoint(x: p.x + 34, y: p.y - 52)) }
            if start != p {
                let fly = CASpringAnimation(keyPath: "position")
                fly.fromValue = NSValue(point: CGPoint(x: start.x - p.x, y: start.y - p.y))
                fly.toValue = NSValue(point: .zero)
                fly.stiffness = 210
                fly.damping = 23
                fly.duration = fly.settlingDuration
                mark.add(fly, forKey: "flight")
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
            if bounds.contains(p) { label(text, at: CGPoint(x: p.x, y: p.y - radius - 26)) }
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
            if bounds.contains(a) { label(text, at: CGPoint(x: a.x, y: a.y + 24)) }
        case let .highlight(rect, text):
            let box = geometry.quartzToAppKit(rect).offsetBy(dx: -frame.minX, dy: -frame.minY)
            guard bounds.intersects(box) else { return }
            let path = CGPath(roundedRect: box, cornerWidth: 9, cornerHeight: 9, transform: nil)
            mark.addSublayer(shape(path, fill: accent.withAlphaComponent(0.14)))
            if bounds.contains(CGPoint(x: box.midX, y: box.midY)) {
                label(text, at: CGPoint(x: box.midX, y: box.maxY + 26))
            }
        case .caption(let text):
            guard info.displayID == geometry.primary.displayID else { return }
            bubble(text, at: CGPoint(x: bounds.midX, y: max(88, bounds.height * 0.12)), in: mark, size: 20)
        }
        mount(mark, id: id)
    }
}
