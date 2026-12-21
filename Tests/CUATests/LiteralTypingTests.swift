import AppKit
import ApplicationServices
import XCTest
@testable import CUA

@MainActor
final class LiteralTypingTests: XCTestCase {
    private let area = UIElementInfo(index: 0, role: "AXTextArea", enabled: true, focused: true)
    private let payload = #"teh  "hello" 'world'  don't "#
    private let empty = LiteralTyping.State(count: 0, selection: nil)

    func testLiteralReplacementAndKeyboardFallback() throws {
        for action in [CUAAction.typeText(payload), .typeTextAt(.selector(.init(role: "AXTextArea")), payload)] {
            var received: [String] = []
            let inserted = try LiteralTyping.insertIfSupported(action, in: area, secure: { false },
                writable: { (.success, true) }, windowReady: { true },
                read: { .init(count: received.joined().utf16.count, selection: nil) },
                insert: { received.append($0); return .success })
            XCTAssertTrue(inserted)
            XCTAssertEqual(received, [payload])
            for target in [area, nil] {
                let usedAX = try LiteralTyping.insertIfSupported(action, in: target, secure: { false },
                    writable: { (.success, false) }, windowReady: { true }, read: { self.empty },
                    insert: { _ in XCTFail("Not writable"); return .failure })
                XCTAssertFalse(usedAX)
            }
        }
    }

    func testUnsupportedAndFailedProbesAllowKeyboardFallback() throws {
        for status in [AXError.cannotComplete, .failure, .invalidUIElement, .attributeUnsupported] {
            XCTAssertFalse(try LiteralTyping.insertIfSupported(.typeText(payload), in: area,
                secure: { false }, writable: { (status, true) }, windowReady: { true },
                read: { self.empty }, insert: { _ in XCTFail("Probe failed"); return .failure }))
        }
    }

    func testControlCharactersSkipAXBeforeProbe() throws {
        for value in ["query\n", "\r", "a\r\nb", "x\ty"] {
            XCTAssertFalse(try LiteralTyping.insertIfSupported(.typeText(value), in: area,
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

    func testSilentNoOpAndLostReadbackAreUnconfirmed() {
        for count in [0, nil] {
            var attempts = 0
            XCTAssertThrowsError(try LiteralTyping.insertIfSupported(.typeText(payload), in: area,
                secure: { false }, writable: { (.success, true) }, windowReady: { true },
                read: { attempts == 0 ? self.empty : .init(count: count, selection: nil) },
                insert: { _ in attempts += 1; return .success })) { error in
                XCTAssertTrue(String(describing: error).contains("未确认写入"))
            }
            XCTAssertEqual(attempts, 1)
        }
    }

    func testEqualLengthReplacementCanBeConfirmedBySelection() throws {
        var selection = NSRange(location: 1, length: 2)
        XCTAssertTrue(try LiteralTyping.insertIfSupported(.typeText("ab"), in: area,
            secure: { false }, writable: { (.success, true) }, windowReady: { true },
            read: { .init(count: 4, selection: selection) }, insert: { _ in
                selection = NSRange(location: 3, length: 0)
                return .success
            }))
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
