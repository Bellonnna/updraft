import CoreGraphics
import Foundation

/// Login-session facts that decide whether acting on the UI makes sense at all.
public enum SessionState {
    /// True while the screen is locked (login window / screensaver password). Windows are hidden from AX
    /// and secure input is on, so CUA can only fail; tell the model to stop instead of letting it retry.
    public static var screenLocked: Bool {
        let d = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? ((d["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false)
    }

    public static let lockedMessage = "屏幕已锁定：窗口不可见，键盘也被系统保护，现在无法操作电脑。请停止尝试，告诉用户解锁后再继续。"
}
