import AppKit
import ApplicationServices
import UpdraftCore

/// What the user has selected in the frontmost app, read through Accessibility (no copy, the clipboard is
/// untouched). Password managers (SafetyGate) and secure text fields are never read.
public enum SelectedText {
    public struct Selection: Sendable, Equatable {
        public let app: String
        public let text: String
        public let truncated: Bool
    }

    public static func current(maxCharacters: Int = 4000) -> Selection? {
        guard AXIsProcessTrusted(), let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              !SafetyGate().deniedApps.contains(front.bundleIdentifier ?? "") else { return nil }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let focused: AXUIElement = attribute(app, kAXFocusedUIElementAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(focused, 0.3)
        let role: String? = attribute(focused, kAXRoleAttribute)
        let subrole: String? = attribute(focused, kAXSubroleAttribute)
        guard !isSecure(role: role, subrole: subrole) else { return nil }
        guard let raw: String = attribute(focused, kAXSelectedTextAttribute) else { return nil }
        return clip(raw, app: front.localizedName ?? front.bundleIdentifier ?? "前台应用", maxCharacters: maxCharacters)
    }

    static func isSecure(role: String?, subrole: String?) -> Bool {
        role == "AXSecureTextField" || subrole == (kAXSecureTextFieldSubrole as String)
    }

    /// Trimmed; nil when empty; cut at `maxCharacters`.
    static func clip(_ raw: String, app: String, maxCharacters: Int) -> Selection? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let cut = text.count > maxCharacters
        return Selection(app: app, text: cut ? String(text.prefix(maxCharacters)) : text, truncated: cut)
    }

    private static func attribute<T>(_ element: AXUIElement, _ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success, let value else { return nil }
        if T.self == AXUIElement.self {
            guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! T)
        }
        return value as? T
    }
}
