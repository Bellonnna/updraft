import AppKit
import SwiftUI

/// Updraft design tokens. Spec: docs/DESIGN-SYSTEM.md. Every color, type size, spacing, radius and duration used by
/// UI code comes from here; no bare literals in views.
public enum DS {
    // MARK: Spacing (4 pt grid)
    public enum Space {
        public static let xxs: CGFloat = 2
        public static let xs: CGFloat = 4
        public static let s: CGFloat = 8
        public static let m: CGFloat = 12
        public static let l: CGFloat = 16
        public static let xl: CGFloat = 20
        public static let xxl: CGFloat = 24
        public static let xxxl: CGFloat = 32
    }

    // MARK: Radius (always continuous curvature)
    public enum Radius {
        public static let control: CGFloat = 6
        public static let card: CGFloat = 12
        public static let window: CGFloat = 16
    }

    // MARK: Type
    public enum Font {
        public static var largeTitle: NSFont { NSFont.systemFont(ofSize: 26, weight: .bold) }
        public static var title: NSFont { NSFont.systemFont(ofSize: 17, weight: .semibold) }
        public static var headline: NSFont { NSFont.systemFont(ofSize: 13, weight: .semibold) }
        public static var body: NSFont { NSFont.systemFont(ofSize: 13, weight: .regular) }
        public static var callout: NSFont { NSFont.systemFont(ofSize: 12, weight: .regular) }
        public static var caption: NSFont { NSFont.systemFont(ofSize: 11, weight: .regular) }
        public static var mono: NSFont { NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium) }
    }

    // MARK: Color (semantic, light/dark aware)
    public enum Color {
        /// Updraft teal: only for "Updraft is acting" signals (agent cursor, screen glow, listening).
        public static var brand: NSColor { dynamic(light: 0x0FA3A0, dark: 0x3BE0D2) }
        public static var brandInk: NSColor { NSColor(hex: 0x062A30) }
        public static var textPrimary: NSColor { NSColor.labelColor }
        public static var textSecondary: NSColor { NSColor.secondaryLabelColor }
        public static var separator: NSColor { NSColor.separatorColor }
        public static var danger: NSColor { NSColor.systemRed }
        public static var warning: NSColor { NSColor.systemOrange }
        public static var success: NSColor { NSColor.systemGreen }

        public enum Status {
            public static var standby: NSColor { NSColor.systemGray }
            public static var listening: NSColor { brand }
            public static var thinking: NSColor { NSColor.systemIndigo }
            public static var speaking: NSColor { brand }
            public static var acting: NSColor { NSColor.systemBlue }
        }

        static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
            NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua]) != nil
                    ? NSColor(hex: dark) : NSColor(hex: light)
            }
        }
    }

    // MARK: Materials
    public enum Material {
        public static var hud: NSVisualEffectView.Material { .hudWindow }
        public static var card: NSVisualEffectView.Material { .popover }
        public static var sidebar: NSVisualEffectView.Material { .sidebar }
    }

    // MARK: Shadow (only for panels floating above other apps)
    public struct Shadow: Sendable {
        public let opacity: Float, radius: CGFloat, offsetY: CGFloat
        public static let float = Shadow(opacity: 0.18, radius: 16, offsetY: -4)
        public static let lift = Shadow(opacity: 0.28, radius: 28, offsetY: -10)
        public func apply(to layer: CALayer) {
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = opacity
            layer.shadowRadius = radius
            layer.shadowOffset = CGSize(width: 0, height: offsetY)
        }
    }

    // MARK: Motion
    public enum Motion {
        public static let fast: TimeInterval = 0.12
        public static let standard: TimeInterval = 0.20
        public static let slow: TimeInterval = 0.32
        /// Spring for cursor flight and HUD resizing.
        public static let springResponse: Double = 0.30
        public static let springDamping: Double = 0.86
        /// Appear: opacity 0→1 with scale 0.96→1. Disappear: opacity only.
        public static let appearScale: CGFloat = 0.96
        @MainActor public static var reduced: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
        @MainActor public static var reduceTransparency: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency }

        /// CASpringAnimation parameters equivalent to (response, damping) for a unit mass.
        public static func spring(keyPath: String) -> CASpringAnimation {
            let a = CASpringAnimation(keyPath: keyPath)
            a.mass = 1
            a.stiffness = pow(2 * .pi / springResponse, 2)
            a.damping = 4 * .pi * springDamping / springResponse
            a.duration = a.settlingDuration
            return a
        }

        public static let swiftUISpring = Animation.spring(response: springResponse, dampingFraction: springDamping)
    }

    // MARK: Toast timing
    public enum Toast {
        public static let maxWidth: CGFloat = 420
        public static let maxLines = 3
        /// 2.5 s + 1 s per 10 characters, capped at 8 s.
        public static func duration(for text: String) -> TimeInterval { min(8, 2.5 + Double(text.count) / 10) }
    }

    // MARK: HUD geometry
    public enum HUD {
        public static let height: CGFloat = 36
        public static let collapsed: CGFloat = 28
        public static let minWidth: CGFloat = 120
        public static let maxWidth: CGFloat = 360
        public static let topInset: CGFloat = 8
        public static let dot: CGFloat = 8
        public static let stopButton: CGFloat = 24
    }
}

// MARK: SwiftUI bridges
public extension SwiftUI.Font {
    static let dsLargeTitle = SwiftUI.Font.system(size: 26, weight: .bold)
    static let dsTitle = SwiftUI.Font.system(size: 17, weight: .semibold)
    static let dsHeadline = SwiftUI.Font.system(size: 13, weight: .semibold)
    static let dsBody = SwiftUI.Font.system(size: 13)
    static let dsCallout = SwiftUI.Font.system(size: 12)
    static let dsCaption = SwiftUI.Font.system(size: 11)
}

public extension SwiftUI.Color {
    static let dsBrand = SwiftUI.Color(nsColor: DS.Color.brand)
    static let dsBrandInk = SwiftUI.Color(nsColor: DS.Color.brandInk)
}

public extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
