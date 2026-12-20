import XCTest
import UpdraftCore
@testable import CUA

final class InputEventsTests: XCTestCase {
    func testCanonicalShortcutsReachSafetyGate() throws {
        let gate = SafetyGate()
        for input in ["Command + Q", "cmd+Backspace", "shift+command+delete", "Alt+CMD+Escape", "Enter"] {
            let canonical = try InputEvents.canonicalCombo(input)
            XCTAssertEqual(try InputEvents.canonicalCombo(canonical), canonical)
            let descriptor = ActionDescriptor(kind: "press_key", appBundleID: "com.apple.MobileSMS", text: canonical)
            guard case .confirm = gate.check(descriptor) else {
                XCTFail("Risky shortcut passed through: \(input)")
                continue
            }
        }
        XCTAssertEqual(try InputEvents.canonicalCombo("Command+A"), "cmd+a")
    }

    func testUnsupportedShortcutsFailClosed() {
        for input in ["", "cmd", "cmd++a", "unknown+q", "shift+unknown", "x+y"] {
            XCTAssertThrowsError(try InputEvents.canonicalCombo(input))
        }
    }

    func testSecureInputRejectsOnlyKeyboardActions() {
        for action in [CUAAction.typeText("x"), .pressKey("cmd+a")] {
            XCTAssertNoThrow(try InputEvents.checkKeyboardSafety(action, secure: false))
            XCTAssertThrowsError(try InputEvents.checkKeyboardSafety(action, secure: true)) { error in
                XCTAssertEqual(String(describing: error), "系统处于安全输入状态（如密码框），已拒绝键盘注入")
            }
        }
        XCTAssertNoThrow(try InputEvents.checkKeyboardSafety(.scroll(dx: 0, dy: 1), secure: true))
    }

    func testUnicodeChunksPreserveSurrogatePairs() throws {
        let text = String(repeating: "中", count: 19) + "🌊" + String(repeating: "🧑‍💻", count: 8)
        let chunks = try InputEvents.unicodeChunks(text)
        XCTAssertTrue(chunks.allSatisfy { (1...20).contains($0.count) })
        XCTAssertEqual(chunks.map { String(decoding: $0, as: UTF16.self) }.joined(), text)
        XCTAssertTrue(try InputEvents.unicodeChunks("").isEmpty)
    }

    func testUnicodeChunksKeepSpaceRunsTogether() throws {
        let prefix = String(repeating: "中", count: 19)
        let spaces = String(repeating: " ", count: 20)
        let chunks = try InputEvents.unicodeChunks(prefix + spaces + "🌊  ")
        XCTAssertEqual(chunks, [prefix, spaces, "🌊  "].map { Array($0.utf16) })
        XCTAssertThrowsError(try InputEvents.unicodeChunks(prefix + spaces + " ")) { error in
            XCTAssertTrue(String(describing: error).contains("连续空格超过 20"))
        }
    }

    func testDragReleasesButtonOnMoveFailure() {
        enum MoveError: Error { case failed }
        var events: [String] = []
        XCTAssertThrowsError(try InputEvents.drag(from: .zero, to: CGPoint(x: 24, y: 0), down: {
            events.append("down")
        }, move: { _ in
            events.append("move")
            throw MoveError.failed
        }, up: { events.append("up") })) { error in
            XCTAssertTrue(error is MoveError)
        }
        XCTAssertEqual(events, ["down", "move", "up"])
    }

    @MainActor
    func testDragReleasesButtonOnCancellation() async {
        var events: [String] = []
        let task = Task { @MainActor in
            try InputEvents.drag(from: .zero, to: CGPoint(x: 24, y: 0), down: {
                events.append("down")
            }, move: { _ in
                events.append("move")
                withUnsafeCurrentTask { $0?.cancel() }
            }, up: { events.append("up") })
        }
        do {
            try await task.value
            XCTFail("Drag ignored cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(events, ["down", "move", "up"])
    }
}
