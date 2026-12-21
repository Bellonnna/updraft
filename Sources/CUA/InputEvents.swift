import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Keyboard events are PID-directed. Ordinary pointers still require the foreground.
enum InputEvents {
    private enum Failure: Error, CustomStringConvertible {
        case inactive, wrongTarget, invalidInput, unsupportedKey, creationFailed, secureInput, spacesTooLong

        var description: String {
            switch self {
            case .inactive: "目标应用不在前台，无法使用坐标操作，请改用元素 index/selector，或 select_text"
            case .wrongTarget: "Cannot verify the pointer target belongs to the requested app"
            case .invalidInput: "Invalid input event arguments"
            case .unsupportedKey: "Unsupported key or modifier in shortcut"
            case .creationFailed: "Could not create CGEvent"
            case .secureInput: "系统处于安全输入状态（如密码框），已拒绝键盘注入"
            case .spacesTooLong: "连续空格超过 20 个 UTF-16 码元，已拒绝文本注入"
            }
        }
    }

    private static func requireActive(_ pid: pid_t) throws {
        try checkPointerSafety(frontmost: pid > 0 && pid != getpid() && NSRunningApplication(processIdentifier: pid)?.isActive == true)
    }

    static func checkPointerSafety(frontmost: Bool) throws {
        guard frontmost else { throw Failure.inactive }
    }

    @discardableResult
    static func hitTest(_ point: CGPoint, pid: pid_t) throws -> AXUIElement {
        let x = Float(point.x), y = Float(point.y)
        guard x.isFinite, y.isFinite else { throw Failure.invalidInput }
        try requireActive(pid)
        var hit: AXUIElement?
        var owner: pid_t = 0
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), x, y, &hit) == .success,
              let hit, AXUIElementGetPid(hit, &owner) == .success
        else { throw Failure.wrongTarget }
        try checkHitOwner(owner, target: pid)
        return hit
    }

    // A click-through canvas may expose the external app below. If AX returns
    // the HUD, an approval panel or any other app instead, refuse the click.
    static func checkHitOwner(_ owner: pid_t, target: pid_t) throws {
        guard target > 0, target != getpid(), owner == target else { throw Failure.wrongTarget }
    }

    static func checkKeyboardSafety(_ action: CUAAction, secure: Bool) throws {
        if secure && action.isKeyboard { throw Failure.secureInput }
    }

    /// Typing and autocorrection can change the value and geometry between
    /// approval and dispatch. Check identity and any requested selector instead.
    static func checkKeyboardFocus(_ current: UIElementInfo, prior: UIElementInfo? = nil,
                                   target: ElementTarget?) throws {
        guard !current.isSecure else { throw Failure.secureInput }
        guard current.enabled else { throw CUAError.failure("键盘输入目标不可用") }
        if let prior {
            guard prior.role == current.role, prior.subrole == current.subrole,
                  prior.identifier == current.identifier, prior.label == current.label, prior.url == current.url
            else { throw CUAError.failure("键盘输入目标已变化，请重新确认焦点") }
        }
        if case .selector(let selector) = target, !selector.matches(current) {
            throw CUAError.failure("当前焦点不匹配 selector，请先聚焦目标元素")
        }
    }

    // Swift treats CRLF as one Character. Use the same mapping for approval
    // and dispatch so a pasted Windows line ending never submits twice.
    static func controlKey(_ character: Character) -> String? {
        switch character {
        case "\n", "\r", "\r\n": "return"
        case "\t": "tab"
        default: nil
        }
    }

    enum KeyboardCheck { case initial, originalFocus, ownedWindow }

    static func postKeyboard(_ action: CUAAction, pid: pid_t,
                             windowReady: (KeyboardCheck) throws -> Bool,
                             secure: () -> Bool = { IsSecureEventInputEnabled() },
                             post: (CGEvent, pid_t) -> Void = { $0.postToPid($1) }) throws {
        guard pid > 0, pid != getpid() else { throw Failure.invalidInput }
        try checkKeyboardSafety(action, secure: secure())
        var check = KeyboardCheck.initial
        func send(_ code: CGKeyCode, flags: CGEventFlags = [], text: [UInt16] = []) throws {
            try Task.checkCancellation()
            guard try windowReady(check) else { throw CUAError.failure("目标应用没有可接收键盘的窗口") }
            try sendKey(code, flags: flags, text: text, action: action, pid: pid, secure: secure, post: post)
        }
        switch action {
        case .pressKey(let combo), .pressKeyAt(_, let combo):
            let key = try parse(combo)
            try send(key.code, flags: key.flags)
        case .typeText(let text), .typeTextAt(_, let text):
            // Validate even the last run before posting any text or Return.
            var keys: [(code: CGKeyCode, text: [UInt16])] = []
            var start = text.startIndex
            for index in text.indices {
                guard let key = controlKey(text[index]) else { continue }
                keys += try unicodeChunks(String(text[start..<index])).map { (0, $0) }
                keys.append((try parse(key).code, []))
                start = text.index(after: index)
            }
            keys += try unicodeChunks(String(text[start...])).map { (0, $0) }
            for (index, key) in keys.enumerated() {
                do {
                    try send(key.code, text: key.text)
                } catch where index > 0 {
                    throw CUAError.failure("文本可能已部分写入，请先读取状态确认再决定是否重试（\(error)）")
                }
                // Only Tab and Return have no Unicode payload. Either can
                // intentionally move focus or open a new sheet in this app.
                if key.text.isEmpty { check = .ownedWindow }
                else if check == .initial { check = .originalFocus }
            }
        default: throw Failure.invalidInput
        }
    }

    // Carry only this dispatch's lease across the AXBackend boundary, even when
    // two engines share a backend. Never run the full preflight during a drag.
    @TaskLocal static var dragLeaseValid: (@Sendable () async -> Bool)?

    static func checkLease(_ valid: (@Sendable () async -> Bool)?) async throws {
        try Task.checkCancellation()
        if let valid, !(await valid()) { throw CUAError.failure("输入租约已失效") }
        try Task.checkCancellation()
    }

    /// No suspension between events. The release must reach the original PID
    /// even when cancellation arrives while posting down.
    static func clickPair(down: () -> Void, up: () -> Void) throws {
        try Task.checkCancellation()
        down()
        defer { up() }
        try Task.checkCancellation()
    }

    static func postPointer(_ action: CUAAction, pid: pid_t) async throws {
        try requireActive(pid)
        switch action {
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
                try clickPair(down: { down.postToPid(pid) }, up: { up.postToPid(pid) })
            }
        case .scroll(let dx, let dy):
            guard let point = CGEvent(source: nil)?.location,
                  let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                      wheel1: dy, wheel2: dx, wheel3: 0)
            else { throw Failure.creationFailed }
            try hitTest(point, pid: pid)
            event.location = point
            try Task.checkCancellation()
            event.postToPid(pid)
        case .drag(let from, let to):
            try hitTest(from, pid: pid)
            try hitTest(to, pid: pid)
            try await drag(from: from, to: to, pid: pid, checkActive: { try requireActive(pid) },
                           secure: { IsSecureEventInputEnabled() }, post: { $0.postToPid($1) })
        default:
            throw Failure.invalidInput
        }
    }

    static func drag(from: CGPoint, to: CGPoint, pid: pid_t, checkActive: () throws -> Void,
                     secure: () -> Bool, post: (CGEvent, pid_t) -> Void,
                     isolation: isolated (any Actor)? = #isolation) async throws {
        let dx = to.x - from.x, dy = to.y - from.y
        let segments = Int(max(1, min(120, ceil(hypot(dx, dy) / 8))))
        // Prepare the full rollback before pressing down. Cleanup must work even
        // after cancellation, lease revocation, loss of focus or event allocation failure.
        let down = try mouse(.leftMouseDown, from)
        let back = try mouse(.leftMouseDragged, from)
        let up = try mouse(.leftMouseUp, from)
        let escape = CGKeyCode(kVK_Escape)
        guard let escDown = CGEvent(keyboardEventSource: nil, virtualKey: escape, keyDown: true),
              let escUp = CGEvent(keyboardEventSource: nil, virtualKey: escape, keyDown: false)
        else { throw Failure.creationFailed }
        escDown.flags = []
        escUp.flags = []
        // Hit tests and event creation can outlive the lease. Recheck before
        // down: if revoked just after it, a down/up at the source can still click.
        if let valid = dragLeaseValid { try await checkLease(valid) }
        try checkActive()
        try Task.checkCancellation()
        post(down, pid)
        var lastMove: CGPoint?
        var completed = false
        defer {
            if completed {
                up.location = to
            } else if let lastMove {
                // Until a drag starts, Esc could dismiss the containing sheet.
                if hypot(lastMove.x - from.x, lastMove.y - from.y) >= 3, !secure() {
                    post(escDown, pid)
                    post(escUp, pid)
                }
                post(back, pid)
            }
            post(up, pid)
        }
        for i in 1...segments {
            if let valid = dragLeaseValid { try await checkLease(valid) }
            else { try Task.checkCancellation() }
            let t = CGFloat(i) / CGFloat(segments)
            try checkActive()
            let point = CGPoint(x: from.x + t * dx, y: from.y + t * dy)
            post(try mouse(.leftMouseDragged, point), pid)
            lastMove = point
        }
        // The final move commits the drag. Even a concurrent cancellation
        // must now release at the destination without sending Esc or moving back.
        completed = true
    }

    static func mouse(_ type: CGEventType, _ point: CGPoint,
                              _ button: CGMouseButton = .left, _ count: Int = 1) throws -> CGEvent {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: button)
        else { throw Failure.creationFailed }
        event.setIntegerValueField(.mouseEventClickState, value: Int64(count))
        return event
    }

    // Validate the entire payload before posting any events.
    static func unicodeChunks(_ text: String) throws -> [[UInt16]] {
        let limit = 20
        var chunks: [[UInt16]] = []
        var current: [UInt16] = []
        var trailingSpaces = 0
        for scalar in text.unicodeScalars {
            let isSpace = scalar.properties.generalCategory == .spaceSeparator
            let width = scalar.utf16.count
            if current.count + width > limit {
                // Carry an unfinished space run across the boundary as a unit.
                let carry = isSpace ? trailingSpaces : 0
                guard carry + width <= limit else { throw Failure.spacesTooLong }
                chunks.append(Array(current.dropLast(carry)))
                current = Array(current.suffix(carry))
            }
            current.append(contentsOf: scalar.utf16)
            trailingSpaces = isSpace ? trailingSpaces + width : 0
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    private static func sendKey(_ code: CGKeyCode, flags: CGEventFlags,
                                text: [UInt16], action: CUAAction, pid: pid_t,
                                secure: () -> Bool, post: (CGEvent, pid_t) -> Void) throws {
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
        // Secure input can turn on between chunks. Always pair a posted down with its up.
        try Task.checkCancellation()
        try checkKeyboardSafety(action, secure: secure())
        post(down, pid)
        post(up, pid)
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
