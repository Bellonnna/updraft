import AppKit
import DesignSystem
import QuartzCore

@MainActor
class MaterialCard: NSView {
    private let effect = NSVisualEffectView()
    private var tracking: NSTrackingArea?
    var radius: CGFloat { didSet { refreshSurface() } }
    var onHover: ((Bool) -> Void)? { didSet { updateTrackingAreas() } }
    var flattened = false { didSet { refreshSurface() } }

    init(material: NSVisualEffectView.Material, radius: CGFloat = DS.Radius.card) {
        self.radius = radius
        super.init(frame: .zero)
        wantsLayer = true
        effect.material = material
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.translatesAutoresizingMaskIntoConstraints = false
        addSubview(effect)
        NSLayoutConstraint.activate([
            effect.leadingAnchor.constraint(equalTo: leadingAnchor),
            effect.trailingAnchor.constraint(equalTo: trailingAnchor),
            effect.topAnchor.constraint(equalTo: topAnchor),
            effect.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshSurface),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        refreshSurface()
    }

    required init?(coder: NSCoder) { fatalError("Programmatic card") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshSurface()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refreshSurface()
    }

    @objc private func refreshSurface() {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let opaque = flattened || DS.Motion.reduceTransparency
            effect.isHidden = opaque
            layer.backgroundColor = (opaque ? DS.Color.surface : DS.Color.clear).cgColor
            layer.borderColor = DS.Color.separator.cgColor
            layer.borderWidth = DS.Overlay.contrast / (window?.backingScaleFactor ?? DS.Overlay.scale)
            layer.cornerCurve = radius == bounds.height / 2 ? .circular : .continuous
            layer.cornerRadius = radius
            layer.masksToBounds = true
            effect.layer?.cornerCurve = layer.cornerCurve
            effect.layer?.cornerRadius = radius
            effect.layer?.masksToBounds = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking); self.tracking = nil }
        guard onHover != nil else { return }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect],
                                  owner: self, userInfo: nil)
        tracking = area
        addTrackingArea(area)
    }

    override func mouseEntered(with event: NSEvent) { onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

    func appear() {
        guard let layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = DS.Motion.standard
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: "appear")
        if !DS.Motion.reduced {
            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = DS.Motion.appearScale
            scale.toValue = 1
            scale.duration = DS.Motion.standard
            scale.timingFunction = fade.timingFunction
            layer.add(scale, forKey: "scale")
        }
    }
}

@MainActor
final class CardPanel: FloatingPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    private var dismissal: Task<Void, Never>?

    init() {
        super.init(rect: .zero, interactive: true)
        becomesKeyOnlyIfNeeded = true
    }
    required init?(coder: NSCoder) { fatalError("Programmatic panel") }

    func present(_ card: MaterialCard, size: CGSize, below anchor: CGRect, within screen: CGRect) {
        dismissal?.cancel()
        dismissal = nil
        let replacing = contentView !== card
        let x = min(max(screen.minX, anchor.midX - size.width / 2), screen.maxX - size.width)
        var y = anchor.minY - DS.Space.s - size.height
        if y < screen.minY { y = min(screen.maxY - size.height, anchor.maxY + DS.Space.s) }
        setFrame(CGRect(origin: CGPoint(x: x.rounded(), y: max(screen.minY, y.rounded())), size: size), display: false)
        if replacing {
            contentView = card
            ignoresMouseEvents = false
            card.layoutSubtreeIfNeeded()
            orderFrontRegardless()
            card.appear()
        }
    }

    func dismiss(animated: Bool) {
        dismissal?.cancel()
        ignoresMouseEvents = true
        guard animated, isVisible, let card = contentView else { hide(); return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = DS.Motion.standard
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = false
        card.layer?.add(fade, forKey: "dismiss")
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(DS.Motion.standard)) } catch { return }
            self?.hide()
        }
    }

    private func hide() {
        orderOut(nil)
        contentView = nil
    }
}
