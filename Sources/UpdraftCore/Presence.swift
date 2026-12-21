import Foundation

// MARK: - Where is the user's attention?

/// What the user is doing right now, as far as Updraft can tell. Decides whether the AI may use the screen
/// and how it reports. Pure: derived from `PresenceSignals` plus our own conversation state.
public enum Presence: Equatable, Sendable {
    /// Working together: talking with Updraft now or a moment ago. The AI acts in front of the user.
    case engaged
    /// At the computer doing something else (possibly a full-screen app). Don't take the screen; report quietly.
    case busy(fullscreen: Bool)
    /// No input for a while, screen unlocked. The screen is free; put things back afterwards.
    case away
    /// Screen locked: nothing on screen can be used.
    case locked
    /// Another app is using the microphone (call or meeting): no voice, no screen (it may be shared).
    case inCall

    public struct Thresholds: Sendable {
        /// Talked with Updraft within this window → still working together.
        public var engagedWindow: TimeInterval = 60
        /// After delegating, the user who stays in the same app (not full screen) is still with us for this long:
        /// they are likely watching or waiting, so results are said, not carded.
        public var followWindow: TimeInterval = 600
        /// No hardware input for this long → away.
        public var awayAfter: TimeInterval = 300
        /// Another app must hold the microphone this long before it counts as a call (debounce blips).
        public var callAfter: TimeInterval = 5
        public init() {}
    }

    /// - Parameters:
    ///   - conversationActive: Updraft is in an active voice session right now.
    ///   - lastConversation: when the user last talked with Updraft.
    ///   - frontAtConversation: the frontmost app when they last talked with Updraft.
    public static func classify(_ s: PresenceSignals, conversationActive: Bool, lastConversation: Date?,
                                frontAtConversation: String? = nil,
                                now: Date = Date(), thresholds t: Thresholds = Thresholds()) -> Presence {
        if s.screenLocked { return .locked }
        // A call outranks everything else that is on screen: never speak over it or move things it may be sharing.
        if s.micInUseByOthers { return .inCall }
        if conversationActive { return .engaged }
        let idle = s.idleSeconds >= t.awayAfter
        if let last = lastConversation {
            let since = now.timeIntervalSince(last)
            if since < t.engagedWindow { return .engaged }
            // Delegated and still sitting in the same window: not "busy elsewhere".
            if since < t.followWindow, !idle, !s.frontIsFullscreen, let f = frontAtConversation, f == s.frontBundleID {
                return .engaged
            }
        }
        // Watching a video or presenting without touching anything is not being away.
        if idle, !(s.frontIsFullscreen || s.frontKeepsDisplayAwake) { return .away }
        return .busy(fullscreen: s.frontIsFullscreen)
    }

    /// The user can't see or hear anything right now; news waits until they are back.
    public var isAbsent: Bool { self == .away || self == .locked }
}

// MARK: - May the AI do this step now?

/// What a UI step needs from the machine. Derived from the CUA action, never from the model's say-so.
public enum StepNeed: String, Sendable, Codable, CaseIterable {
    /// Works on a window in the background: AX reads, AX press/set value on native controls, shell, code.
    case background
    /// The target window must be in front (coordinate clicks, web content in a Stage Manager strip window, …).
    case foreground
    /// Needs the real pointer: hover-only controls, dragging a scrubber, canvases.
    case pointer
}

public enum ActDecision: Equatable, Sendable {
    /// Do it now.
    case go
    /// Do it now, then put the user's front app (and pointer, for `.pointer`) back where they were.
    case goThenRestore
    /// The user is using the computer: don't take the screen (not even in a short pause); retry once they are away.
    case waitForUser(reason: String)
    /// Not possible in this state; stop this step and try again later.
    case pause(reason: String)

    public var allowsNow: Bool { self == .go || self == .goThenRestore }
}

public enum ActPolicy {
    public static func decide(_ need: StepNeed, _ presence: Presence) -> ActDecision {
        switch (need, presence) {
        case (_, .locked):
            return .pause(reason: SessionState.lockedMessage)
        case (.background, _):
            return .go
        case (_, .engaged):
            return .go   // in front of the user, who can stop it any time (input lease)
        case (_, .away):
            return .goThenRestore
        case (_, .busy):
            return .waitForUser(reason: "用户正在用电脑，这一步需要\(need == .pointer ? "鼠标" : "前台窗口")：先做不需要界面的部分，用户离开电脑几分钟后再试")
        case (_, .inCall):
            return .pause(reason: "用户正在通话或开会，屏幕可能在共享，这一步需要\(need == .pointer ? "鼠标" : "前台窗口")，通话结束后再做")
        }
    }
}
