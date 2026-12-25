import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Shortcuts pressed at the HID level, as on the physical keyboard, so system shortcuts reach the system
/// (⌘Space Spotlight, ⌃↑ Mission Control, ⌘⇧5 screenshots, ⌘Tab) — per-app key events never do.
/// Text then goes to whichever process has focus afterwards, posted to that process directly so the user's
/// input method can't swallow it. Callers hold an input lease and run the safety gate first.
public enum SystemKeys {
    public struct Focus: Sendable, Equatable {
        public let pid: pid_t
        public let bundleID: String?
        public let appName: String?
        public let role: String?
        public let secure: Bool
    }

    public enum Failure: Error, CustomStringConvertible {
        case unsupported(String), forbidden(String), noFocus, secureField, secureInput, creationFailed
        public var description: String {
            switch self {
            case .unsupported(let k): "不支持的按键「\(k)」，用 cmd/ctrl/option/shift 加字母、数字、space、return、esc、tab、方向键或 f1–f12"
            case .forbidden(let k): "\(k) 会锁屏、注销或强制退出，不按"
            case .noFocus: "按完键后没有可以输入的地方"
            case .secureField: "焦点在密码框里，不输入"
            case .secureInput: "有程序开着安全输入（比如密码框），不输入"
            case .creationFailed: "无法生成键盘事件"
            }
        }
    }

    public static func canonical(_ combo: String) throws -> String {
        do { return try InputEvents.canonicalCombo(combo) } catch { throw Failure.unsupported(combo) }
    }

    private static let modifierKeys: [(CGEventFlags, CGKeyCode)] = [
        (.maskCommand, CGKeyCode(kVK_Command)), (.maskControl, CGKeyCode(kVK_Control)),
        (.maskAlternate, CGKeyCode(kVK_Option)), (.maskShift, CGKeyCode(kVK_Shift)),
    ]

    /// Lock screen, log out, force quit: never pressed for the assistant, whatever the spelling ("⌃⌘Q",
    /// "ctrl+cmd+q", "cmd+control+q" all normalize to the same canonical form before this check).
    public static let forbidden: Set<String> = Set(["ctrl+cmd+q", "cmd+shift+q", "cmd+option+shift+q", "cmd+option+esc"]
        .compactMap { try? InputEvents.canonicalCombo($0) })

    public static func isForbidden(_ combo: String) -> Bool {
        guard let c = try? InputEvents.canonicalCombo(combo) else { return false }
        return forbidden.contains(c)
    }

    /// Modifiers go down first and up last, like fingers on keys; some system shortcuts ignore a bare flagged key.
    public static func press(_ combo: String) throws {
        let key: (canonical: String, code: CGKeyCode, flags: CGEventFlags)
        do { key = try InputEvents.parse(combo) } catch { throw Failure.unsupported(combo) }
        guard !forbidden.contains(key.canonical) else { throw Failure.forbidden(key.canonical) }
        let source = CGEventSource(stateID: .hidSystemState)
        var held: CGEventFlags = []
        var events: [CGEvent] = []
        func make(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) throws {
            guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { throw Failure.creationFailed }
            e.flags = flags
            events.append(e)
        }
        let mods = modifierKeys.filter { key.flags.contains($0.0) }
        for (flag, code) in mods { held.insert(flag); try make(code, down: true, flags: held) }
        try make(key.code, down: true, flags: held)
        try make(key.code, down: false, flags: held)
        for (flag, code) in mods.reversed() { held.remove(flag); try make(code, down: false, flags: held) }
        for e in events {
            e.post(tap: .cghidEventTap)
            usleep(6_000)
        }
    }

    /// The focused element system-wide: which process will receive typing, and whether it is a password field.
    public static func focus() -> Focus? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.3)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return nil }
        func string(_ attr: String) -> String? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, attr as CFString, &v) == .success ? v as? String : nil
        }
        let app = NSRunningApplication(processIdentifier: pid)
        return Focus(pid: pid, bundleID: app?.bundleIdentifier, appName: app?.localizedName,
                     role: string(kAXRoleAttribute), secure: string(kAXSubroleAttribute) == kAXSecureTextFieldSubrole)
    }

    /// The focused element's text value (to check that typing landed), if it exposes one.
    public static func focusedValue() -> String? {
        let system = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        var text: CFTypeRef?
        return AXUIElementCopyAttributeValue(value as! AXUIElement, kAXValueAttribute as CFString, &text) == .success ? text as? String : nil
    }

    /// Wait (briefly) for focus to land somewhere other than `before` — e.g. Spotlight's field after ⌘Space.
    public static func awaitFocus(changedFrom before: Focus?, timeout: TimeInterval = 0.8) async -> Focus? {
        let end = Date().addingTimeInterval(timeout)
        var last = focus()
        while Date() < end {
            if let f = last, f != before { return f }
            try? await Task.sleep(for: .milliseconds(60))
            last = focus()
        }
        return last
    }

    /// Type into the focused process. Unicode chunks posted to that pid, as the CUA engine does for apps.
    public static func type(_ text: String, into focus: Focus) throws {
        guard !focus.secure else { throw Failure.secureField }
        guard !IsSecureEventInputEnabled() else { throw Failure.secureInput }
        for chunk in try InputEvents.unicodeChunks(text) {
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else { throw Failure.creationFailed }
            down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: chunk)
            down.postToPid(focus.pid)
            up.postToPid(focus.pid)
            usleep(4_000)
        }
    }

    /// Return (or any key) to the focused process only.
    public static func press(_ combo: String, into focus: Focus) throws {
        let key: (canonical: String, code: CGKeyCode, flags: CGEventFlags)
        do { key = try InputEvents.parse(combo) } catch { throw Failure.unsupported(combo) }
        guard !forbidden.contains(key.canonical) else { throw Failure.forbidden(key.canonical) }
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key.code, keyDown: false) else { throw Failure.creationFailed }
        down.flags = key.flags; up.flags = key.flags
        down.postToPid(focus.pid)
        up.postToPid(focus.pid)
    }
}
