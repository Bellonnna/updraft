import AppKit
import CUA

/// `updraft-demo literal-typing-check` — in a private background TextEdit instance, replace a word with text that
/// macOS would normally "fix" (double spaces, straight quotes, a typo), then check it arrived verbatim and that the
/// frontmost app never changed. Quits only the instance it launched and deletes its scratch file.
enum LiteralTypingCheck {
    static func run() async {
        let payload = #"teh  "hello" 'world'  don't "#
        let bundle = "com.apple.TextEdit"
        guard AXIsProcessTrusted() else { print("no Accessibility permission"); return }
        guard let front = NSWorkspace.shared.frontmostApplication?.processIdentifier else { print("no frontmost app"); return }
        let existing = Set(NSRunningApplication.runningApplications(withBundleIdentifier: bundle).map(\.processIdentifier))
        let nonce = UUID().uuidString
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Updraft-\(nonce).txt")
        let initial = "\(nonce) [replace] end"
        try? Data(initial.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        launcher.arguments = ["-g", "-n", "-b", bundle, file.path]
        try? launcher.run(); launcher.waitUntilExit()
        let engine = CUAEngine(progressSource: { _, _ in nil }) { d in
            guard d.appBundleID == bundle else { return false }
            return await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier == front }
        }
        var ours: pid_t?
        defer { if let ours { NSRunningApplication(processIdentifier: ours)?.forceTerminate() } }
        let selector = UISelector(role: "AXTextArea", valueContains: nonce, focused: true)
        func isDoc(_ e: UIElementInfo) -> Bool { e.role == "AXTextArea" && (e.value?.contains(nonce) ?? false) }
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, ours == nil {
            let apps = engine.listApps().filter { $0.bundleID == bundle && !existing.contains($0.pid) }
            if let app = apps.first, apps.count == 1, let s = try? await engine.state(of: .pid(app.pid)),
               s.elements.contains(where: { isDoc($0) && $0.value == initial }) { ours = app.pid }
            else { try? await Task.sleep(for: .milliseconds(150)) }
        }
        guard let pid = ours else {
            // Still quit whatever instance we started.
            let started = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).filter { !existing.contains($0.processIdentifier) }
            started.forEach { $0.forceTerminate() }
            print("FAIL: test document not found"); return
        }
        let target = ElementTarget.selector(selector)
        let report = await engine.act([.init(.selectText(target, "[replace]")), .init(.typeTextAt(target, payload))], in: .pid(pid))
        try? await Task.sleep(for: .milliseconds(900))   // deferred autocorrect
        let value = (try? await engine.state(of: .pid(pid)))?.elements.first(where: isDoc)?.value
        await engine.close()
        let expected = "\(nonce) \(payload) end"
        let frontKept = NSWorkspace.shared.frontmostApplication?.processIdentifier == front
        print("act: completed \(report.completed)/2 \(report.reason ?? "")")
        print("text verbatim: \(value == expected)")
        if value != expected { print("got:      \(value?.replacingOccurrences(of: nonce, with: "<n>") ?? "nil")\nexpected: <n> \(payload) end") }
        print("frontmost unchanged: \(frontKept)")
    }
}
