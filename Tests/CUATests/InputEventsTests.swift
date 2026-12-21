import XCTest
import CoreGraphics
import UpdraftCore
@testable import CUA

final class InputEventsTests: XCTestCase {
    func testNavigationAllowsFocusAndWindowChangesWithinPID() throws {
        for control in ["\t", "\n"] {
            var focused = "name"
            var destinations: [String] = []
            let action = CUAAction.typeTextAt(.ref(.init(index: 0, stateVersion: 1)), "name" + control + "email")
            try InputEvents.postKeyboard(action, pid: 42, windowReady: { check in
                if check == .ownedWindow { return true }
                return focused == "name"
            }, secure: { false }, post: { event, pid in
                XCTAssertEqual(pid, 42)
                guard event.type == .keyDown else { return }
                if event.getIntegerValueField(.keyboardEventKeycode) == 0 { destinations.append(focused) }
                else { focused = "email" }
            })
            XCTAssertEqual(destinations, ["name", "email"])
        }
    }

    func testAfterTabMissingWindowOrSecureInputStopsWithPartialWarning() {
        for secure in [false, true] {
            var sent = 0
            XCTAssertThrowsError(try InputEvents.postKeyboard(.typeText("name\temail"), pid: 42,
                windowReady: { check in
                    if sent < 4 { return true }
                    XCTAssertEqual(check, .ownedWindow)
                    return secure
                }, secure: { secure && sent >= 4 }, post: { _, _ in sent += 1 })) { error in
                let reason = String(describing: error)
                XCTAssertTrue(reason.contains("文本可能已部分写入"))
                XCTAssertTrue(reason.contains(secure ? "安全输入" : "窗口"))
            }
            XCTAssertEqual(sent, 4)
        }
    }

    func testTypedControlsUseRealPIDKeysAndPreserveTextOrder() throws {
        let text = "查🌊\n\t行\r\nx\r"
        for action in [CUAAction.typeText(text), .typeTextAt(.ref(.init(index: 0, stateVersion: 1)), text)] {
            var codes: [Int64] = [], chunks: [String] = []
            var checks = 0
            try InputEvents.postKeyboard(action, pid: 42, windowReady: { _ in checks += 1; return true },
                secure: { false }, post: { event, pid in
                    XCTAssertEqual(pid, 42)
                    XCTAssertEqual(event.type, codes.count.isMultiple(of: 2) ? .keyDown : .keyUp)
                    let code = event.getIntegerValueField(.keyboardEventKeycode)
                    codes.append(code)
                    if code == 0, event.type == .keyDown {
                        var bytes = [UInt16](repeating: 0, count: 20), length = 0
                        event.keyboardGetUnicodeString(maxStringLength: 20, actualStringLength: &length, unicodeString: &bytes)
                        chunks.append(String(decoding: bytes.prefix(length), as: UTF16.self))
                    }
                })
            XCTAssertEqual(checks, 7)
            XCTAssertEqual(codes, [0, 0, 36, 36, 48, 48, 0, 0, 36, 36, 0, 0, 36, 36])
            XCTAssertEqual(chunks, ["查🌊", "行", "x"])
        }
    }

    func testInvalidTextAfterReturnRejectsEntireAction() {
        let text = "query\n" + String(repeating: " ", count: 21)
        XCTAssertThrowsError(try InputEvents.postKeyboard(.typeText(text), pid: 42, windowReady: { _ in true },
            secure: { false }, post: { _, _ in XCTFail("Partial input") }))
    }

    func testPIDKeyboardDoesNotRequireFrontmostAndPairsKeys() throws {
        var sent: [pid_t] = [], types: [CGEventType] = []
        var checked = 0
        for action in [CUAAction.typeText(String(repeating: "字", count: 21)), .pressKey("cmd+s")] {
            try InputEvents.postKeyboard(action, pid: 42, windowReady: { _ in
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
            XCTAssertThrowsError(try InputEvents.postKeyboard(action, pid: 42, windowReady: { _ in false },
                secure: { false }, post: { _, _ in XCTFail("Unexpected key event") })) {
                XCTAssertEqual(String(describing: $0), "目标应用没有可接收键盘的窗口")
            }
            var secure = false
            XCTAssertThrowsError(try InputEvents.postKeyboard(action, pid: 42, windowReady: { _ in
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
            pid: 42, windowReady: { _ in sent == 0 }, secure: { false }, post: { _, _ in sent += 1 }))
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

    private func assertRollback(_ events: [CGEvent], moves: Int) {
        let expected: [CGEventType] = [.leftMouseDown] + Array(repeating: .leftMouseDragged, count: moves)
            + [.keyDown, .keyUp, .leftMouseDragged, .leftMouseUp]
        XCTAssertEqual(events.map(\.type), expected)
        for key in events.dropFirst(moves + 1).prefix(2) {
            XCTAssertEqual(key.getIntegerValueField(.keyboardEventKeycode), 53)
            XCTAssertTrue(key.flags.isEmpty)
        }
        XCTAssertEqual(events.suffix(2).map(\.location), [.zero, .zero])
    }

    func testDragAbortBeforeFirstMoveOnlyReleasesButton() async {
        enum MoveError: Error { case failed }
        var events: [CGEvent] = []
        do {
            try await InputEvents.drag(from: .zero, to: CGPoint(x: 24, y: 0), pid: 42, checkActive: {
                if !events.isEmpty { throw MoveError.failed }
            }, secure: { false }, post: { event, _ in events.append(event) })
            XCTFail("Drag ignored move failure")
        } catch {
            XCTAssertTrue(error is MoveError)
        }
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseUp])
        XCTAssertEqual(events.map(\.location), [.zero, .zero])
    }

    func testDragRevokedBeforeDownPostsNothing() async {
        do {
            try await InputEvents.$dragLeaseValid.withValue({ false }) {
                try await InputEvents.drag(from: .zero, to: CGPoint(x: 24, y: 0), pid: 42,
                                           checkActive: {}, secure: { false },
                                           post: { _, _ in XCTFail("Lease revoked before down") })
            }
            XCTFail("Drag ignored lease revocation")
        } catch {
            XCTAssertTrue(String(describing: error).contains("输入租约已失效"))
        }
    }

    @MainActor
    func testDragCancellationOnFinalMoveReleasesAtDestination() async throws {
        for distance: CGFloat in [2, 3, 24] {
            let to = CGPoint(x: distance, y: 0)
            var events: [CGEvent] = []
            let task = Task { @MainActor in
                try await InputEvents.drag(from: .zero, to: to, pid: 42,
                                           checkActive: {}, secure: { false }, post: { event, _ in
                    events.append(event)
                    if event.type == .leftMouseDragged, event.location == to {
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                })
            }
            try await task.value
            XCTAssertTrue(task.isCancelled)
            let moves = Array(repeating: CGEventType.leftMouseDragged, count: distance == 24 ? 3 : 1)
            XCTAssertEqual(events.map(\.type), [.leftMouseDown] + moves + [.leftMouseUp])
            XCTAssertEqual(events.suffix(2).map(\.location), [to, to])
        }
    }

    @MainActor
    func testDragCancellationBetweenMovesRollsBack() async {
        var events: [CGEvent] = []
        let task = Task { @MainActor in
            try await InputEvents.drag(from: .zero, to: CGPoint(x: 24, y: 0), pid: 42,
                                       checkActive: {}, secure: { false }, post: { event, _ in
                events.append(event)
                if events.count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
            })
        }
        do {
            try await task.value
            XCTFail("Drag ignored cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        assertRollback(events, moves: 1)
    }

    func testDragReleasesButtonWhenLeaseRevokedBetweenMoves() async {
        actor Lease {
            var checks = 0
            func valid() -> Bool {
                checks += 1
                return checks <= 2 // down, then one move
            }
        }
        let lease = Lease()
        var events: [CGEvent] = []
        do {
            try await InputEvents.$dragLeaseValid.withValue({ await lease.valid() }) {
                try await InputEvents.drag(from: .zero, to: CGPoint(x: 24, y: 0), pid: 42,
                                           checkActive: {}, secure: { false }, post: { event, pid in
                    XCTAssertEqual(pid, 42)
                    events.append(event)
                })
            }
            XCTFail("Drag ignored lease revocation")
        } catch {
            XCTAssertTrue(String(describing: error).contains("输入租约已失效"))
        }
        XCTAssertNil(InputEvents.dragLeaseValid)
        assertRollback(events, moves: 1)
        XCTAssertEqual(events.dropFirst().first?.location, CGPoint(x: 8, y: 0))
    }

    func testCompletedDragReleasesOnlyAtDestination() async throws {
        let from = CGPoint(x: 5, y: 6), to = CGPoint(x: 21, y: 6)
        var events: [CGEvent] = []
        try await InputEvents.drag(from: from, to: to, pid: 42, checkActive: {}, secure: { false },
                                   post: { event, _ in events.append(event) })
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(events.map(\.location), [from, CGPoint(x: 13, y: 6), to, to])
    }

    func testDragRollbackDuringSecureInputReturnsWithoutKeyboardInjection() async {
        let from = CGPoint(x: 5, y: 6)
        var events: [CGEvent] = []
        do {
            try await InputEvents.drag(from: from, to: CGPoint(x: 21, y: 6), pid: 42, checkActive: {
                if events.count == 2 { throw CUAError.stale }
            }, secure: { true }, post: { event, _ in events.append(event) })
            XCTFail("Drag ignored focus loss")
        } catch {
            guard case CUAError.stale = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(events.map(\.location), [from, CGPoint(x: 13, y: 6), from, from])
    }
}
