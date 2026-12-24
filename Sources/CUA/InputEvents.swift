import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Synchronization
import UpdraftCore

/// Presence uses intervals. Lease checks must distinguish individual postings
/// so an intervening physical keystroke or mouse movement still wins.
public enum CUAPointerInput {
    public static let windows = AgentInputWindows()

    struct History: Sendable {
        var last: [UInt32: Date] = [:]
        var position: CGPoint?

        mutating func record(_ type: CGEventType, at time: Date, point: CGPoint) {
            last[type.rawValue] = time
            position = point
        }

        func owns(_ type: CGEventType, at time: Date, location: CGPoint?) -> Bool {
            // WindowServer stamps an event when it processes it, which can lag our post under load.
            guard let sent = last[type.rawValue], (-0.005...0.05).contains(time.timeIntervalSince(sent)) else { return false }
            // Later drag events may have moved the cursor since the last mouseMoved.
            if type == .mouseMoved || type == .leftMouseDragged, let location, let position {
                return hypot(location.x - position.x, location.y - position.y) <= 2
            }
            return true
        }
    }

    private static let history = Mutex(History())

    public static func owns(_ type: CGEventType, at time: Date, location: CGPoint?) -> Bool {
        history.withLock { $0.owns(type, at: time, location: location) }
    }

    public static func didWarp(to point: CGPoint) {
        history.withLock { $0.position = point }
    }

    static func post(_ event: CGEvent) {
        // Constructed events carry timestamp 0, which the system stamps at post time. That keeps
        // pre-allocated rollback and mouse-up events correct (and the clock's units are not ours to guess).
        let type = event.type, point = event.location
        history.withLock { $0.record(type, at: Date(), point: point) }
        event.post(tap: .cghidEventTap)
    }

    static func announce(start: Date, end: Date) {
        windows.add(start...max(start, end))
        AgentInput.announce(start: start, end: end)
    }
}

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

    /// The real user touched the mouse or keyboard: they have the pointer now.
    struct LeaseLost: Error, CustomStringConvertible {
        var description: String { "输入租约已失效：用户正在操作鼠标或键盘" }
    }

    static func checkLease(_ valid: (@Sendable () async -> Bool)?) async throws {
        try Task.checkCancellation()
        if let valid, !(await valid()) { throw LeaseLost() }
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
            let started = Date()
            defer { CUAPointerInput.announce(start: started, end: Date()) }
            for i in 1...count {
                let down = try mouse(types.1, point, types.0, i)
                let up = try mouse(types.2, point, types.0, i)
                try requireActive(pid)
                try clickPair(down: { down.postToPid(pid) }, up: { up.postToPid(pid) })
            }
        case .scroll(let dx, let dy):
            guard var point = CGEvent(source: nil)?.location,
                  let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                      wheel1: dy, wheel2: dx, wheel3: 0)
            else { throw Failure.creationFailed }
            // Scrolling goes to whatever is under the pointer. On a borrowed screen the pointer
            // is still wherever the user left it, so put it over the target window first.
            if pointerBorrowed, (try? hitTest(point, pid: pid)) == nil, let center = frontWindowCenter(pid: pid) {
                let moved = Date()
                CUAPointerInput.announce(start: moved, end: moved.addingTimeInterval(0.1))
                if CGWarpMouseCursorPosition(center) == .success { CUAPointerInput.didWarp(to: center); point = center }
            }
            try hitTest(point, pid: pid)
            event.location = point
            try Task.checkCancellation()
            let started = Date()
            event.postToPid(pid)
            CUAPointerInput.announce(start: started, end: Date())
        case .hover(let point, let dwellMs):
            try await Pointer.live(pid: pid).hover(point, dwellMs: dwellMs)
        case .drag(let from, let to):
            try await Pointer.live(pid: pid).drag(from: from, to: to)
        default:
            throw Failure.invalidInput
        }
    }

    /// Set by the engine when this step runs on a borrowed screen (user away): the pointer may be
    /// moved for it, and the borrow restores it afterwards.
    @TaskLocal static var pointerBorrowed = false

    static func frontWindowCenter(pid: pid_t) -> CGPoint? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in list where (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
            && (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 {
            guard let b = info[kCGWindowBounds as String] as? NSDictionary,
                  let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width >= 50, r.height >= 50 else { continue }
            return CGPoint(x: r.midX, y: r.midY)
        }
        return nil
    }

    struct Pointer {
        let hit: (CGPoint) throws -> Void
        let checkActive: () throws -> Void
        let warp: (CGPoint) throws -> Void
        let hid: (CGEvent) -> Void
        let secure: () -> Bool
        let escape: (CGEvent) -> Void
        let announce: (Date, Date) -> Void
        let sleep: @Sendable (Duration) async throws -> Void
        /// Where the cursor is now (to release under the user's hand without moving it).
        var location: () -> CGPoint? = { nil }

        static func live(pid: pid_t) -> Pointer {
            Pointer(hit: { _ = try hitTest($0, pid: pid) }, checkActive: { try requireActive(pid) },
                    warp: { point in
                        guard CGWarpMouseCursorPosition(point) == .success else {
                            throw CUAError.failure("无法移动系统指针")
                        }
                    }, hid: CUAPointerInput.post, secure: { IsSecureEventInputEnabled() },
                    escape: { $0.postToPid(pid) }, announce: CUAPointerInput.announce,
                    sleep: { try await Task.sleep(for: $0) }, location: { CGEvent(source: nil)?.location })
        }

        private func ready(isolation: isolated (any Actor)? = #isolation) async throws {
            try await checkLease(dragLeaseValid)
            try checkActive()
            try Task.checkCancellation()
        }

        func hover(_ point: CGPoint, dwellMs: Int,
                   isolation: isolated (any Actor)? = #isolation) async throws {
            guard (0...10_000).contains(dwellMs) else { throw Failure.invalidInput }
            try hit(point)
            let move = try mouse(.mouseMoved, point, .left, 0)
            try await ready()
            let start = Date()
            // Announce before posting so other processes sampling idle time never see our move as the user.
            announce(start, start.addingTimeInterval(0.1))
            try warp(point)
            hid(move)
            // A long dwell must not mask real user input as our own.
            announce(start, Date())
            for elapsed in stride(from: 0, to: dwellMs, by: 50) {
                try await sleep(.milliseconds(min(50, dwellMs - elapsed)))
                try await ready()
            }
        }

        func drag(from: CGPoint, to: CGPoint, isolation: isolated (any Actor)? = #isolation) async throws {
            try hit(from)
            try hit(to)
            // Prepare every event before pressing down. Cleanup must work even after
            // cancellation, lease revocation, loss of focus or event allocation failure.
            let down = try mouse(.leftMouseDown, from)
            let back = try mouse(.leftMouseDragged, from)
            let up = try mouse(.leftMouseUp, from)
            // The first segment crosses AppKit's drag threshold (~3 pt), so an abort can't be read as a click.
            let distance = hypot(to.x - from.x, to.y - from.y)
            let first = distance > 0 ? min(1, 6 / distance) : 1
            let points = (1...10).map { i -> CGPoint in
                let t = max(CGFloat(i) / 10, first)
                return t >= 1 ? to : CGPoint(x: from.x + t * (to.x - from.x), y: from.y + t * (to.y - from.y))
            }
            let moves = try points.map { try mouse(.leftMouseDragged, $0) }
            let code = CGKeyCode(kVK_Escape)
            guard let escDown = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                  let escUp = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
            else { throw Failure.creationFailed }
            escDown.flags = []
            escUp.flags = []
            // Hit tests and event creation can outlive the lease. Recheck right before down.
            try await ready()
            let start = Date()
            // Provisional window first: another process may sample idle time mid-drag.
            announce(start, start.addingTimeInterval(0.25))
            try warp(from)
            defer { announce(start, Date()) }
            hid(down)
            // First segment with no suspension after down, so no abort can turn into a
            // down/up click on the source element.
            try? warp(points[0])
            hid(moves[0])
            var lastMove = points[0]
            enum Outcome { case completed, cancelled, userTookOver, failed }
            var outcome = Outcome.failed
            defer {
                func escapeIfMoved() {
                    // Esc stays PID-directed even if another app took focus. It cancels drag sessions.
                    if hypot(lastMove.x - from.x, lastMove.y - from.y) >= 3, !secure() {
                        escape(escDown)
                        escape(escUp)
                    }
                }
                // A cancel can race the user grabbing the mouse (emergency stop revokes the lease and
                // cancels). If the pointer is no longer where we left it, someone else moved it.
                if outcome != .completed, outcome != .userTookOver, let now = location(),
                   hypot(now.x - lastMove.x, now.y - lastMove.y) > 2 {
                    outcome = .userTookOver
                }
                switch outcome {
                case .completed:
                    up.location = to
                case .userTookOver:
                    // The user has the mouse (or another app has the focus): never move the
                    // cursor under them. Cancel our drag and release where the pointer is.
                    escapeIfMoved()
                    up.location = location() ?? lastMove
                case .cancelled, .failed:
                    // Nobody else is using the pointer: return to the start so the value is unchanged.
                    escapeIfMoved()
                    try? warp(from)
                    hid(back)
                }
                hid(up)
            }
            do {
                for (point, move) in zip(points, moves).dropFirst() {
                    try await sleep(.milliseconds(12))
                    try await ready()
                    try warp(point)
                    hid(move)
                    lastMove = point
                }
            } catch is LeaseLost {
                outcome = .userTookOver
                throw LeaseLost()
            } catch is CancellationError {
                // Already at the destination (short drags get there on the first segment): it is done.
                if lastMove == to { outcome = .completed; return }
                outcome = .cancelled
                throw CancellationError()
            } catch let error as Failure where error == .inactive {
                outcome = .userTookOver
                throw error
            }
            // A concurrent cancellation after the final move must release at the destination.
            outcome = .completed
        }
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
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
        "f9": 101, "f10": 109, "f11": 103, "f12": 111,
    ]

    /// Names other harnesses and models use (xdotool, DOM key names, macOS symbols).
    private static let aliases = [
        "command": "cmd", "super": "cmd", "meta": "cmd", "control": "ctrl", "alt": "option", "opt": "option",
        "escape": "esc", "enter": "return", "backspace": "delete",
        "arrowup": "up", "arrowdown": "down", "arrowleft": "left", "arrowright": "right",
        "pgup": "pageup", "pgdn": "pagedown", "page_up": "pageup", "page_down": "pagedown",
        "prior": "pageup", "next": "pagedown", "spacebar": "space",
    ]
    private static let symbols: [Character: String] = ["⌘": "cmd", "⌥": "option", "⌃": "ctrl", "⇧": "shift"]

    /// Split a shortcut into tokens. "+" is the documented separator; "-" is accepted when there is
    /// no "+" ("cmd-c", "cmd--" for minus). Leading ⌘⌥⌃⇧ symbols become modifiers. Anything
    /// malformed (empty parts such as "cmd++a") yields an empty token and fails closed.
    static func tokens(_ combo: String) -> [String] {
        var rest = Substring(combo.trimmingCharacters(in: .whitespacesAndNewlines))
        var mods: [String] = []
        while let c = rest.first, let m = symbols[c] {
            mods.append(m); rest = rest.dropFirst()
            if rest.count > 1, rest.first == "+" || rest.first == "-" { rest = rest.dropFirst() }
        }
        let s = String(rest)
        let sep: Character = s.contains("+") || s.count <= 1 || !s.contains("-") ? "+" : "-"
        var parts = s.split(separator: sep, omittingEmptySubsequences: false).map(String.init)
        if sep == "-", parts.count >= 3, parts.suffix(2).allSatisfy(\.isEmpty) { parts.removeLast(2); parts.append("-") }
        return (mods + parts).map {
            let t = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return aliases[t] ?? t
        }
    }

    static func canonicalCombo(_ combo: String) throws -> String {
        try parse(combo).canonical
    }

    private static func parse(_ combo: String) throws -> (canonical: String, code: CGKeyCode, flags: CGEventFlags) {
        let tokens = tokens(combo)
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
