import AppKit
import ApplicationServices
import CUA

/// `updraft-demo ax-probe <pid|bundle id|name>` — read one app's tree three times (read-only engine: every write
/// is refused), report web areas and timing, then release and check the AX attributes we toggled are restored.
/// Run inside Updraft.app for the Accessibility grant: `open -g -W -n build/Updraft.app --args --exec updraft-demo ax-probe <pid>`.
enum AXProbe {
    static func attrs(_ pid: pid_t) -> String {
        let app = AXUIElementCreateApplication(pid)
        func get(_ name: String) -> String {
            var v: CFTypeRef?
            let e = AXUIElementCopyAttributeValue(app, name as CFString, &v)
            return e == .success ? "\(v!)" : "unset(\(e.rawValue))"
        }
        return "AXManualAccessibility=\(get("AXManualAccessibility")) AXEnhancedUserInterface=\(get("AXEnhancedUserInterface"))"
    }

    static func run(_ args: [String]) async {
        guard let arg = args.first else { print("usage: updraft-demo ax-probe <pid|bundle id|name>"); return }
        guard AXIsProcessTrusted() else { print("no Accessibility permission"); return }
        let target: AppTarget
        let pid: pid_t
        if let p = Int32(arg) {
            target = .pid(p); pid = p
        } else {
            target = CUAToolSchema.app(arg)
            guard let a = NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleIdentifier == arg || $0.localizedName == arg }) else { print("not running: \(arg)"); return }
            pid = a.processIdentifier
        }
        print("before:", attrs(pid))
        let engine = CUAEngine(preflight: { _ in false })
        let reads = args.count > 1 ? Int(args[1]) ?? 3 : 3
        let gap = args.count > 2 ? Int(args[2]) ?? 0 : 0
        let origin = ContinuousClock.now
        for i in 0..<reads {
            if i > 0, gap > 0 { try? await Task.sleep(for: .milliseconds(gap)) }
            let t = ContinuousClock.now
            do {
                let s = try await engine.state(of: target, maxElements: 400)
                let ms = t.duration(to: .now)
                let roles = Dictionary(grouping: s.elements, by: \.role).mapValues(\.count)
                print("read \(i) at +\(origin.duration(to: t)): \(s.elements.count) elements, readMs=\(Int(s.readMs)) wall=\(ms) webAreas=\(roles["AXWebArea"] ?? 0) links=\(roles["AXLink"] ?? 0) buttons=\(roles["AXButton"] ?? 0) textFields=\((roles["AXTextField"] ?? 0) + (roles["AXTextArea"] ?? 0)) truncated=\(s.truncated)")
                if i == 0, args.count < 4 { print(engine.describe(s).split(separator: "\n").prefix(30).joined(separator: "\n")) }
            } catch {
                print("read \(i) failed: \(error)")
            }
            print("during:", attrs(pid))
        }
        await engine.close()
        try? await Task.sleep(for: .milliseconds(300))
        print("after release:", attrs(pid))
    }
}
