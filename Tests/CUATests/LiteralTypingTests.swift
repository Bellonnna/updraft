import AppKit
import ApplicationServices
import XCTest
@testable import CUA

@MainActor
final class LiteralTypingTests: XCTestCase {
    private let area = UIElementInfo(index: 0, role: "AXTextArea", enabled: true, focused: true)
    private let payload = #"teh  "hello" 'world'  don't "#

    func testLiteralReplacementAndKeyboardFallback() throws {
        for action in [CUAAction.typeText(payload), .typeTextAt(.selector(.init(role: "AXTextArea")), payload)] {
            var received: [String] = []
            let inserted = try LiteralTyping.insertIfSupported(action, in: area, secure: { false },
                writable: { true }, windowReady: { true }, insert: { received.append($0) })
            XCTAssertTrue(inserted)
            XCTAssertEqual(received, [payload])
            for target in [area, nil] {
                let usedAX = try LiteralTyping.insertIfSupported(action, in: target, secure: { false },
                    writable: { false }, windowReady: { true }, insert: { _ in XCTFail("Not writable") })
                XCTAssertFalse(usedAX)
            }
        }
    }

    func testSecureChangedFocusAndAmbiguousFailureNeverReplay() {
        for lateSecure in [true, false] {
            var secure = false
            XCTAssertThrowsError(try LiteralTyping.insertIfSupported(.typeText(payload), in: area,
                secure: { secure }, writable: { true },
                windowReady: { secure = lateSecure; return lateSecure },
                insert: { _ in XCTFail("Focus or secure input changed") }))
        }
        let password = UIElementInfo(index: 0, role: "AXTextField", subrole: "AXSecureTextField")
        XCTAssertThrowsError(try LiteralTyping.insertIfSupported(.typeText(payload), in: password,
            secure: { false }, writable: { true }, windowReady: { true }, insert: { _ in XCTFail("Secure") }))
        var attempts = 0
        XCTAssertThrowsError(try LiteralTyping.insertIfSupported(.typeText(payload), in: area,
            secure: { false }, writable: { true }, windowReady: { true }, insert: { _ in
                attempts += 1
                throw CUAError.failure("timeout")
            }))
        XCTAssertEqual(attempts, 1)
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
