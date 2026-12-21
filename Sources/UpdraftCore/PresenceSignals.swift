import Foundation

/// Raw, cheap facts about the user's situation, sampled about once a second. `Presence.classify` turns them
/// into a state; nothing here is a judgement.
public struct PresenceSignals: Sendable, Equatable {
    /// Seconds since the last real keyboard/mouse/trackpad input (hardware only; our synthetic events don't count).
    public var idleSeconds: Double
    public var screenLocked: Bool
    public var frontBundleID: String?
    /// The frontmost app's window covers a whole display (native full screen or a borderless full-display window).
    public var frontIsFullscreen: Bool
    /// Some other process is capturing from a microphone (a call or meeting). Updraft's own processes never count.
    public var micInUseByOthers: Bool
    /// The frontmost app keeps the display awake (playing video, presenting): the user is watching, not away.
    /// Only sampled once the user has been idle for a while.
    public var frontKeepsDisplayAwake: Bool

    public init(idleSeconds: Double = 0, screenLocked: Bool = false, frontBundleID: String? = nil,
                frontIsFullscreen: Bool = false, micInUseByOthers: Bool = false, frontKeepsDisplayAwake: Bool = false) {
        self.idleSeconds = idleSeconds; self.screenLocked = screenLocked; self.frontBundleID = frontBundleID
        self.frontIsFullscreen = frontIsFullscreen; self.micInUseByOthers = micInUseByOthers
        self.frontKeepsDisplayAwake = frontKeepsDisplayAwake
    }
}

/// Real-pointer input that Updraft itself produced (hover, drag, borrowed screen). Posting at the HID level resets the
/// system's idle timer, so without this the user would look "back at the computer" every time the agent moves the
/// mouse while they are away. The CUA process announces its windows; the presence sampler ignores input inside them.
public enum AgentInput {
    public static let notification = Notification.Name("app.updraft.agentInput")

    /// Announce that Updraft posts real input from `start` to `end` (call before and/or after the action).
    public static func announce(start: Date, end: Date) {
        DistributedNotificationCenter.default().postNotificationName(
            notification, object: nil,
            userInfo: ["start": start.timeIntervalSince1970, "end": end.timeIntervalSince1970],
            deliverImmediately: true)
    }
}

/// Keeps the recent agent-input windows (thread-safe); fed by `AgentInput` notifications or directly.
public final class AgentInputWindows: @unchecked Sendable {
    private let lock = NSLock()
    private var windows: [ClosedRange<Date>] = []
    private var observer: NSObjectProtocol?

    public init(listen: Bool = false) {
        guard listen else { return }
        observer = DistributedNotificationCenter.default().addObserver(forName: AgentInput.notification, object: nil,
                                                                     queue: nil) { [weak self] n in
            guard let s = n.userInfo?["start"] as? Double, let e = n.userInfo?["end"] as? Double, e >= s, e - s < 600
            else { return }
            self?.add(Date(timeIntervalSince1970: s)...Date(timeIntervalSince1970: e))
        }
    }

    deinit { if let observer { DistributedNotificationCenter.default().removeObserver(observer) } }

    public func add(_ w: ClosedRange<Date>) {
        lock.withLock {
            windows.append(w)
            let cutoff = Date().addingTimeInterval(-3600)
            windows.removeAll { $0.upperBound < cutoff }
        }
    }

    /// True if an input event at `t` is explained by our own posting (with a little slack for delivery).
    public func covers(_ t: Date, slack: TimeInterval = 1) -> Bool {
        lock.withLock { windows.contains { t >= $0.lowerBound.addingTimeInterval(-0.2) && t <= $0.upperBound.addingTimeInterval(slack) } }
    }
}
