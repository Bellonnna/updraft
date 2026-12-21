import Foundation
import CoreGraphics

/// All geometry stays in Quartz points until a canvas renders the flight.
struct AgentCursor {
    enum Style { case dot, press, typing }
    static let flight: TimeInterval = 0.22
    static let idle: TimeInterval = 1.2
    static let fade: TimeInterval = 0.18

    private(set) var target: CGPoint?
    private(set) var style: Style = .dot
    private(set) var fadeAt: TimeInterval = 0
    private(set) var landing: TimeInterval = 0

    mutating func move(to point: CGPoint?, rect: CGRect?, kind: String, visible: Bool,
                       screens: [CGRect], now: TimeInterval) {
        guard visible else { self = Self(); return }
        switch kind {
        case "press", "click", "axAction": style = .press
        case "typeText", "pressKey", "setValue", "selectText": style = .typing
        default: style = .dot
        }
        let previous = target
        if let point {
            target = screens.contains(where: { $0.contains(point) }) ? point : nil
        } else if let rect, !rect.isEmpty, !rect.isInfinite {
            // For straddling controls choose the largest visible portion, even
            // when the original center falls in a gap between displays.
            let parts = screens.map { rect.intersection($0) }.filter { !$0.isEmpty }
            target = parts.max { $0.width * $0.height < $1.width * $1.height }.map { part in
                if style == .typing {
                    return CGPoint(x: min(part.midX, part.minX + 14), y: min(part.midY, part.minY + 14))
                }
                return CGPoint(x: part.midX, y: part.midY)
            }
        } else {
            target = nil
        }
        guard target != nil else { self = Self(); return }
        landing = previous == nil || previous == target ? now : now + Self.flight
        fadeAt = now + Self.idle
    }

    mutating func done(now: TimeInterval) {
        if target != nil { fadeAt = now + Self.idle }
    }
}
