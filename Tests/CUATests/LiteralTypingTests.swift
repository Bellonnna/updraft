import AppKit
import ApplicationServices
import XCTest
@testable import CUA

@MainActor
final class LiteralTypingTests: XCTestCase {
    private let area = UIElementInfo(index: 0, role: "AXTextArea", enabled: true, focused: true)
    private let payload = #"teh  "hello" 'world'  don't "#
    private let empty = LiteralTyping.State(count: 0, selection: nil)

    func testTabRechecksSecureRoleEvenWhenGlobalSecureInputIsOff() throws {
        var timeout = AXError.cannotComplete
        let unreadable = try XCTUnwrap(AXValueCreate(.axError, &timeout))
        let cases: [[AnyObject]?] = [
            ["AXSecureTextField" as NSString, NSNull()],
            ["AXTextField" as NSString, "AXSecureTextField" as NSString],
            ["AXTextField" as NSString, unreadable], [NSNull(), NSNull()], nil
        ]
        for fields in cases {
            var events = 0
            XCTAssertThrowsError(try InputEvents.postKeyboard(.typeText("first\tsecond"), pid: 42,
                windowReady: { check in
                    if check == .ownedWindow { try LiveAXBackend.checkNavigatedFocus(fields) }
                    return true
                }, secure: { false }, post: { _, _ in events += 1 })) { error in
                XCTAssertTrue(String(describing: error).contains("文本可能已部分写入"))
            }
            XCTAssertEqual(events, 4)
        }
        var absent = AXError.noValue
        let noSubrole = try XCTUnwrap(AXValueCreate(.axError, &absent))
        XCTAssertNoThrow(try LiveAXBackend.checkNavigatedFocus(["AXTextField" as NSString, noSubrole]))
    }

    func testLiteralReplacementAndKeyboardFallback() throws {
        for action in [CUAAction.typeText(payload), .typeTextAt(.selector(.init(role: "AXTextArea")), payload)] {
            var received: [String] = []
            let inserted = try LiteralTyping.insertIfSupported(action, in: area, secure: { false },
                writable: { (.success, true) }, windowReady: { true },
                read: { .init(count: received.joined().utf16.count, selection: nil) },
                insert: { received.append($0); return .success })
            XCTAssertNotNil(inserted)
            XCTAssertEqual(received, [payload])
            for target in [area, nil] {
                let usedAX = try LiteralTyping.insertIfSupported(action, in: target, secure: { false },
                    writable: { (.success, false) }, windowReady: { true }, read: { self.empty },
                    insert: { _ in XCTFail("Not writable"); return .failure })
                XCTAssertNil(usedAX)
            }
        }
    }

    func testUnsupportedAndFailedProbesAllowKeyboardFallback() throws {
        for status in [AXError.cannotComplete, .failure, .invalidUIElement, .attributeUnsupported] {
            XCTAssertNil(try LiteralTyping.insertIfSupported(.typeText(payload), in: area,
                secure: { false }, writable: { (status, true) }, windowReady: { true },
                read: { self.empty }, insert: { _ in XCTFail("Probe failed"); return .failure }))
        }
    }

    func testControlCharactersSkipAXBeforeProbe() throws {
        for value in ["query\n", "\r", "a\r\nb", "x\ty"] {
            XCTAssertNil(try LiteralTyping.insertIfSupported(.typeText(value), in: area,
                secure: { false }, writable: { XCTFail("Unexpected probe"); return (.success, true) },
                windowReady: { true }, read: { self.empty }, insert: { _ in XCTFail(); return .failure }))
        }
    }

    func testSecureAndChangedFocusPreventInsertion() {
        for lateSecure in [true, false] {
            var secure = false
            XCTAssertThrowsError(try LiteralTyping.insertIfSupported(.typeText(payload), in: area,
                secure: { secure }, writable: { (.success, true) },
                windowReady: { secure = lateSecure; return lateSecure },
                read: { self.empty }, insert: { _ in XCTFail("Focus or secure input changed"); return .failure }))
        }
        let password = UIElementInfo(index: 0, role: "AXTextField", subrole: "AXSecureTextField")
        XCTAssertThrowsError(try LiteralTyping.insertIfSupported(.typeText(payload), in: password,
            secure: { false }, writable: { (.success, true) }, windowReady: { true }, read: { self.empty },
            insert: { _ in XCTFail("Secure"); return .failure }))
    }

    func testFailedInsertionPreservesAXCodeAndWarnsEvenForExplicitRef() {
        let target = ElementTarget.ref(.init(index: 0, stateVersion: 1))
        for action in [CUAAction.typeText(payload), .typeTextAt(target, payload)] {
            for status in [AXError.cannotComplete, .invalidUIElement, .failure] {
                var attempts = 0
                XCTAssertThrowsError(try LiteralTyping.insertIfSupported(action, in: area,
                    secure: { false }, writable: { (.success, true) }, windowReady: { true },
                    read: { self.empty }, insert: { _ in attempts += 1; return status })) { error in
                    let reason = String(describing: error)
                    XCTAssertTrue(reason.contains("AXError \(status.rawValue)"))
                    XCTAssertTrue(reason.contains("文本可能已写入，请先读取状态确认再决定是否重试"))
                    XCTAssertFalse(reason.contains(self.payload))
                }
                XCTAssertEqual(attempts, 1)
            }
        }
    }

    func testSilentNoOpAndLostReadbackAreUnconfirmed() async throws {
        for count in [0, nil] {
            var attempts = 0
            let before = try XCTUnwrap(LiteralTyping.insertIfSupported(.typeText(payload), in: area,
                secure: { false }, writable: { (.success, true) }, windowReady: { true },
                read: { self.empty }, insert: { _ in attempts += 1; return .success }))
            do {
                _ = try await LiteralTyping.verify(before, read: { .init(count: count, selection: nil) })
                XCTFail("Missing readback")
            } catch {
                XCTAssertTrue(String(describing: error).contains("未确认写入"))
            }
            XCTAssertEqual(attempts, 1)
        }
    }

    func testEqualLengthReplacementCanBeConfirmedBySelection() async throws {
        var selection = NSRange(location: 1, length: 2)
        let before = try XCTUnwrap(LiteralTyping.insertIfSupported(.typeText("ab"), in: area,
            secure: { false }, writable: { (.success, true) }, windowReady: { true },
            read: { .init(count: 4, selection: selection) }, insert: { _ in
                selection = NSRange(location: 3, length: 0)
                return .success
            }))
        let result = try await LiteralTyping.verify(before, read: { .init(count: 4, selection: selection) })
        XCTAssertEqual(result, .confirmed)
    }

    func testDelayedReadbackAndUnobservableBaseline() async throws {
        var reads = 0
        let result = try await LiteralTyping.verify(empty, read: {
            reads += 1
            return .init(count: reads < 3 ? 0 : 2, selection: nil)
        })
        XCTAssertEqual(result, .confirmed)
        XCTAssertEqual(reads, 3)
        let unavailable = try await LiteralTyping.verify(.init(count: nil, selection: nil), read: {
            XCTFail("Nothing to compare")
            return self.empty
        })
        XCTAssertEqual(unavailable, .unverifiable)
        XCTAssertTrue(unavailable.note?.contains("无法核实") == true)
    }

    func testTypingStateUsesRangeAndCountBeforeFetchingValue() throws {
        var range = CFRange(location: 7, length: 3)
        let axRange = try XCTUnwrap(AXValueCreate(.cfRange, &range))
        let state = LiveAXBackend.typingState { keys in
            XCTAssertEqual(keys, [kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute])
            return [NSNumber(value: 10), axRange]
        }
        XCTAssertEqual(state.count, 10)
        XCTAssertEqual(state.selection, NSRange(location: 7, length: 3))
        let fallback = LiveAXBackend.typingState { keys in
            if keys == [kAXValueAttribute] { return ["🌊" as NSString] }
            return [NSNull(), NSNull()]
        }
        XCTAssertEqual(fallback.count, 2)
        XCTAssertNil(fallback.selection)
        let unavailable = LiveAXBackend.typingState { _ in throw CUAError.stale }
        XCTAssertNil(unavailable.count)
        XCTAssertNil(unavailable.selection)
    }

    func testRemoteFocusAvoidsInspectionAndRequiresSameHandle() throws {
        let remote = try LiveAXBackend.unlistedFocus(owner: 43, target: 42) {
            XCTFail("Foreign node must not be inspected")
            return self.area
        }
        XCTAssertNil(remote)
        XCTAssertEqual(try LiveAXBackend.unlistedFocus(owner: 42, target: 42) { self.area }, area)
        XCTAssertThrowsError(try LiveAXBackend.unlistedFocus(owner: 0, target: 42) { self.area })
        // Creating handles does not contact either application.
        let node = AXUIElementCreateApplication(43)
        XCTAssertTrue(LiveAXBackend.sameFocus(node, AXUIElementCreateApplication(43)))
        XCTAssertFalse(LiveAXBackend.sameFocus(node, AXUIElementCreateApplication(44)))
        XCTAssertFalse(LiveAXBackend.sameFocus(node, nil))
        XCTAssertTrue(LiveAXBackend.sameFocus(nil, nil))
    }

    // UPDRAFT_R27_TEXTEDIT=1 tools/build.sh test --filter testBackgroundTextEditSubstitution
    func testBackgroundTextEditSubstitution() async throws {
        guard ProcessInfo.processInfo.environment["UPDRAFT_R27_TEXTEDIT"] == "1" else {
            throw XCTSkip("Set UPDRAFT_R27_TEXTEDIT=1 to run the background TextEdit check")
        }
        guard AXIsProcessTrusted(), CGMainDisplayID() != 0 else {
            throw XCTSkip("TextEdit verification requires a desktop session and Accessibility access")
        }
        let bundle = "com.apple.TextEdit"
        let front = try XCTUnwrap(NSWorkspace.shared.frontmostApplication?.processIdentifier)
        let existing = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundle).map(\.processIdentifier))
        let nonce = UUID().uuidString
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Updraft-\(nonce).txt")
        let initial = "\(nonce) [replace] end"
        try Data(initial.utf8).write(to: file, options: .withoutOverwriting)
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        launcher.arguments = ["-g", "-n", "-b", bundle, file.path]
        try launcher.run()
        launcher.waitUntilExit()
        XCTAssertEqual(launcher.terminationStatus, 0)

        // Never use an existing TextEdit instance, even when LaunchServices
        // coalesces launches. Require the nonce in both the title and contents.
        let engine = CUAEngine(progressSource: { _, _ in nil }) { descriptor in
            guard descriptor.appBundleID == "com.apple.TextEdit" else { return false }
            return await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier == front }
        }
        let deadline = ContinuousClock.now + .seconds(8)
        let selector = UISelector(role: "AXTextArea", valueContains: nonce, focused: true)
        let pid: pid_t
        while true {
            guard ContinuousClock.now < deadline else { throw CUAError.failure("未找到独立后台测试文档") }
            let apps = engine.listApps().filter { $0.bundleID == bundle && !existing.contains($0.pid) }
            if let app = apps.first, apps.count == 1, app.isActive == false,
               let state = try? await engine.state(of: .pid(app.pid)),
               state.windowTitle?.contains(nonce) == true,
               state.elements.contains(where: { selector.matches($0) && $0.value == initial }) {
                pid = app.pid
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let target = ElementTarget.selector(selector)
        let report = await engine.act([
            .init(.selectText(target, "[replace]")),
            .init(.typeTextAt(target, payload))
        ], in: .pid(pid))
        XCTAssertEqual(report.completed, 2, report.reason ?? "")
        // Give deferred spelling corrections time to run.
        try await Task.sleep(for: .milliseconds(750))
        let result = try await engine.state(of: .pid(pid))
        await engine.close()
        XCTAssertEqual(NSWorkspace.shared.frontmostApplication?.processIdentifier, front)
        XCTAssertEqual(result.elements.first(where: selector.matches)?.value, "\(nonce) \(payload) end")
        // Don't issue save/close keystrokes or terminate an app which may now
        // contain another document. Leave only this temporary file for inspection.
        print("TextEdit scratch document: \(file.path)")
    }
}
