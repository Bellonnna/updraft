import AppKit
import DesignSystem
import QuartzCore
import CoreImage

@MainActor
class MaterialCard: NSView {
    private var surface: GlassSurface
    private let fallback: NSVisualEffectView.Material
    private var reduceTransparency = DS.Motion.reduceTransparency
    // Keep constraints and control identity intact when the system replaces the glass.
    let content = NSView()
    private var tracking: NSTrackingArea?
    var radius: CGFloat {
        get { surface.cornerRadius }
        set { surface.cornerRadius = newValue }
    }
    var entranceRows: [NSView] { [] }
    var elevation: DS.Shadow { self is ApprovalCard ? .lift : .float }
    var onHover: ((Bool) -> Void)? { didSet { updateTrackingAreas() } }

    init(material: NSVisualEffectView.Material, radius: CGFloat = DS.Radius.card) {
        fallback = material
        surface = GlassSurface(cornerRadius: radius, fallback: material)
        super.init(frame: .zero)
        wantsLayer = true
        mount()
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshSurface),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic card") }

    private func mount() {
        for (child, parent) in [(surface as NSView, self as NSView), (content, surface.content)] {
            child.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
                child.topAnchor.constraint(equalTo: parent.topAnchor),
                child.bottomAnchor.constraint(equalTo: parent.bottomAnchor)
            ])
        }
    }

    @objc private func refreshSurface() {
        guard reduceTransparency != DS.Motion.reduceTransparency else { return }
        reduceTransparency = DS.Motion.reduceTransparency
        content.removeFromSuperview()
        surface.removeFromSuperview()
        surface = GlassSurface(cornerRadius: radius, fallback: fallback)
        mount()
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
        let reduced = DS.Motion.reduced
        let gentle = DS.Motion.gentle
        func spring(_ property: String, from: CGFloat, to: CGFloat) -> CASpringAnimation {
            let animation = DS.Motion.spring(keyPath: property, response: gentle.response, damping: gentle.damping)
            animation.fromValue = from
            animation.toValue = to
            return animation
        }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = DS.Motion.standard
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: "appear")
        guard !reduced else { return }
        layer.add(spring("transform.scale", from: DS.Motion.appearScale, to: 1), forKey: "scale")
        let drop = superview?.isFlipped == true ? -DS.Motion.appearDrop : DS.Motion.appearDrop
        layer.add(spring("transform.translation.y", from: drop, to: 0), forKey: "drop")
        if let blur = CIFilter(name: "CIGaussianBlur") {
            blur.name = "entranceBlur"
            blur.setValue(0, forKey: kCIInputRadiusKey)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.filters = [blur]
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor in self?.layer?.filters = nil }
            }
            layer.add(spring("filters.entranceBlur.inputRadius", from: DS.Motion.appearBlur, to: 0), forKey: "blur")
            CATransaction.commit()
        }
        for (index, view) in entranceRows.enumerated() {
            view.wantsLayer = true
            guard let row = view.layer else { continue }
            fade.beginTime = row.convertTime(CACurrentMediaTime(), from: nil) + Double(index) * DS.Motion.stagger
            fade.fillMode = .backwards
            row.add(fade, forKey: "stagger")
        }
    }

    func disappear() {
        guard let layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = layer.presentation()?.opacity ?? 1
        fade.toValue = 0
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 1
        scale.toValue = DS.Motion.exitScale
        let group = CAAnimationGroup()
        group.animations = DS.Motion.reduced ? [fade] : [fade, scale]
        group.duration = DS.Motion.exit
        group.timingFunction = CAMediaTimingFunction(name: .easeIn)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false
        layer.add(group, forKey: "dismiss")
    }
}

@MainActor
class CardPanel: FloatingPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    private var dismissal: Task<Void, Never>?

    init() {
        super.init(rect: .zero, interactive: true)
        hasShadow = false
        becomesKeyOnlyIfNeeded = true
    }
    required init?(coder: NSCoder) { fatalError("Programmatic panel") }

    /// Fading out: the card is still the content view but invisible and click-through until `hide()` runs.
    var isDismissing: Bool { dismissal != nil }

    func present(_ card: MaterialCard, size: CGSize, below anchor: CGRect, within screen: CGRect) {
        // Re-presented mid fade-out (e.g. the box closed on the click that reopens it): bring it back properly,
        // or it stays a faint, click-through ghost — the dismiss animation holds opacity 0 until removed.
        let reviving = dismissal != nil && contentView === card
        dismissal?.cancel()
        dismissal = nil
        let replacing = contentView !== card || reviving
        let x = min(max(screen.minX, anchor.midX - size.width / 2), screen.maxX - size.width)
        var y = anchor.minY - DS.Space.s - size.height
        if y < screen.minY { y = min(screen.maxY - size.height, anchor.maxY + DS.Space.s) }
        setFrame(CGRect(origin: CGPoint(x: x.rounded(), y: max(screen.minY, y.rounded())), size: size), display: false)
        if replacing {
            if contentView !== card { contentView = card }
            card.layer?.removeAnimation(forKey: "dismiss")
            ignoresMouseEvents = false
            card.layoutSubtreeIfNeeded()
            orderFrontRegardless()
            showShadow(for: card)
            card.appear()
        } else if !isVisible || occlusionState.contains(.visible) == false {
            orderFrontRegardless()   // something ordered it out or above it: stay on top while shown
        }
    }

    func dismiss(animated: Bool) {
        dismissal?.cancel()
        ignoresMouseEvents = true
        guard animated, isVisible, let card = contentView as? MaterialCard else { hide(); return }
        card.disappear()
        fadeShadow()
        dismissal = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(DS.Motion.exit)) } catch { return }
            self?.hide()
        }
    }

    private func hide() {
        removeShadow()
        orderOut(nil)
        contentView = nil
    }
}
