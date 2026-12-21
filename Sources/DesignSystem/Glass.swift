import AppKit
import SwiftUI

/// The one glass surface every floating panel uses (spec 2.4).
/// - macOS 26+: `NSGlassEffectView` (Liquid Glass), no tint.
/// - Earlier: behind-window `NSVisualEffectView`.
/// - Reduce Transparency: solid `windowBackgroundColor`.
/// Always adds the 0.5 pt `glassStroke` rim and the 1 pt `glassHighlight` top edge, so glass does not dissolve on white.
/// Put content in `content`; it is pinned to the surface edges (add your own padding inside).
@MainActor
public final class GlassSurface: NSView {
    public let content = NSView()
    public var cornerRadius: CGFloat { didSet { applyShape() } }
    private let backdrop: NSView
    private let rim = RimView()

    public init(cornerRadius: CGFloat, fallback: NSVisualEffectView.Material = DS.Material.hud) {
        self.cornerRadius = cornerRadius
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            backdrop = SolidView()
        } else if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            backdrop = glass
        } else {
            let fx = NSVisualEffectView()
            fx.material = fallback
            fx.blendingMode = .behindWindow
            fx.state = .active
            backdrop = fx
        }
        super.init(frame: .zero)
        wantsLayer = true
        content.translatesAutoresizingMaskIntoConstraints = false
        backdrop.translatesAutoresizingMaskIntoConstraints = false
        rim.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdrop)
        pin(backdrop, to: self)
        if #available(macOS 26, *), let glass = backdrop as? NSGlassEffectView {
            // Content inside the glass gets the system's vibrancy and legibility treatment.
            let host = NSView()
            host.addSubview(content)
            pin(content, to: host)
            glass.contentView = host
        } else {
            backdrop.addSubview(content)
            pin(content, to: backdrop)
        }
        addSubview(rim)
        pin(rim, to: self)
        applyShape()
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }

    private func pin(_ v: NSView, to parent: NSView) {
        NSLayoutConstraint.activate([
            v.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            v.topAnchor.constraint(equalTo: parent.topAnchor),
            v.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
    }

    private func applyShape() {
        if #available(macOS 26, *), let glass = backdrop as? NSGlassEffectView {
            glass.cornerRadius = cornerRadius
        } else {
            backdrop.wantsLayer = true
            backdrop.layer?.cornerRadius = cornerRadius
            backdrop.layer?.cornerCurve = .continuous
            backdrop.layer?.masksToBounds = true
        }
        rim.cornerRadius = cornerRadius
    }
}

/// Solid fallback for Reduce Transparency.
@MainActor
private final class SolidView: NSView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = DS.Color.surface.cgColor }
}

/// Rim stroke + top highlight. Never takes mouse events.
@MainActor
private final class RimView: NSView {
    var cornerRadius: CGFloat = 0 { didSet { needsLayout = true } }
    private let stroke = CAShapeLayer()
    private let shine = CAGradientLayer()
    private let shineMask = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        stroke.fillColor = nil
        stroke.lineWidth = 0.5
        shineMask.fillColor = nil
        shineMask.lineWidth = 1
        shineMask.strokeColor = NSColor.black.cgColor
        shine.mask = shineMask
        shine.startPoint = CGPoint(x: 0.5, y: 1)   // layer y-up in AppKit: 1 = top
        shine.endPoint = CGPoint(x: 0.5, y: 0.55)
        layer?.addSublayer(stroke)
        layer?.addSublayer(shine)
    }

    required init?(coder: NSCoder) { fatalError("Programmatic view") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        let r = min(cornerRadius, bounds.height / 2, bounds.width / 2)
        let inset = bounds.insetBy(dx: 0.25, dy: 0.25)
        let path = CGPath(roundedRect: inset, cornerWidth: max(0, r - 0.25), cornerHeight: max(0, r - 0.25), transform: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stroke.frame = bounds
        stroke.path = path
        shine.frame = bounds
        shineMask.frame = bounds
        let inner = bounds.insetBy(dx: 0.5, dy: 0.5)
        shineMask.path = CGPath(roundedRect: inner, cornerWidth: max(0, r - 0.5), cornerHeight: max(0, r - 0.5), transform: nil)
        CATransaction.commit()
        refreshColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshColors()
    }

    private func refreshColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            stroke.strokeColor = DS.Color.glassStroke.cgColor
            shine.colors = [DS.Color.glassHighlight.cgColor, NSColor.clear.cgColor]
        }
    }
}

// MARK: SwiftUI

public extension View {
    /// Glass card for SwiftUI windows (onboarding, settings cards). Same rim and highlight as `GlassSurface`.
    @ViewBuilder
    func dsGlass(cornerRadius: CGFloat = DS.Radius.card) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if #available(macOS 26, *) {
            self.glassEffect(.regular, in: shape)
                .overlay(shape.strokeBorder(Color(nsColor: DS.Color.glassStroke), lineWidth: 0.5))
        } else {
            self.background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(Color(nsColor: DS.Color.glassStroke), lineWidth: 0.5))
        }
    }
}

public extension SwiftUI.Color {
    static let dsInk = SwiftUI.Color(nsColor: DS.Color.ink)
    static let dsOnInk = SwiftUI.Color(nsColor: DS.Color.onInk)
}

public extension SwiftUI.Color {
    static let dsSuccess = SwiftUI.Color(nsColor: DS.Color.success)
    static let dsWarning = SwiftUI.Color(nsColor: DS.Color.warning)
    static let dsDanger = SwiftUI.Color(nsColor: DS.Color.danger)
    static let dsSecondaryFill = SwiftUI.Color(nsColor: DS.Color.secondaryFill)
}

/// Primary action (spec 3.3/3.8): ink fill, onInk label, control radius. Presses settle with the `snappy` spring;
/// hover lifts the fill slightly. No system blue.
public struct DSPrimaryButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration) }

    private struct Styled: View {
        let configuration: Configuration
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        var body: some View {
            configuration.label
                .font(.dsHeadline)
                .foregroundStyle(Color.dsOnInk)
                .padding(.horizontal, DS.Space.l)
                .frame(minWidth: DS.Space.xxxl * 2 + DS.Space.l, minHeight: DS.Space.xxl + DS.Space.xs)
                .background(RoundedRectangle(cornerRadius: DS.Radius.control, style: .continuous)
                    .fill(Color.dsInk.opacity(hover ? 0.88 : 1)))
                .opacity(enabled ? 1 : 0.4)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
                .animation(.spring(response: DS.Motion.snappy.response, dampingFraction: DS.Motion.snappy.damping),
                           value: configuration.isPressed)
                .animation(.easeOut(duration: DS.Motion.hover), value: hover)
                .onHover { hover = $0 }
                .contentShape(Rectangle())
        }
    }
}

/// Secondary text action (上一步, 跳过): secondary label, primary on hover.
public struct DSQuietButtonStyle: ButtonStyle {
    public init() {}
    public func makeBody(configuration: Configuration) -> some View { Styled(configuration: configuration) }

    private struct Styled: View {
        let configuration: Configuration
        @State private var hover = false
        var body: some View {
            configuration.label
                .font(.dsBody)
                .foregroundStyle(hover ? .primary : .secondary)
                .padding(.horizontal, DS.Space.s)
                .frame(minHeight: DS.Space.xxl + DS.Space.xs)
                .opacity(configuration.isPressed ? 0.6 : 1)
                .animation(.easeOut(duration: DS.Motion.hover), value: hover)
                .onHover { hover = $0 }
                .contentShape(Rectangle())
        }
    }
}
