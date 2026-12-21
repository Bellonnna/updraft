import ApplicationServices
import Foundation

/// `updraft-demo ax-attr-timer <pid> <AXManualAccessibility|AXEnhancedUserInterface> [seconds]` — set one attribute,
/// poll for an AXWebArea every 100 ms, report when it shows up, then set the attribute back to false.
enum AXAttrTimer {
    nonisolated(unsafe) static var target = "AXLink"
    nonisolated(unsafe) static var visibleFirst = ProcessInfo.processInfo.environment["AX_VISIBLE_FIRST"] == "1"   // populated page content, not just an empty web area
    static func hasWebArea(_ e: AXUIElement, depth: Int = 0, budget: inout Int) -> Bool {
        guard depth < 12, budget > 0 else { return false }
        budget -= 1
        var role: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role) == .success, (role as? String) == target { return true }
        var kids: CFTypeRef?
        var list: [AXUIElement] = []
        if visibleFirst, AXUIElementCopyAttributeValue(e, kAXVisibleChildrenAttribute as CFString, &kids) == .success,
           let l = kids as? [AXUIElement] { list = l }
        else if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success,
                let l = kids as? [AXUIElement] { list = l }
        for k in list where hasWebArea(k, depth: depth + 1, budget: &budget) { return true }
        return false
    }

    static func run(_ args: [String]) {
        guard args.count >= 2, let pid = Int32(args[0]) else { print("usage: ax-attr-timer <pid> <attr> [seconds]"); return }
        if args.count > 3, args[3] == "visible" { visibleFirst = true }
        print("children: \(visibleFirst ? "AXVisibleChildren first" : "AXChildren")")
        let attr = args[1], seconds = args.count > 2 ? Double(args[2]) ?? 5 : 5
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var budget = 3000
        print("link before: \(hasWebArea(app, budget: &budget))")
        if attr != "none" {
            let set = AXUIElementSetAttributeValue(app, attr as CFString, kCFBooleanTrue)
            print("set \(attr)=true → \(set.rawValue)")
        }
        let start = Date()
        var found: Double?
        while Date().timeIntervalSince(start) < seconds {
            var b = 3000
            if hasWebArea(app, budget: &b) { found = Date().timeIntervalSince(start); break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        print(found.map { String(format: "link after %.2fs", $0) } ?? "no link within \(seconds)s")
        if attr != "none" {
            let unset = AXUIElementSetAttributeValue(app, attr as CFString, kCFBooleanFalse)
            print("set \(attr)=false → \(unset.rawValue)")
            var v: CFTypeRef?
            let r = AXUIElementCopyAttributeValue(app, attr as CFString, &v)
            print("read back \(attr): \(r == .success ? "\(v!)" : "err \(r.rawValue)")")
        }
    }
}
