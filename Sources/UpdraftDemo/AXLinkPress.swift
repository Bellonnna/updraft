import ApplicationServices
import Foundation
import UpdraftCore

/// `updraft-demo ax-link <pid> [press]` — find the first AXLink and the web area's URL (plain AXChildren walk);
/// with `press`, AXPress the link and report the URL afterwards. Used to test background (Stage Manager) windows.
enum AXLinkPress {
    static func find(_ e: AXUIElement, role: String, depth: Int = 0, budget: inout Int) -> AXUIElement? {
        guard depth < 14, budget > 0 else { return nil }
        budget -= 1
        var r: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &r) == .success, (r as? String) == role { return e }
        var kids: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success,
              let list = kids as? [AXUIElement] else { return nil }
        for k in list { if let hit = find(k, role: role, depth: depth + 1, budget: &budget) { return hit } }
        return nil
    }
    static func url(_ app: AXUIElement) -> String {
        var b = 4000
        guard let web = find(app, role: "AXWebArea", budget: &b) else { return "no web area" }
        var v: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(web, "AXURL" as CFString, &v)
        return (v as? URL)?.absoluteString ?? "\(v.map { "\($0)" } ?? "nil")"
    }
    static func texts(_ e: AXUIElement, depth: Int = 0) -> [String] {
        guard depth < 14 else { return [] }
        var out: [String] = []
        var r: CFTypeRef?, v: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &r) == .success, (r as? String) == "AXStaticText",
           AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v) == .success, let s = v as? String { out.append(s) }
        var kids: CFTypeRef?
        if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let list = kids as? [AXUIElement] {
            for k in list { out += texts(k, depth: depth + 1) }
        }
        return out
    }
    static func windowTitles(_ app: AXUIElement) -> [String] {
        var ws: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ws) == .success, let list = ws as? [AXUIElement] else { return [] }
        return list.compactMap { var t: CFTypeRef?; AXUIElementCopyAttributeValue($0, kAXTitleAttribute as CFString, &t); return t as? String }
    }
    static func run(_ args: [String]) {
        guard let pid = args.first.flatMap(Int32.init) else { print("usage: ax-link <pid> [press]"); return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        var b = 4000
        let link = find(app, role: "AXLink", budget: &b)
        print("url: \(url(app))  link found: \(link != nil)")
        if args.count > 2, args[1] == "realscrub", let fraction = Double(args[2]) {
            // Real-pointer probe (run only when the user is away): hover the window to reveal hover-only controls,
            // then seek the first AXSlider to `fraction` — AX set first, real drag as fallback. Cursor is restored.
            var w: CFTypeRef?
            AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &w)
            guard let win = w else { print("no window"); return }
            let wnd = win as! AXUIElement
            func point(_ e: AXUIElement, _ a: String) -> CGPoint {
                var v: CFTypeRef?; var p = CGPoint.zero
                if AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success, let v { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
                return p
            }
            func size(_ e: AXUIElement) -> CGSize {
                var v: CFTypeRef?; var z = CGSize.zero
                if AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &v) == .success, let v { AXValueGetValue(v as! AXValue, .cgSize, &z) }
                return z
            }
            func num(_ e: AXUIElement, _ a: String) -> Double? {
                var v: CFTypeRef?
                guard AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success else { return nil }
                return (v as? NSNumber)?.doubleValue
            }
            func findRole(_ e: AXUIElement, _ role: String, _ d: Int = 0) -> AXUIElement? {
                guard d < 16 else { return nil }
                var r: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &r)
                if (r as? String) == role { return e }
                var kids: CFTypeRef?
                guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success,
                      let list = kids as? [AXUIElement] else { return nil }
                for k in list { if let h = findRole(k, role, d + 1) { return h } }
                return nil
            }
            let origin = point(wnd, kAXPositionAttribute), wsize = size(wnd)
            let saved = CGEvent(source: nil)?.location ?? .zero
            // Our HID-level events reset the system idle timer; tell the presence sampler they were ours.
            let began = Date()
            defer { AgentInput.announce(start: began, end: Date()) }
            func move(_ p: CGPoint) {
                CGWarpMouseCursorPosition(p)
                CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
            }
            defer { move(saved); print("cursor restored to \(saved)") }
            var slider: AXUIElement?
            let t0 = Date()
            for i in 0..<20 {
                move(CGPoint(x: origin.x + wsize.width / 2 + CGFloat(i % 5) * 4, y: origin.y + wsize.height * 0.7))
                Thread.sleep(forTimeInterval: 0.08)
                if let sl = findRole(wnd, "AXSlider") { slider = sl; break }
            }
            guard let sl = slider else { print("no slider after real hover (\(Int(Date().timeIntervalSince(t0) * 1000)) ms)"); return }
            let sp = point(sl, kAXPositionAttribute), ss = size(sl)
            let mx = num(sl, kAXMaxValueAttribute) ?? 0, mn = num(sl, kAXMinValueAttribute) ?? 0
            var settable = DarwinBoolean(false); AXUIElementIsAttributeSettable(sl, kAXValueAttribute as CFString, &settable)
            print("slider after real hover in \(Int(Date().timeIntervalSince(t0) * 1000)) ms: frame=\(sp) \(ss) value=\(num(sl, kAXValueAttribute) ?? -1) min=\(mn) max=\(mx) settable=\(settable.boolValue)")
            let target = mn + (mx - mn) * fraction
            if args.count > 3, args[3] == "drag" || !settable.boolValue {
                // Real drag from the current knob position to the target position along the track.
                let cur = num(sl, kAXValueAttribute) ?? mn
                let span = max(1e-9, mx - mn)
                let y = sp.y + ss.height / 2
                let from = CGPoint(x: sp.x + ss.width * CGFloat((cur - mn) / span), y: y)
                let to = CGPoint(x: sp.x + ss.width * CGFloat(fraction), y: y)
                move(from); Thread.sleep(forTimeInterval: 0.05)
                CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: from, mouseButton: .left)?.post(tap: .cghidEventTap)
                for k in 1...10 {
                    let p = CGPoint(x: from.x + (to.x - from.x) * CGFloat(k) / 10, y: y)
                    CGWarpMouseCursorPosition(p)
                    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
                    Thread.sleep(forTimeInterval: 0.012)
                }
                CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: to, mouseButton: .left)?.post(tap: .cghidEventTap)
                Thread.sleep(forTimeInterval: 0.3)
                print("real drag \(from) → \(to); value now \(num(sl, kAXValueAttribute) ?? -1)")
            } else {
                let e = AXUIElementSetAttributeValue(sl, kAXValueAttribute as CFString, target as CFNumber)
                Thread.sleep(forTimeInterval: 0.3)
                print("AX set value \(target) → \(e.rawValue); value now \(num(sl, kAXValueAttribute) ?? -1)")
            }
            return
        }
        if args.count > 1, args[1] == "hoverseek" {
            // Reveal hover-only controls with a pid-targeted mouseMoved (real cursor untouched), then seek via AX.
            var w: CFTypeRef?
            AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &w)
            guard let win = w else { print("no window"); return }
            let wnd = win as! AXUIElement
            var pv: CFTypeRef?, sv: CFTypeRef?
            AXUIElementCopyAttributeValue(wnd, kAXPositionAttribute as CFString, &pv)
            AXUIElementCopyAttributeValue(wnd, kAXSizeAttribute as CFString, &sv)
            var pos = CGPoint.zero, size = CGSize.zero
            AXValueGetValue(pv as! AXValue, .cgPoint, &pos); AXValueGetValue(sv as! AXValue, .cgSize, &size)
            print("window \(pos) \(size)")
            func findRole(_ e: AXUIElement, _ role: String, _ d: Int = 0) -> AXUIElement? {
                guard d < 16 else { return nil }
                var r: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &r)
                if (r as? String) == role { return e }
                var kids: CFTypeRef?
                guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success,
                      let list = kids as? [AXUIElement] else { return nil }
                for k in list { if let h = findRole(k, role, d + 1) { return h } }
                return nil
            }
            var slider: AXUIElement?
            for i in 0..<10 {
                let pt = CGPoint(x: pos.x + size.width / 2 + CGFloat(i * 3), y: pos.y + size.height - 30 - CGFloat(i))
                CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?.postToPid(pid)
                Thread.sleep(forTimeInterval: 0.12)
                if let sl = findRole(wnd, "AXSlider") { slider = sl; print("slider visible after \(i + 1) moves"); break }
            }
            guard let sl = slider else { print("no slider after pid-targeted hover"); return }
            var names: CFArray?; AXUIElementCopyActionNames(sl, &names)
            var settable = DarwinBoolean(false); AXUIElementIsAttributeSettable(sl, kAXValueAttribute as CFString, &settable)
            var v: CFTypeRef?, mx: CFTypeRef?, ds: CFTypeRef?
            AXUIElementCopyAttributeValue(sl, kAXValueAttribute as CFString, &v)
            AXUIElementCopyAttributeValue(sl, kAXMaxValueAttribute as CFString, &mx)
            AXUIElementCopyAttributeValue(sl, kAXDescriptionAttribute as CFString, &ds)
            print("slider desc=\(ds.map { "\($0)" } ?? "-") value=\(v.map { "\($0)" } ?? "-") max=\(mx.map { "\($0)" } ?? "-") settable=\(settable.boolValue) actions=\((names as? [String]) ?? [])")
            let target = (mx as? Double).map { $0 / 2 } ?? 30
            let e = AXUIElementSetAttributeValue(sl, kAXValueAttribute as CFString, target as CFNumber)
            Thread.sleep(forTimeInterval: 0.4)
            AXUIElementCopyAttributeValue(sl, kAXValueAttribute as CFString, &v)
            print("set value \(target) → \(e.rawValue); read back \(v.map { "\($0)" } ?? "-")")
            if e != .success {
                let inc = AXUIElementPerformAction(sl, kAXIncrementAction as CFString)
                Thread.sleep(forTimeInterval: 0.3)
                AXUIElementCopyAttributeValue(sl, kAXValueAttribute as CFString, &v)
                print("AXIncrement → \(inc.rawValue); value \(v.map { "\($0)" } ?? "-")")
            }
            return
        }
        if args.count > 1, args[1] == "tree" {
            // Raw dump of the main window: role/subrole, title/desc, value, actions, settable value.
            var w: CFTypeRef?
            AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &w)
            if w == nil { AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &w) }
            guard let win = w else { print("no window"); return }
            func s(_ e: AXUIElement, _ a: String) -> String {
                var v: CFTypeRef?
                guard AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success, let v else { return "" }
                return "\(v)".prefix(40).replacingOccurrences(of: "\n", with: " ")
            }
            func dump(_ e: AXUIElement, _ d: Int) {
                guard d < 16 else { return }
                var names: CFArray?
                AXUIElementCopyActionNames(e, &names)
                var settable = DarwinBoolean(false)
                AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &settable)
                print(String(repeating: " ", count: d) + "\(s(e, "AXRole"))/\(s(e, "AXSubrole")) t=\(s(e, "AXTitle")) d=\(s(e, "AXDescription")) v=\(s(e, "AXValue")) set=\(settable.boolValue) act=\((names as? [String]) ?? [])")
                var kids: CFTypeRef?
                if AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let list = kids as? [AXUIElement] {
                    for k in list { dump(k, d + 1) }
                }
            }
            dump(win as! AXUIElement, 0)
            return
        }
        if args.count > 2, args[1] == "native" {
            // Generic native-app probe: press the AXButton titled/described args[2], show window texts before/after.
            func findTitled(_ e: AXUIElement, _ t: String, _ d: Int = 0) -> AXUIElement? {
                guard d < 14 else { return nil }
                var r: CFTypeRef?, ds: CFTypeRef?, ti: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &r)
                AXUIElementCopyAttributeValue(e, kAXDescriptionAttribute as CFString, &ds)
                AXUIElementCopyAttributeValue(e, kAXTitleAttribute as CFString, &ti)
                if (r as? String) == "AXButton", (ds as? String) == t || (ti as? String) == t { return e }
                var kids: CFTypeRef?
                guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success,
                      let list = kids as? [AXUIElement] else { return nil }
                for k in list { if let h = findTitled(k, t, d + 1) { return h } }
                return nil
            }
            var w: CFTypeRef?
            AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &w)
            if w == nil { AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute as CFString, &w) }
            guard let win = w else { print("no window"); return }
            let wnd = win as! AXUIElement
            print("before: \(texts(wnd).prefix(12))")
            guard let b = findTitled(wnd, args[2]) else { print("no button \(args[2])"); return }
            var names: CFArray?
            AXUIElementCopyActionNames(b, &names)
            print("actions: \((names as? [String]) ?? [])")
            for _ in 0..<(args.count > 3 ? Int(args[3]) ?? 1 : 1) {
                let err = AXUIElementPerformAction(b, kAXPressAction as CFString)
                print("AXPress → \(err.rawValue)")
                Thread.sleep(forTimeInterval: 0.4)
            }
            print("after: \(texts(wnd).prefix(12))")
            return
        }
        if args.count > 2, args[1] == "nav" {
            // Address bar: the toolbar's AXTextField (native UI, outside the web area).
            var b2 = 400
            guard let bar = find(app, role: "AXTextField", budget: &b2) else { print("no address bar"); return }
            let e1 = AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, args[2] as CFString)
            let e2 = AXUIElementPerformAction(bar, "AXConfirm" as CFString)
            Thread.sleep(forTimeInterval: 1.5)
            print("nav set=\(e1.rawValue) confirm=\(e2.rawValue) → url: \(url(app))")
            return
        }
        if args.count > 1, args[1] == "reload" {
            func findTitled(_ e: AXUIElement, _ t: String, _ d: Int = 0) -> AXUIElement? {
                guard d < 10 else { return nil }
                var r: CFTypeRef?, ds: CFTypeRef?, ti: CFTypeRef?
                AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &r)
                AXUIElementCopyAttributeValue(e, kAXDescriptionAttribute as CFString, &ds)
                AXUIElementCopyAttributeValue(e, kAXTitleAttribute as CFString, &ti)
                if (r as? String) == "AXButton", (ds as? String) == t || (ti as? String) == t { return e }
                var kids: CFTypeRef?
                guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success,
                      let list = kids as? [AXUIElement] else { return nil }
                for k in list { if let h = findTitled(k, t, d + 1) { return h } }
                return nil
            }
            guard let b = findTitled(app, "重新加载") else { print("no reload button"); return }
            let err = AXUIElementPerformAction(b, kAXPressAction as CFString)
            Thread.sleep(forTimeInterval: 1.5)
            var b5 = 4000
            print("reload → \(err.rawValue); texts: \(find(app, role: "AXWebArea", budget: &b5).map { texts($0) } ?? [])")
            return
        }
        if args.count > 1, args[1] == "focuspress" || args[1] == "setvalue" {
            var b3 = 4000
            guard let web = find(app, role: "AXWebArea", budget: &b3) else { print("no web area"); return }
            var b4 = 4000
            if args[1] == "setvalue" {
                guard let field = find(web, role: "AXTextField", budget: &b4) else { print("no text field"); return }
                let e = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "set-from-strip" as CFString)
                Thread.sleep(forTimeInterval: 0.5)
                var v: CFTypeRef?
                AXUIElementCopyAttributeValue(field, kAXValueAttribute as CFString, &v)
                print("set value → \(e.rawValue); read back: \(v.map { "\($0)" } ?? "nil")")
                return
            }
            guard let button = find(web, role: "AXButton", budget: &b4) else { print("no button"); return }
            let f = AXUIElementSetAttributeValue(button, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.2)
            let p = AXUIElementPerformAction(button, kAXPressAction as CFString)
            Thread.sleep(forTimeInterval: 0.6)
            print("focus → \(f.rawValue), press → \(p.rawValue); texts: \(texts(web))")
            return
        }
        if args.count > 1, args[1] == "actions" {
            var b3 = 4000
            guard let web = find(app, role: "AXWebArea", budget: &b3) else { print("no web area"); return }
            var b4 = 4000
            guard let button = find(web, role: "AXButton", budget: &b4) else { print("no button"); return }
            var names: CFArray?
            AXUIElementCopyActionNames(button, &names)
            var attrs: CFArray?
            AXUIElementCopyAttributeNames(button, &attrs)
            print("actions: \((names as? [String]) ?? [])")
            print("attrs: \(((attrs as? [String]) ?? []).joined(separator: ","))")
            for a in (names as? [String]) ?? [] where a != "AXShowMenu" && a != "AXScrollToVisible" {
                let e = AXUIElementPerformAction(button, a as CFString)
                Thread.sleep(forTimeInterval: 0.5)
                print("\(a) → \(e.rawValue); titles: \(windowTitles(app))")
            }
            return
        }
        if args.count > 1, args[1] == "button" {
            var b3 = 4000
            guard let web = find(app, role: "AXWebArea", budget: &b3) else { print("no web area"); return }
            var b4 = 4000
            guard let button = find(web, role: "AXButton", budget: &b4) else { print("no button in page"); return }
            print("page text before: \(texts(web))")
            let err = AXUIElementPerformAction(button, kAXPressAction as CFString)
            Thread.sleep(forTimeInterval: 0.6)
            print("AXPress → \(err.rawValue); page text after: \(texts(web)); window titles: \(windowTitles(app))")
            return
        }
        guard args.count > 1, args[1] == "press", let link else { return }
        let err = AXUIElementPerformAction(link, kAXPressAction as CFString)
        Thread.sleep(forTimeInterval: 0.8)
        print("AXPress → \(err.rawValue); url after: \(url(app))")
    }
}
