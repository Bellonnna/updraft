import XCTest
import CoreGraphics
import UpdraftCore
@testable import CUA

final class InputEventsTests: XCTestCase {
    func testPIDKeyboardDoesNotRequireFrontmostAndPairsKeys() throws {
        var sent: [pid_t] = [], types: [CGEventType] = []
        var checked = 0
        for action in [CUAAction.typeText(String(repeating: "字", count: 21)), .pressKey("cmd+s")] {
            try InputEvents.postKeyboard(action, pid: 42, windowReady: {
                checked += 1
                return true
            }, secure: { false }, post: { event, pid in
                sent.append(pid)
                types.append(event.type)
            })
        }
        XCTAssertEqual(checked, 3)
        XCTAssertEqual(sent, Array(repeating: 42, count: 6))
        XCTAssertEqual(types, [.keyDown, .keyUp, .keyDown, .keyUp, .keyDown, .keyUp])
    }

    func testKeyboardRejectsMissingWindowOrLateSecureInput() {
        for action in [CUAAction.typeText("x"), .pressKey("cmd+s")] {
            XCTAssertThrowsError(try InputEvents.postKeyboard(action, pid: 42, windowReady: { false },
                secure: { false }, post: { _, _ in XCTFail("Unexpected key event") })) {
                XCTAssertEqual(String(describing: $0), "目标应用没有可接收键盘的窗口")
            }
            var secure = false
            XCTAssertThrowsError(try InputEvents.postKeyboard(action, pid: 42, windowReady: {
                secure = true
                return true
            }, secure: { secure }, post: { _, _ in XCTFail("Unexpected key event") })) {
                XCTAssertTrue(String(describing: $0).contains("安全输入"))
            }
        }
    }

    func testWindowClosingMidTextStopsBeforeNextChunk() {
        var sent = 0
        XCTAssertThrowsError(try InputEvents.postKeyboard(.typeText(String(repeating: "A", count: 21)),
            pid: 42, windowReady: { sent == 0 }, secure: { false }, post: { _, _ in sent += 1 }))
        XCTAssertEqual(sent, 2)
    }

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

    func testDragReleasesButtonOnMoveFailure() async {
        enum MoveError: Error { case failed }
        var events: [String] = []
        do {
            try await InputEvents.drag(from: .zero, to: CGPoint(x: 24, y: 0), down: {
                events.append("down")
            }, move: { _ in
                events.append("move")
                throw MoveError.failed
            }, up: { events.append("up") })
            XCTFail("Drag ignored move failure")
        } catch {
            XCTAssertTrue(error is MoveError)
        }
        XCTAssertEqual(events, ["down", "move", "up"])
    }

    @MainActor
    func testDragReleasesButtonOnCancellation() async {
        var events: [String] = []
        let task = Task { @MainActor in
            try await InputEvents.drag(from: .zero, to: CGPoint(x: 24, y: 0), down: {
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

    func testDragReleasesButtonWhenLeaseRevokedBetweenMoves() async {
        actor Lease {
            var checks = 0
            func valid() -> Bool {
                checks += 1
                return checks == 1
            }
        }
        let lease = Lease()
        var events: [String] = []
        do {
            try await InputEvents.$dragLeaseValid.withValue({ await lease.valid() }) {
                try await InputEvents.drag(from: .zero, to: CGPoint(x: 24, y: 0), down: {
                    events.append("down")
                }, move: { _ in events.append("move") }, up: { events.append("up") })
            }
            XCTFail("Drag ignored lease revocation")
        } catch {
            XCTAssertTrue(String(describing: error).contains("输入租约已失效"))
        }
        XCTAssertNil(InputEvents.dragLeaseValid)
        XCTAssertEqual(events, ["down", "move", "up"])
    }
}
