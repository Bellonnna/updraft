import Foundation
import CUA
import Overlay

/// Draws the CUA engine's step events as the overlay's agent cursor. The engine never waits for this:
/// events arrive on a non-blocking stream and the animation runs on its own.
enum AgentCursorBridge {
    @MainActor static func draw(_ e: CUAStepEvent, on overlay: OverlayController) {
        switch e.phase {
        case .willDispatch:
            overlay.moveAgentCursor(to: e.point, rect: e.rect, kind: e.kind.rawValue, isVisible: e.isVisible, stepID: e.id)
        case .done(let ok):
            overlay.agentCursorDone(ok: ok, stepID: e.id)
        }
    }

    /// Follow an engine's step stream for as long as it lives.
    static func follow(_ steps: AsyncStream<CUAStepEvent>, overlay: OverlayController) -> Task<Void, Never> {
        Task { @MainActor in
            for await e in steps { draw(e, on: overlay) }
        }
    }

    /// Prefix for step events an MCP child writes to stderr (one JSON object per line) for the relay to draw.
    static let linePrefix = "UPDRAFT_CURSOR "
}
