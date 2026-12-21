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

    public init(idleSeconds: Double = 0, screenLocked: Bool = false, frontBundleID: String? = nil,
                frontIsFullscreen: Bool = false, micInUseByOthers: Bool = false) {
        self.idleSeconds = idleSeconds; self.screenLocked = screenLocked; self.frontBundleID = frontBundleID
        self.frontIsFullscreen = frontIsFullscreen; self.micInUseByOthers = micInUseByOthers
    }
}
