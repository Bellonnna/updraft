import AppKit
import DesignSystem
import QuartzCore

/// Shared appearance only. Click handling stays with the specific button.
@MainActor
class HoverButton: NSButton {
    private var area: NSTrackingArea?
    private var inside = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let tracking = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeAlways, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking)
        area = tracking
    }

    override func mouseEntered(with event: NSEvent) { inside = true; updateHover(true) }
    override func mouseExited(with event: NSEvent) { inside = false; updateHover(false) }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance { updateHover(inside) }
    }

    func updateHover(_ inside: Bool) {}

    func setFill(_ color: NSColor, animated: Bool) {
        guard let layer else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let previous = layer.presentation()?.backgroundColor ?? layer.backgroundColor
            let fill = color.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.backgroundColor = fill
            CATransaction.commit()
            if animated, let previous, previous != fill, window?.isVisible == true {
                let change = CABasicAnimation(keyPath: "backgroundColor")
                change.fromValue = previous
                change.toValue = fill
                change.duration = DS.Motion.hover
                change.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(change, forKey: "hover")
            }
        }
    }
}
