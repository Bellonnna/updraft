import Foundation

/// Who may drive the single physical mouse/keyboard.
/// Background (AX-only) actions don't need a lease.
public enum LeaseHolder: Hashable, Sendable {
    case quickPath                 // realtime model acting on a direct user instruction
    case executor(TaskID)          // background task that needs the foreground
}

public struct Lease: Sendable, Equatable {
    public let token: UUID
    public let holder: LeaseHolder
}

public enum LeaseEvent: Sendable, Equatable {
    case granted(Lease)
    case revoked(Lease, reason: RevokeReason)
}

public enum RevokeReason: String, Sendable {
    case userActivity, preempted, released, emergencyStop
}

/// Rules:
/// - User physical input revokes any lease immediately (user always wins).
/// - quickPath preempts an executor lease (the user just asked for something).
/// - An executor cannot preempt anyone; it must wait.
/// - After user activity, leases are refused for `userGrace` seconds.
public actor InputLeaseManager {
    public private(set) var current: Lease?
    private var blockedUntil: Date = .distantPast
    public let userGrace: TimeInterval
    public nonisolated let events = EventBroadcaster<LeaseEvent>()

    public init(userGrace: TimeInterval = 1.5) { self.userGrace = userGrace }

    public func acquire(_ holder: LeaseHolder, now: Date = Date()) -> Lease? {
        if now < blockedUntil { return nil }
        if let cur = current {
            if cur.holder == holder { return cur }
            switch (cur.holder, holder) {
            case (.executor, .quickPath):
                revoke(reason: .preempted)
            default:
                return nil
            }
        }
        let l = Lease(token: UUID(), holder: holder)
        current = l
        events.yield(.granted(l))
        return l
    }

    public func isValid(_ lease: Lease) -> Bool { current?.token == lease.token }

    /// Acquire as soon as the user grace period allows, waiting at most `within` seconds. For a step the user just
    /// approved on the overlay: that click was user input, so it revoked the old lease.
    public func acquireAfterGrace(_ holder: LeaseHolder, within: TimeInterval = 3) async -> Lease? {
        let deadline = Date().addingTimeInterval(within)
        while true {
            if let lease = acquire(holder) { return lease }
            let wait = min(max(0.05, blockedUntil.timeIntervalSinceNow), deadline.timeIntervalSinceNow)
            guard wait > 0 else { return nil }
            try? await Task.sleep(for: .seconds(wait))
            if Date() >= deadline { return acquire(holder) }
        }
    }

    public func release(_ lease: Lease) {
        guard current?.token == lease.token else { return }
        revoke(reason: .released)
    }

    /// Called by the global input monitor on real (non-synthetic) user mouse/keyboard events.
    public func userActivity(now: Date = Date()) {
        blockedUntil = now.addingTimeInterval(userGrace)
        if current != nil { revoke(reason: .userActivity) }
    }

    public func emergencyStop(now: Date = Date()) {
        blockedUntil = now.addingTimeInterval(userGrace)
        if current != nil { revoke(reason: .emergencyStop) }
    }

    private func revoke(reason: RevokeReason) {
        guard let l = current else { return }
        current = nil
        events.yield(.revoked(l, reason: reason))
    }
}
