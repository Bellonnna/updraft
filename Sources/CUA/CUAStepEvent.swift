import Foundation
import CoreGraphics

/// Presentation only. Never carries typed text, keys, titles or selector contents.
public struct CUAStepEvent: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case press, setValue, focus, click, typeText, pressKey, selectText, scroll, hover, drag, axAction
    }
    public enum Phase: Codable, Sendable, Equatable {
        case willDispatch
        case done(ok: Bool)
    }

    public let id: UInt64
    public let pid: pid_t
    public let kind: Kind
    public private(set) var phase: Phase = .willDispatch
    /// Global Quartz points. For drag, point is the destination.
    public let point: CGPoint?
    public let from: CGPoint?
    public let rect: CGRect?
    public let isVisible: Bool

    init(id: UInt64, action: CUAAction, state: AppState, element: UIElementInfo?, onStage: Bool = true) {
        self.id = id
        pid = state.pid
        var position: CGPoint?
        var origin: CGPoint?
        var frame = element?.frame
        switch action {
        case .press: kind = .press
        case .setValue: kind = .setValue
        case .focus: kind = .focus
        case .click(let p, _, _): kind = .click; position = p
        case .typeText, .typeTextAt: kind = .typeText
        case .pressKey, .pressKeyAt: kind = .pressKey
        case .selectText: kind = .selectText
        case .scroll:
            kind = .scroll
            frame = state.elements.first(where: \.focused)?.frame ?? state.windowFrame
        case .drag(let start, let end): kind = .drag; position = end; origin = start
        case .dragFrom(_, let end): kind = .drag; position = end
        case .hover(let point, _): kind = .hover; position = point
        case .hoverAt: kind = .hover
        case .axAction: kind = .axAction
        }
        point = position
        from = origin
        rect = position == nil ? frame : nil
        let onScreen: Bool
        if let position {
            onScreen = position.x.isFinite && position.y.isFinite &&
                (state.displayFrames?.contains { $0.contains(position) } ?? true)
        } else if let frame, !frame.isEmpty, !frame.isInfinite {
            let clipped = state.windowFrame?.intersection(frame) ?? frame
            onScreen = !clipped.isEmpty && (state.displayFrames?.contains { $0.intersects(clipped) } ?? true)
        } else {
            onScreen = false
        }
        isVisible = onStage && state.windowVisible != false && onScreen
    }

    func done(ok: Bool) -> Self {
        var event = self
        event.phase = .done(ok: ok)
        return event
    }
}
