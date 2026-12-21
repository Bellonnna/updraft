import Foundation

/// NS text controls apply smart quotes, automatic spelling corrections and
/// double-space substitution to keyboard input. Writing AXSelectedText replaces
/// just the current selection (or inserts at the caret), without touching global
/// text settings, replacing the entire document or simulating those keystrokes.
enum LiteralTyping {
    /// False means no write was attempted, and PID keyboard fallback is safe.
    static func insertIfSupported(_ action: CUAAction, in element: UIElementInfo?,
                                  secure: () -> Bool, writable: () throws -> Bool,
                                  windowReady: () throws -> Bool, insert: (String) throws -> Void) throws -> Bool {
        let text: String
        switch action {
        case .typeText(let value), .typeTextAt(_, let value): text = value
        default: return false
        }
        try InputEvents.checkKeyboardSafety(action, secure: secure())
        // An empty type_text is a no-op, never a request to delete a selection.
        guard !text.isEmpty, let element else { return false }
        try InputEvents.checkKeyboardFocus(element, target: action.keyboardTarget)
        guard element.isText, try writable() else { return false }
        guard try windowReady() else { throw CUAError.failure("目标应用没有可接收键盘的窗口") }
        try Task.checkCancellation()
        try InputEvents.checkKeyboardSafety(action, secure: secure())
        // A failed write may already have taken effect. Never replay it as key events.
        try insert(text)
        return true
    }
}
