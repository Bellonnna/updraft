import ApplicationServices
import Foundation

/// NS text controls apply smart quotes, automatic spelling corrections and
/// double-space substitution to keyboard input. Writing AXSelectedText replaces
/// just the current selection (or inserts at the caret), without touching global
/// text settings, replacing the entire document or simulating those keystrokes.
enum LiteralTyping {
    struct State {
        let count: Int?
        let selection: NSRange?

        func changed(from before: State) -> Bool {
            // Losing an attribute after an edit is not evidence of insertion.
            if let count, let old = before.count, count != old { return true }
            if let selection, let old = before.selection { return selection != old }
            return false
        }
    }

    enum Verification {
        case confirmed, unverifiable

        var note: String? {
            switch self {
            case .confirmed: nil
            case .unverifiable: "AX 已接受文本，写入前无法读取字符数或选区，无法核实写入结果，请勿直接重试"
            }
        }
    }

    private static let warning = "文本可能已写入，请先读取状态确认再决定是否重试"

    /// Only nil permits PID keyboard fallback. A successful write returns
    /// the baseline for verification, even if both attributes are unavailable.
    static func insertIfSupported(_ action: CUAAction, in element: UIElementInfo?,
                                  secure: () -> Bool, writable: () -> (AXError, Bool),
                                  windowReady: () throws -> Bool, read: () -> State,
                                  insert: (String) -> AXError) throws -> State? {
        let text: String
        switch action {
        case .typeText(let value), .typeTextAt(_, let value): text = value
        default: return nil
        }
        try InputEvents.checkKeyboardSafety(action, secure: secure())
        // An empty type_text is a no-op, never a request to delete a selection.
        guard !text.isEmpty, let element else { return nil }
        try InputEvents.checkKeyboardFocus(element, target: action.keyboardTarget)
        guard element.isText, !text.contains(where: { InputEvents.controlKey($0) != nil }) else { return nil }
        guard case (.success, true) = writable() else { return nil }
        let before = read()
        guard try windowReady() else { throw CUAError.failure("目标应用没有可接收键盘的窗口") }
        try Task.checkCancellation()
        try InputEvents.checkKeyboardSafety(action, secure: secure())
        // A failed write may already have taken effect. Never replay it as key events.
        let status = insert(text)
        guard status == .success else {
            throw CUAError.failure("写入 AXSelectedText AXError \(status.rawValue)，\(warning)")
        }
        return before
    }

    static func verify(_ before: State, read: () -> State,
                       isolation: isolated (any Actor)? = #isolation) async throws -> Verification {
        guard before.count != nil || before.selection != nil else { return .unverifiable }
        // Chromium may acknowledge AXSelectedText before updating its AX tree.
        let deadline = ContinuousClock.now + .milliseconds(250)
        while !Task.isCancelled {
            if read().changed(from: before) { return .confirmed }
            let now = ContinuousClock.now
            guard now < deadline else { break }
            do { try await Task.sleep(until: min(deadline, now + .milliseconds(25)), clock: .continuous) }
            catch { break }
        }
        throw CUAError.failure("未确认写入，\(warning)")
    }
}
