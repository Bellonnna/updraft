import CoreGraphics
import Foundation
import UpdraftCore

/// One instance per act. Keep the user's original desktop across consecutive
/// steps, including a hover followed by an AX read or a slider fallback.
public actor ScreenBorrow: CUAStepGate {
    private let presence: @Sendable () -> Presence
    private let frontmost: @Sendable () -> pid_t?
    private let cursor: @Sendable () -> CGPoint?
    private let activate: @Sendable (pid_t) -> Bool
    private let warp: @Sendable (CGPoint) -> Void
    private let announce: @Sendable (Date, Date) -> Void
    private let userTookOver: @Sendable (Date) -> Bool
    private var original: (app: pid_t, point: CGPoint, start: Date)?
    private var activationPending = false

    public init(presence: @escaping @Sendable () -> Presence,
                frontmost: @escaping @Sendable () -> pid_t?,
                cursor: @escaping @Sendable () -> CGPoint?,
                activate: @escaping @Sendable (pid_t) -> Bool,
                warp: @escaping @Sendable (CGPoint) -> Void,
                announce: @escaping @Sendable (Date, Date) -> Void,
                userTookOver: @escaping @Sendable (Date) -> Bool = { _ in false }) {
        self.presence = presence
        self.frontmost = frontmost
        self.cursor = cursor
        self.activate = activate
        self.warp = warp
        self.announce = announce
        self.userTookOver = userTookOver
    }

    public func enter(_ need: StepNeed, pid: pid_t) async throws -> ActDecision {
        try Task.checkCancellation()
        let start = Date()
        let decision = ActPolicy.decide(need, presence())
        guard decision == .goThenRestore else { return decision }
        guard let front = frontmost() else { throw CUAError.failure("无法确认当前前台应用，未借用屏幕") }
        if original == nil {
            guard let point = cursor() else { throw CUAError.failure("无法记录当前光标位置，未借用屏幕") }
            original = (front, point, start)
        }
        try Task.checkCancellation()
        if userTookOver(start) { return ActPolicy.decide(need, .busy(fullscreen: false)) }
        // Only cover activation, never the wait for focus, approval or dwell.
        // Hover and drag announce their own HID postings separately.
        let began = Date()
        let accepted = front == pid || activate(pid)
        announce(began, max(began, Date()))
        guard accepted else { throw CUAError.failure("无法将目标应用切到前台") }
        guard front != pid else { return decision }
        // Activation returns before the window actually receives focus.
        activationPending = true
        let deadline = ContinuousClock.now + .milliseconds(800)
        while frontmost() != pid {
            if userTookOver(start) { return ActPolicy.decide(need, .busy(fullscreen: false)) }
            guard ContinuousClock.now < deadline else { throw CUAError.failure("等待目标应用切到前台超时") }
            try await Task.sleep(for: .milliseconds(20))
        }
        activationPending = false
        try Task.checkCancellation()
        if userTookOver(start) { return ActPolicy.decide(need, .busy(fullscreen: false)) }
        return decision
    }

    public func finish() {
        guard let original else { return }
        self.original = nil
        // Never suspend or check cancellation here. Both restores are best
        // effort and independent, even if the original app has exited.
        let restoreApp = activationPending || frontmost() != original.app
        activationPending = false
        let restoreCursor = cursor() != original.point
        // If the user took over, don't undo their app switch or pointer move.
        guard !userTookOver(original.start) else { return }
        guard restoreApp || restoreCursor else { return }
        let began = Date()
        if restoreApp { _ = activate(original.app) }
        if restoreCursor { warp(original.point) }
        announce(began, max(began, Date()))
    }
}
