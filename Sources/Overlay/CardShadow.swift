import AppKit
import DesignSystem
import QuartzCore

/// A panel clips its content to the window frame. Keep the shadow outside that
/// frame in a mouse-transparent child, so the halo never steals desktop clicks.
@MainActor
private final class CardShadow: FloatingPanel {
    private let cast = CALayer()
    private let cutout = CAShapeLayer()
    private weak var card: MaterialCard?

    init(owner: NSWindow, card: MaterialCard) {
        self.card = card
        super.init(rect: owner.frame, interactive: false)
        level = owner.level
        sharingType = owner.sharingType
        let host = NSView(frame: CGRect(origin: .zero, size: frame.size))
        host.wantsLayer = true
        contentView = host
        host.layer?.mask = cutout
        cutout.fillRule = .evenOdd
        host.layer?.addSublayer(cast)
        card.elevation.apply(to: cast)
        owner.hasShadow = false
        owner.addChildWindow(self, ordered: .below)
        resize()
        NotificationCenter.default.addObserver(self, selector: #selector(resize),
            name: NSWindow.didResizeNotification, object: owner)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic shadow") }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    @objc private func resize() {
        guard let parent, let card else { return }
        let margin = card.elevation.radius * 2 + abs(card.elevation.offsetY)
        setFrame(parent.frame.insetBy(dx: -margin, dy: -margin), display: false)
        let bounds = CGRect(origin: .zero, size: frame.size)
        let shape = bounds.insetBy(dx: margin, dy: margin)
        let radius = min(card.radius, shape.height / 2)
        let path = CGPath(roundedRect: shape, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let mask = CGMutablePath()
        mask.addRect(bounds)
        mask.addPath(path)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cast.frame = bounds
        cast.shadowPath = path
        cutout.frame = bounds
        cutout.path = mask
        CATransaction.commit()
    }

    func fade(entering: Bool) {
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = entering ? 0 : 1
        fade.toValue = entering ? 1 : 0
        fade.duration = entering ? DS.Motion.standard : DS.Motion.exit
        fade.timingFunction = CAMediaTimingFunction(name: entering ? .easeInEaseOut : .easeIn)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = entering
        cast.add(fade, forKey: "shadow")
    }
}

extension FloatingPanel {
    func showShadow(for card: MaterialCard, animated: Bool = true) {
        removeShadow()
        let shadow = CardShadow(owner: self, card: card)
        if animated { shadow.fade(entering: true) }
    }

    func fadeShadow() {
        childWindows?.compactMap { $0 as? CardShadow }.first?.fade(entering: false)
    }

    func removeShadow() {
        for case let shadow as CardShadow in childWindows ?? [] {
            removeChildWindow(shadow)
            shadow.orderOut(nil)
        }
    }
}
