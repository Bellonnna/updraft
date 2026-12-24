import XCTest
import CoreGraphics
import Synchronization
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

    func testOtherHarnessKeySpellingsNormalize() throws {
        let cases = [
            "⌘c": "cmd+c", "⌘⇧z": "cmd+shift+z", "⌘+c": "cmd+c", "super+c": "cmd+c", "meta+c": "cmd+c",
            "cmd-c": "cmd+c", "ctrl-shift-tab": "ctrl+shift+tab", "cmd--": "cmd+-", "cmd+-": "cmd+-", "-": "-",
            "Escape": "esc", "enter": "return", "BackSpace": "delete", "ArrowUp": "up", "Page_Down": "pagedown",
            "F5": "f5", "alt+f4": "option+f4", "Control+Alt+Delete": "ctrl+option+delete",
        ]
        for (input, expected) in cases {
            XCTAssertEqual(try InputEvents.canonicalCombo(input), expected, input)
        }
        for input in ["⌘", "⌘+", "cmd-", "cmd+-+a", "super", "f13"] {
            XCTAssertThrowsError(try InputEvents.canonicalCombo(input), input)
        }
        // Aliases must not let a risky shortcut slip past the safety gate.
        let canonical = try InputEvents.canonicalCombo("⌘q")
        guard case .confirm = SafetyGate().check(ActionDescriptor(kind: "press_key", appBundleID: "com.apple.MobileSMS",
                                                                  text: canonical)) else { return XCTFail("⌘q passed") }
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

    private func pointer(hit: @escaping (CGPoint) throws -> Void = { _ in },
                         checkActive: @escaping () throws -> Void = {},
                         warp: @escaping (CGPoint) throws -> Void = { _ in },
                         secure: Bool = false,
                         announce: @escaping (Date, Date) -> Void = { _, _ in },
                         sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in },
                         location: CGPoint? = nil,
                         post: @escaping (CGEvent) -> Void) -> InputEvents.Pointer {
        .init(hit: hit, checkActive: checkActive, warp: warp, hid: post, secure: { secure },
              escape: post, announce: announce, sleep: sleep, location: { location })
    }

    func testLeaseRecognitionDoesNotCoverInterveningUserInput() {
        var history = CUAPointerInput.History()
        let now = Date()
        let next = CGPoint(x: 50, y: 30)
        history.record(.mouseMoved, at: now, point: .zero)
        history.record(.leftMouseDragged, at: now.addingTimeInterval(0.012), point: next)
        XCTAssertTrue(history.owns(.mouseMoved, at: now, location: next))
        XCTAssertTrue(history.owns(.leftMouseDragged, at: now.addingTimeInterval(0.013), location: next))
        XCTAssertFalse(history.owns(.keyDown, at: now, location: nil))
        // WindowServer may stamp our event a little late; a later event is the user's.
        XCTAssertTrue(history.owns(.mouseMoved, at: now.addingTimeInterval(0.03), location: next))
        XCTAssertFalse(history.owns(.mouseMoved, at: now.addingTimeInterval(0.06), location: next))
        XCTAssertFalse(history.owns(.mouseMoved, at: now.addingTimeInterval(-0.01), location: next))
        XCTAssertFalse(history.owns(.mouseMoved, at: now, location: .zero))
    }

    func testHoverWarpsThenPostsRealMoveAndDwellsWithoutClicking() async throws {
        let target = CGPoint(x: -110, y: 42)
        let waits = Mutex<[Duration]>([])
        var actions: [String] = []
        let input = pointer(hit: { XCTAssertEqual($0, target); actions.append("hit") },
                            checkActive: { actions.append("active") },
                            warp: { XCTAssertEqual($0, target); actions.append("warp") },
                            announce: { XCTAssertLessThanOrEqual($0, $1); actions.append("announce") },
                            sleep: { duration in waits.withLock { $0.append(duration) } }) {
            XCTAssertEqual($0.type, .mouseMoved)
            XCTAssertEqual($0.location, target)
            actions.append("move")
        }
        try await input.hover(target, dwellMs: 75)
        // Announced before posting too, so a sampler in another process never counts the move as the user's.
        XCTAssertEqual(actions, ["hit", "active", "announce", "warp", "move", "announce", "active", "active"])
        XCTAssertEqual(waits.withLock { $0 }, [.milliseconds(50), .milliseconds(25)])
    }

    func testPointerRejectsWrongTargetBeforeAnyWarpOrHID() async {
        let target = CGPoint(x: 40, y: 3)
        let input = pointer(hit: { if $0 == target { throw CUAError.stale } },
                            warp: { _ in XCTFail("Unexpected warp") }) { _ in XCTFail("Unexpected HID") }
        do {
            try await input.hover(target, dwellMs: 10)
            XCTFail("Hover ignored hit test")
        } catch { XCTAssertTrue(error is CUAError) }
        do {
            try await input.drag(from: .zero, to: target)
            XCTFail("Drag ignored hit test")
        } catch { XCTAssertTrue(error is CUAError) }
    }

    func testHoverRechecksLeaseWhileDwelling() async {
        let available = Mutex(true)
        var posted = 0
        let input = pointer(sleep: { _ in available.withLock { $0 = false } }) { _ in posted += 1 }
        do {
            try await InputEvents.$dragLeaseValid.withValue({ available.withLock { $0 } }) {
                try await input.hover(.zero, dwellMs: 400)
            }
            XCTFail("Hover ignored lease loss")
        } catch { XCTAssertTrue(String(describing: error).contains("输入租约已失效")) }
        XCTAssertEqual(posted, 1)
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

    func testDragNeverReleasesAtSourceWithoutHavingMoved() async {
        enum MoveError: Error { case failed }
        var events: [CGEvent] = []
        do {
            let input = pointer(checkActive: {
                if !events.isEmpty { throw MoveError.failed }
            }) { events.append($0) }
            try await input.drag(from: .zero, to: CGPoint(x: 20, y: 0))
            XCTFail("Drag ignored move failure")
        } catch {
            XCTAssertTrue(error is MoveError)
        }
        // The first segment follows down with no suspension and crosses the drag threshold (6 pt),
        // so an abort is never read as a click: Esc, then back to the start.
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseDragged, .keyDown, .keyUp,
                                            .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(events.filter { $0.type != .keyDown && $0.type != .keyUp }.map(\.location).map(\.x), [0, 6, 0, 0])
    }

    func testWarpFailureBelowDragThresholdStillReleasesWithoutEscape() async {
        var warps: [CGPoint] = []
        var events: [CGEvent] = []
        let input = pointer(warp: { point in
            warps.append(point)
            // Both the second segment and the rollback warp fail.
            if warps.count >= 3 { throw CUAError.failure("warp") }
        }) { events.append($0) }
        do {
            try await input.drag(from: .zero, to: CGPoint(x: 2, y: 0))
            XCTFail("Drag ignored warp failure")
        } catch { XCTAssertEqual(String(describing: error), "warp") }
        XCTAssertEqual(warps.map(\.x), [0, 2, 2, 0])
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(events.map(\.location).map(\.x), [0, 2, 0, 0])
    }

    func testDragRevokedBeforeDownPostsNothing() async {
        do {
            try await InputEvents.$dragLeaseValid.withValue({ false }) {
                let input = pointer(warp: { _ in XCTFail("Unexpected warp") }) { _ in XCTFail("Unexpected HID") }
                try await input.drag(from: .zero, to: CGPoint(x: 24, y: 0))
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
            let input = pointer { event in
                events.append(event)
                if event.type == .leftMouseDragged, event.location == to {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
            let task = Task { @MainActor in try await input.drag(from: .zero, to: to) }
            try await task.value
            XCTAssertTrue(task.isCancelled)
            // Short drags reach the destination on the first segment; cancelling there finishes there.
            let moves = Array(repeating: CGEventType.leftMouseDragged, count: distance < 6 ? 1 : 10)
            XCTAssertEqual(events.map(\.type), [.leftMouseDown] + moves + [.leftMouseUp])
            XCTAssertEqual(events.suffix(2).map(\.location), [to, to])
        }
    }

    @MainActor
    func testDragCancellationBetweenMovesRollsBack() async {
        var events: [CGEvent] = []
        var announcements = 0
        let input = pointer(announce: { _, _ in announcements += 1 }) { event in
            events.append(event)
            if events.count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let task = Task { @MainActor in try await input.drag(from: .zero, to: CGPoint(x: 30, y: 0)) }
        do {
            try await task.value
            XCTFail("Drag ignored cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        assertRollback(events, moves: 1)
        XCTAssertEqual(announcements, 2) // provisional before down, exact afterwards
    }

    func testUserTakeoverMidDragReleasesUnderTheirPointerWithoutWarpingBack() async {
        actor Lease {
            var checks = 0
            func valid() -> Bool {
                checks += 1
                return checks <= 2 // before down, then one more segment
            }
        }
        let lease = Lease()
        let userPointer = CGPoint(x: 400, y: 300)
        var events: [CGEvent] = []
        var warps: [CGPoint] = []
        do {
            try await InputEvents.$dragLeaseValid.withValue({ await lease.valid() }) {
                let input = pointer(warp: { warps.append($0) }, location: userPointer) { events.append($0) }
                try await input.drag(from: .zero, to: CGPoint(x: 80, y: 0))
            }
            XCTFail("Drag ignored lease revocation")
        } catch {
            XCTAssertTrue(String(describing: error).contains("输入租约已失效"))
        }
        XCTAssertNil(InputEvents.dragLeaseValid)
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseDragged, .leftMouseDragged,
                                            .keyDown, .keyUp, .leftMouseUp])
        XCTAssertEqual(events.last?.location, userPointer)
        XCTAssertEqual(warps.map(\.x), [0, 8, 16], "no warp back to the start under the user's hand")
    }

    @MainActor
    func testCancelWhileUserMovedThePointerDoesNotDragBack() async {
        var events: [CGEvent] = []
        var warps: [CGPoint] = []
        let input = pointer(warp: { warps.append($0) }, location: CGPoint(x: 500, y: 500)) { event in
            events.append(event)
            if events.count == 2 { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let task = Task { @MainActor in try await input.drag(from: .zero, to: CGPoint(x: 80, y: 0)) }
        _ = try? await task.value
        XCTAssertEqual(warps.map(\.x), [0, 8], "no warp back under the user's hand")
        XCTAssertEqual(events.last?.type, .leftMouseUp)
        XCTAssertEqual(events.last?.location, CGPoint(x: 500, y: 500))
    }

    func testFocusLossMidDragIsTreatedAsTakeover() async {
        var events: [CGEvent] = []
        var warps: [CGPoint] = []
        do {
            let input = pointer(checkActive: {
                if events.count == 2 { try InputEvents.checkPointerSafety(frontmost: false) }
            }, warp: { warps.append($0) }) { events.append($0) }
            try await input.drag(from: .zero, to: CGPoint(x: 80, y: 0))
            XCTFail("Drag ignored focus loss")
        } catch {}
        XCTAssertEqual(warps.map(\.x), [0, 8])
        XCTAssertEqual(events.last?.type, .leftMouseUp)
        XCTAssertEqual(events.last?.location, CGPoint(x: 8, y: 0))
    }

    func testCompletedDragReleasesOnlyAtDestination() async throws {
        let from = CGPoint(x: 5, y: 6), to = CGPoint(x: 105, y: 6)
        var events: [CGEvent] = []
        var hits: [CGPoint] = [], warps: [CGPoint] = []
        let waits = Mutex<[Duration]>([])
        let input = pointer(hit: { hits.append($0) }, warp: { warps.append($0) },
                            sleep: { duration in waits.withLock { $0.append(duration) } }) { events.append($0) }
        try await input.drag(from: from, to: to)
        let moves = Array(repeating: CGEventType.leftMouseDragged, count: 10)
        XCTAssertEqual(events.map(\.type), [.leftMouseDown] + moves + [.leftMouseUp])
        XCTAssertEqual(events.map(\.location), warps + [to])
        XCTAssertEqual(hits, [from, to])
        XCTAssertEqual(warps, (0...10).map { CGPoint(x: 5 + 10 * $0, y: 6) })
        XCTAssertEqual(waits.withLock { $0 }, Array(repeating: .milliseconds(12), count: 9))
    }

    func testDragRollbackDuringSecureInputReturnsWithoutKeyboardInjection() async {
        let from = CGPoint(x: 5, y: 6)
        var events: [CGEvent] = []
        do {
            let input = pointer(checkActive: {
                if events.count == 2 { throw CUAError.stale }
            }, secure: true) { events.append($0) }
            try await input.drag(from: from, to: CGPoint(x: 85, y: 6))
            XCTFail("Drag ignored focus loss")
        } catch {
            guard case CUAError.stale = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(events.map(\.type), [.leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
        XCTAssertEqual(events.map(\.location), [from, CGPoint(x: 13, y: 6), from, from])
    }
}
