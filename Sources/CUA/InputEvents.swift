import AppKit
import ApplicationServices

/// CGEvent fallback for foreground applications. All points are global Quartz points.
enum InputEvents {
    private enum Failure: Error, CustomStringConvertible {
        case inactive, wrongTarget, invalidInput, unsupportedKey, creationFailed

        var description: String {
            switch self {
            case .inactive: "Target app is no longer frontmost"
            case .wrongTarget: "Cannot verify the pointer target belongs to the requested app"
            case .invalidInput: "Invalid input event arguments"
            case .unsupportedKey: "Unsupported key or modifier in shortcut"
            case .creationFailed: "Could not create CGEvent"
            }
        }
    }

    private static func requireActive(_ pid: pid_t) throws {
        guard pid > 0, NSRunningApplication(processIdentifier: pid)?.isActive == true
        else { throw Failure.inactive }
    }

    @discardableResult
    static func hitTest(_ point: CGPoint, pid: pid_t) throws -> AXUIElement {
        let x = Float(point.x), y = Float(point.y)
        guard x.isFinite, y.isFinite else { throw Failure.invalidInput }
        try requireActive(pid)
        var hit: AXUIElement?
        var owner: pid_t = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), x, y, &hit) == .success,
              let hit, AXUIElementGetPid(hit, &owner) == .success, owner == pid
        else { throw Failure.wrongTarget }
        return hit
    }

    static func post(_ action: CUAAction, pid: pid_t) throws {
        try requireActive(pid)
        switch action {
        case .pressKey(let combo):
            let key = try parse(combo)
            try sendKey(key.code, flags: key.flags, pid: pid)
        case .typeText(let text):
            for chunk in unicodeChunks(text) {
                try Task.checkCancellation()
                try sendKey(0, text: chunk, pid: pid)
            }
        case .click(let point, let button, let count):
            guard (1...3).contains(count) else { throw Failure.invalidInput }
            let types: (CGMouseButton, CGEventType, CGEventType) = switch button {
            case .left: (.left, .leftMouseDown, .leftMouseUp)
            case .right: (.right, .rightMouseDown, .rightMouseUp)
            case .middle: (.center, .otherMouseDown, .otherMouseUp)
            }
            try hitTest(point, pid: pid)
            for i in 1...count {
                let down = try mouse(types.1, point, types.0, i)
                let up = try mouse(types.2, point, types.0, i)
                try requireActive(pid)
                down.postToPid(pid)
                up.postToPid(pid)
            }
        case .scroll(let dx, let dy):
            guard let point = CGEvent(source: nil)?.location,
                  let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                      wheel1: dy, wheel2: dx, wheel3: 0)
            else { throw Failure.creationFailed }
            try hitTest(point, pid: pid)
            event.location = point
            event.postToPid(pid)
        case .drag(let from, let to):
            try hitTest(from, pid: pid)
            try hitTest(to, pid: pid)
            let down = try mouse(.leftMouseDown, from)
            let up = try mouse(.leftMouseUp, to)
            let dx = to.x - from.x, dy = to.y - from.y
            let segments = Int(max(1, min(120, ceil(hypot(dx, dy) / 8))))
            down.postToPid(pid)
            defer { up.postToPid(pid) }
            for i in 1...segments {
                let t = CGFloat(i) / CGFloat(segments)
                let point = CGPoint(x: from.x + t * dx, y: from.y + t * dy)
                try mouse(.leftMouseDragged, point).postToPid(pid)
            }
        default:
            throw Failure.invalidInput
        }
    }

    private static func mouse(_ type: CGEventType, _ point: CGPoint,
                              _ button: CGMouseButton = .left, _ count: Int = 1) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: button)
        else { throw Failure.creationFailed }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        return event
    }

    // Leave room in the event's Unicode payload and never split a surrogate pair.
    static func unicodeChunks(_ text: String) -> [[UInt16]] {
        var chunks: [[UInt16]] = []
        var current: [UInt16] = []
        for scalar in text.unicodeScalars {
            if current.count + scalar.utf16.count > 20 {
                chunks.append(current)
                current = []
            }
            current.append(contentsOf: scalar.utf16)
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static func sendKey(_ code: CGKeyCode, flags: CGEventFlags = [],
                                text: [UInt16] = [], pid: pid_t) throws {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
        else { throw Failure.creationFailed }
        // Attach modifiers to both events without leaving modifier keys held globally.
        down.flags = flags
        up.flags = flags
        if !text.isEmpty {
            down.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text)
            up.keyboardSetUnicodeString(stringLength: text.count, unicodeString: text)
        }
        try requireActive(pid)
        down.postToPid(pid)
        up.postToPid(pid)
    }

    // ANSI virtual key positions (shortcuts only). Free-form text uses Unicode above.
    private static let codes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
        "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
        "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
        "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "return": 36,
        "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
        "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50, "delete": 51, "esc": 53,
        "home": 115, "pageup": 116, "forwarddelete": 117, "end": 119, "pagedown": 121,
        "left": 123, "right": 124, "down": 125, "up": 126,
    ]

    static func canonicalCombo(_ combo: String) throws -> String {
        try parse(combo).canonical
    }

    private static func parse(_ combo: String) throws -> (canonical: String, code: CGKeyCode, flags: CGEventFlags) {
        let aliases = ["command": "cmd", "control": "ctrl", "alt": "option",
                       "escape": "esc", "enter": "return", "backspace": "delete"]
        let tokens = combo.lowercased().components(separatedBy: "+").map {
            let token = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return aliases[token] ?? token
        }
        guard let key = tokens.last, let code = codes[key] else { throw Failure.unsupportedKey }
        var modifiers = Set(tokens.dropLast())
        let order: [(String, CGEventFlags)] = [
            ("cmd", .maskCommand), ("ctrl", .maskControl), ("option", .maskAlternate), ("shift", .maskShift),
        ]
        var parts: [String] = []
        var flags: CGEventFlags = []
        for (name, flag) in order where modifiers.remove(name) != nil {
            parts.append(name)
            flags.insert(flag)
        }
        guard modifiers.isEmpty else { throw Failure.unsupportedKey }
        return ((parts + [key]).joined(separator: "+"), code, flags)
    }
}
