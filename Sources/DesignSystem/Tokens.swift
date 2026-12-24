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
        public static let control: CGFloat = 8
        public static let card: CGFloat = 16
        public static let toast: CGFloat = 14
        public static let window: CGFloat = 18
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
        /// Commands and paths on the text board.
        public static var code: NSFont { NSFont.monospacedSystemFont(ofSize: 12, weight: .regular) }
        /// Live captions of what the assistant says.
        public static var subtitle: NSFont { NSFont.systemFont(ofSize: 15, weight: .medium) }
    }

    // MARK: Color (semantic, light/dark aware)
    public enum Color {
        public static var clear: NSColor { .clear }
        public static var white: NSColor { .white }
        public static var surface: NSColor { .windowBackgroundColor }
        /// System accent. v2: not used for primary actions (those use `ink`); only for system controls.
        public static var accent: NSColor { .controlAccentColor }
        /// Primary action fill: near-black in light, near-white in dark. Replaces system blue on primary buttons.
        public static var ink: NSColor { dynamic(light: 0x1D1D1F, dark: 0xF2F2F4) }
        /// Text/glyph on `ink`.
        public static var onInk: NSColor { dynamic(light: 0xFFFFFF, dark: 0x1D1D1F) }
        /// Neutral button fill on glass (secondary actions such as 拒绝, the HUD stop button).
        public static var secondaryFill: NSColor { NSColor.labelColor.withAlphaComponent(0.09) }
        /// Hovered `secondaryFill`.
        public static var secondaryFillHover: NSColor { NSColor.labelColor.withAlphaComponent(0.13) }
        public static func hovered(_ color: NSColor) -> NSColor {
            color.blended(withFraction: 0.04, of: .black) ?? color
        }
        public static var stopBackground: NSColor { secondaryFill }
        /// 0.5 pt inner stroke that keeps glass from dissolving on white.
        public static var glassStroke: NSColor { dynamicAlpha(light: (0x000000, 0.06), dark: (0xFFFFFF, 0.14)) }
        /// 1 pt top highlight on glass.
        public static var glassHighlight: NSColor { dynamicAlpha(light: (0xFFFFFF, 0.50), dark: (0xFFFFFF, 0.10)) }
        public static var highlight: NSColor { brand.withAlphaComponent(0.14) }
        public static var cursorTail: NSColor { brand.withAlphaComponent(0.70) }
        public static var gallery: NSColor { dynamic(light: 0xECECEC, dark: 0x1E1E1E) }
        /// Updraft teal, muted (v2): only for "Updraft is acting" signals (agent cursor, screen glow, level meter).
        public static var brand: NSColor { dynamic(light: 0x2E8C87, dark: 0x7FCFC7) }
        public static var brandInk: NSColor { NSColor(hex: 0x0E2A2C) }
        public static var textPrimary: NSColor { NSColor.labelColor }
        public static var textSecondary: NSColor { NSColor.secondaryLabelColor }
        public static var separator: NSColor { NSColor.separatorColor }
        /// Outcome colors, muted (v2). Icons only; never as a large fill except the high-risk 允许 button.
        public static var danger: NSColor { dynamic(light: 0xC4463D, dark: 0xE5776E) }
        public static var warning: NSColor { dynamic(light: 0xB0761C, dark: 0xE3AC57) }
        public static var success: NSColor { dynamic(light: 0x3E8A58, dark: 0x7DC495) }

        /// v2: monochrome except "doing something" (brand).
        public enum Status {
            public static var standby: NSColor { textSecondary }
            public static var listening: NSColor { brand }
            public static var thinking: NSColor { textSecondary }
            public static var speaking: NSColor { brand }
            public static var acting: NSColor { brand }
        }

        static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
            dynamicAlpha(light: (light, 1), dark: (dark, 1))
        }

        static func dynamicAlpha(light: (UInt32, CGFloat), dark: (UInt32, CGFloat)) -> NSColor {
            NSColor(name: nil) { appearance in
                appearance.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua]) != nil
                    ? NSColor(hex: dark.0, alpha: dark.1) : NSColor(hex: light.0, alpha: light.1)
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
        /// Large and faint: hovering above the desktop, not a dark rim.
        public static let float = Shadow(opacity: 0.12, radius: 24, offsetY: -6)
        public static let lift = Shadow(opacity: 0.18, radius: 40, offsetY: -14)
        public func apply(to layer: CALayer) {
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = opacity
            layer.shadowRadius = radius
            layer.shadowOffset = CGSize(width: 0, height: offsetY)
        }
    }

    // MARK: Motion
    public enum Motion {
        public static let cursorFlight: TimeInterval = 0.22
        public static let cursorIdle: TimeInterval = 1.2
        public static let annotation: TimeInterval = 6
        public static let escapeInterval: TimeInterval = 0.45
        public static let fast: TimeInterval = 0.12
        public static let standard: TimeInterval = 0.20
        public static let slow: TimeInterval = 0.32
        /// Spring for cursor flight and HUD resizing.
        public static let springResponse: Double = 0.30
        public static let springDamping: Double = 0.86
        /// Disappear is quicker than appear (easeIn).
        public static let exit: TimeInterval = 0.16
        /// HUD width morph, button release.
        public static let snappy = (response: 0.28, damping: 0.90)
        /// Toast / approval card entrance.
        public static let gentle = (response: 0.42, damping: 0.88)
        /// Delay between elements inside a card as it appears.
        public static let stagger: TimeInterval = 0.03
        /// Appear: opacity 0→1, scale 0.97→1, drop 6 pt, blur 6→0 (gentle). Disappear: opacity, scale 1→0.98 (exit).
        public static let appearScale: CGFloat = 0.97
        public static let exitScale: CGFloat = 0.98
        public static let appearDrop: CGFloat = 6
        public static let appearBlur: CGFloat = 6
        /// HUD label cross-fade travel.
        public static let labelTravel: CGFloat = 4
        /// Level meter: rise fast, fall slow.
        public static let meterAttack: TimeInterval = 0.05
        public static let meterRelease: TimeInterval = 0.25
        /// Thinking dot: opacity breathing 1 ↔ 0.4.
        public static let thinkingPeriod: TimeInterval = 1.6
        public static let thinkingOpacity: Float = 0.4
        public static let hover: TimeInterval = 0.12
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

        public static func spring(keyPath: String, response: Double, damping: Double) -> CASpringAnimation {
            let a = CASpringAnimation(keyPath: keyPath)
            a.mass = 1
            a.stiffness = pow(2 * .pi / response, 2)
            a.damping = 4 * .pi * damping / response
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
        public static let barWidth: CGFloat = 3
        public static let barHeight: CGFloat = 16
        public static let height: CGFloat = 36
        public static let collapsed: CGFloat = 28
        public static let minWidth: CGFloat = 120
        public static let maxWidth: CGFloat = 360
        public static let topInset: CGFloat = 8
        public static let dot: CGFloat = 8
        public static let stopButton: CGFloat = 24
        /// The Updraft mark at the start of the pill (alone when collapsed).
        public static let glyph: CGFloat = 16
    }

    /// Text board: what the assistant writes on screen (steps, commands, numbers) instead of reading it out.
    public enum Board {
        public static let width: CGFloat = 340
        public static let maxLines = 18
        public static let maxBoards = 3
        public static let maxCharacters = 1500
        /// Default time on screen; hovering pauses it.
        public static let duration: TimeInterval = 90
        public static let minDuration: TimeInterval = 5
        public static let maxDuration: TimeInterval = 600
        public static let margin: CGFloat = 16
        public static let button: CGFloat = 20
    }

    /// Typing instead of talking: the box under the HUD.
    public enum Composer {
        public static let width: CGFloat = 420
        /// The editor grows with the text up to this many lines, then scrolls.
        public static let maxLines = 6
        public static let maxCharacters = 4000
    }

    /// Live captions at the bottom of the screen.
    public enum Caption {
        public static let maxWidth: CGFloat = 640
        public static let lines = 2
        /// After the assistant finishes: 2 s + 1 s per 15 characters, capped at 6 s.
        public static func linger(for text: String) -> TimeInterval { min(6, 2 + Double(text.count) / 15) }
        public static let bottomInset: CGFloat = 72
    }

    public enum Approval {
        public static let width: CGFloat = 380
        public static let hold: TimeInterval = 1
        public static let timeout: TimeInterval = 120
        public static let countdown = 10
        public static let maxLines = 6
    }

    public enum Overlay {
        public static let edge: CGFloat = 16
        public static let bright: Float = 0.55
        public static let dim: Float = 0.35
        public static let outline: CGFloat = 1.5
        public static let stroke: CGFloat = 3
        public static let cursorInset: CGFloat = 14
        public static let labelOffset: CGFloat = 28
        public static let captionInset: CGFloat = 88
        public static let rippleRadius: CGFloat = 11
        public static let flashRadius: CGFloat = 10
        public static let galleryCursor: CGFloat = 48
        public static let scale: CGFloat = 2
        @MainActor public static var contrast: CGFloat {
            NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 2 : 1
        }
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
