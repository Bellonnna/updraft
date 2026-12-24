import Foundation
import CoreGraphics

/// Model-friendly flat JSON <-> CUA types. Shared by updraft-cua-mcp and the app's quick path.
public enum CUAToolSchema {
    public static var selectorSchema: [String: Any] { [
        "type": "object",
        "description": "语义选择器：按角色/标题/标识/值/描述匹配元素（不含坐标）",
        "properties": [
            "role": ["type": "string", "description": "如 AXButton、AXTextField、AXTextArea"],
            "title_contains": ["type": "string"], "identifier": ["type": "string"],
            "value_contains": ["type": "string"], "description_contains": ["type": "string"],
        ],
    ] }

    public static var tools: [[String: Any]] {
        [
            ["name": "list_apps", "description": "列出正在运行的应用（pid、bundle_id、名称）。",
             "inputSchema": ["type": "object", "properties": [String: Any]()]],
            ["name": "get_app_state",
             "description": "读取应用前台窗口的可交互元素树（紧凑文本，每个元素带 [index]）。index 只在返回的 version 下有效。",
             "inputSchema": ["type": "object", "required": ["app"], "properties": [
                "app": ["type": "string", "description": "bundle id（推荐）、应用名或 pid"],
                "max_elements": ["type": "integer", "default": 300],
                "screenshot": ["type": "boolean", "default": false,
                               "description": "尝试附带该窗口的截图，不激活应用。台前调度侧栏可能仅提供缩略图，此时不附图。"],
             ]]],
            ["name": "act",
             "description": """
             在一个应用里按顺序执行一批动作，每步执行后在本地校验 expect，偏离即停止并返回已完成步数和界面差异。\
             尽量一次提交多步并写上 expect，这比逐步调用快得多。优先用 press/set_value（辅助功能直达，不动鼠标）。\
             定位元素：index+version（来自 get_app_state），或 selector；click 可以给元素，也可以给坐标 x/y。\
             type_text 中的 \\n、\\r 或 \\r\\n 会按 Return（可能提交），\\t 会按 Tab。\
             hover 悬停和 drag 拖动会移动真实鼠标，只有用户在和你一起操作、或用户离开时才可用，用户在忙别的时会被拒绝。\
             hover 用 x/y 或 selector，drag 用 x/y 或 from 指定起点，终点用 to_x/to_y。滑块 set_value 会读回，未移动时尝试真实拖动。\
             select_text 默认在聚焦文本框内选中 value 并自动校验，可直接接 press_key cmd+b。\
             可用紧邻的 prefix/suffix 限定上下文，仍有多处匹配时须指定 occurrence，否则返回候选片段。\
             value_equals 和 selected_text_equals 省略 selector 时检查聚焦元素。\
             例：[{"type":"click","selector":{"role":"AXTextArea"}},{"type":"type_text","value":"你好"},\
             {"type":"press_key","value":"cmd+s"}]。\
             返回结果末尾附带执行后的最新界面状态（新的 version），可以直接用它规划下一批动作，不需要再调用 get_app_state。
             """,
             "inputSchema": ["type": "object", "required": ["app", "steps"], "properties": [
                "app": ["type": "string"],
                "return_state": ["type": "boolean", "default": true, "description": "结果末尾附带最新界面状态"],
                "steps": ["type": "array", "items": ["type": "object", "properties": [
                    "type": ["type": "string", "enum": ["press", "set_value", "focus", "click", "type_text",
                                                       "select_text", "press_key", "scroll", "hover", "drag", "ax_action",
                                                       "check"] + checkTypes,
                             "description": "check（或直接写 expect 类型名）= 只校验不动作，并入上一步的 expect"],
                    "index": ["type": "integer", "description": "元素 index（需同时给 version）"],
                    "version": ["type": "integer"],
                    "selector": selectorSchema,
                    "value": ["type": "string", "description": "set_value 的值 / type_text 或 select_text 的文本 / press_key 的组合键如 cmd+s"],
                    "prefix": ["type": "string", "description": "select_text 匹配文本紧邻的前文，不含在选区内"],
                    "suffix": ["type": "string", "description": "select_text 匹配文本紧邻的后文，不含在选区内"],
                    "occurrence": ["type": "integer", "minimum": 1, "description": "select_text 经上下文筛选后第几次出现，从 1 开始；省略时须唯一"],
                    "before": ["type": "boolean", "description": "将光标置于匹配前，与 after 互斥"],
                    "after": ["type": "boolean", "description": "将光标置于匹配后，与 before 互斥"],
                    "x": ["type": "number"], "y": ["type": "number"],
                    "to_x": ["type": "number"], "to_y": ["type": "number"],
                    "from": selectorSchema,
                    "dwell_ms": ["type": "integer", "minimum": 0, "maximum": 10000, "default": 400],
                    "button": ["type": "string", "enum": ["left", "right", "middle"]],
                    "count": ["type": "integer"], "dx": ["type": "integer"], "dy": ["type": "integer"],
                    "name": ["type": "string", "description": "ax_action 的动作名，如 AXShowMenu"],
                    "expect": ["type": "object", "properties": [
                        "type": ["type": "string", "enum": ["none", "exists", "gone", "value_equals",
                                                           "selected_text_equals", "window_title_contains", "focused"]],
                        "selector": selectorSchema,
                        "value": ["type": "string"],
                    ]],
                    "timeout_ms": ["type": "integer", "default": 1500],
                ]]],
             ]]],
        ]
    }

    /// Expectation names a model may also use as a step type for a check-only step.
    static let checkTypes = ["exists", "gone", "value_equals", "selected_text_equals", "window_title_contains", "focused"]

    public struct BadArgs: Error, CustomStringConvertible { public let description: String }

    public static func app(_ s: String) -> AppTarget {
        if let pid = Int32(s) { return .pid(pid) }
        if s.contains(".") && !s.contains(" ") { return .bundleID(s) }
        return .name(s)
    }

    static let selectorKeys = ["role", "title_contains", "identifier", "value_contains", "description_contains"]

    public static func selector(_ o: Any?) -> UISelector? {
        guard let d = o as? [String: Any], selectorKeys.contains(where: { d[$0] is String }) else { return nil }
        return UISelector(role: d["role"] as? String, titleContains: d["title_contains"] as? String,
                          identifier: d["identifier"] as? String, valueContains: d["value_contains"] as? String,
                          descriptionContains: d["description_contains"] as? String)
    }

    /// Integers sent as numbers or numeric strings ("12"); booleans never count.
    public static func integer(_ v: Any?) -> Int64? {
        if let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.int64Value }
        if let s = v as? String { return Int64(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    public static func target(_ a: [String: Any]) throws -> ElementTarget {
        if let i = integer(a["index"] ?? a["element_index"]), i >= 0 {
            guard let v = integer(a["version"] ?? a["state_version"]), v >= 0 else { throw BadArgs(description: "index 需要同时给 version") }
            return .ref(ElementRef(index: Int(i), stateVersion: UInt64(v)))
        }
        if let s = selector(a["selector"]) ?? selector(a) { return .selector(s) }   // selector keys may sit on the step itself
        throw BadArgs(description: "需要 index+version 或 selector")
    }

    public static func point(_ a: [String: Any], _ kx: String = "x", _ ky: String = "y") throws -> CGPoint {
        guard let x = (a[kx] as? NSNumber)?.doubleValue, let y = (a[ky] as? NSNumber)?.doubleValue else {
            throw BadArgs(description: "缺少坐标 \(kx)/\(ky)")
        }
        return CGPoint(x: x, y: y)
    }

    public static func action(_ a: [String: Any]) throws -> CUAAction {
        // Models often name the payload after the action; accept the common aliases.
        let raw = a["value"] ?? a["text"] ?? a["key"] ?? a["keys"]
        // A shortcut sent as parts (["cmd", "s"]) is the same as "cmd+s".
        let value = (raw as? String) ?? (raw as? [String]).map { $0.joined(separator: "+") }
        func optionalTarget() throws -> ElementTarget? {
            let explicit = (selectorKeys + ["index", "element_index", "selector"]).contains { a[$0] != nil }
            return explicit ? try target(a) : nil
        }
        switch a["type"] as? String {
        case "press": return .press(try target(a))
        case "focus": return .focus(try target(a))
        case "set_value":
            guard let value else { throw BadArgs(description: "set_value 需要 value") }
            return .setValue(try target(a), value)
        case "select_text":
            guard let value, !value.isEmpty else { throw BadArgs(description: "select_text 需要非空 value") }
            var occurrence: Int?
            if let raw = a["occurrence"] {
                guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                      let n = Int(exactly: number), n > 0 else {
                    throw BadArgs(description: "occurrence 必须是从 1 开始的整数")
                }
                occurrence = n
            }
            for key in ["prefix", "suffix"] where a[key] != nil && !(a[key] is String) {
                throw BadArgs(description: "\(key) 必须是字符串")
            }
            func flag(_ key: String) throws -> Bool {
                guard let raw = a[key] else { return false }
                guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
                    throw BadArgs(description: "\(key) 必须是布尔值")
                }
                return n.boolValue
            }
            let before = try flag("before"), after = try flag("after")
            guard !(before && after) else { throw BadArgs(description: "before 和 after 不能同时为 true") }
            let explicit = (selectorKeys + ["index", "version", "selector"]).contains { a[$0] != nil }
            return .selectText(explicit ? try target(a) : nil, value, occurrence: occurrence,
                               before: before, after: after, prefix: a["prefix"] as? String, suffix: a["suffix"] as? String)
        case "click":
            let b = MouseButton(rawValue: a["button"] as? String ?? "left") ?? .left
            let count = (a["count"] as? NSNumber)?.intValue ?? 1
            if a["x"] == nil, a["y"] == nil, b == .left, count == 1, let t = try? target(a) {
                return .press(t)   // the engine falls back to clicking the element's center if AXPress is unsupported
            }
            return .click(try point(a), button: b, count: count)
        case "type_text":
            guard let value else { throw BadArgs(description: "type_text 需要 value") }
            if let target = try optionalTarget() { return .typeTextAt(target, value) }
            return .typeText(value)
        case "press_key":
            guard let value else { throw BadArgs(description: "press_key 需要 value，如 cmd+s") }
            if let target = try optionalTarget() { return .pressKeyAt(target, value) }
            return .pressKey(value)
        case "scroll":
            return .scroll(dx: Int32((a["dx"] as? NSNumber)?.intValue ?? 0), dy: Int32((a["dy"] as? NSNumber)?.intValue ?? 0))
        case "hover":
            let ms = (a["dwell_ms"] ?? 400) as? NSNumber
            guard let ms, CFGetTypeID(ms) != CFBooleanGetTypeID(), let dwell = Int(exactly: ms),
                  (0...10000).contains(dwell) else { throw BadArgs(description: "dwell_ms 必须为 0 到 10000 的整数") }
            if let target = try optionalTarget() {
                guard a["x"] == nil, a["y"] == nil else { throw BadArgs(description: "hover 坐标和元素只能选一个") }
                return .hoverAt(target, dwellMs: dwell)
            }
            return .hover(try point(a), dwellMs: dwell)
        case "drag":
            let end = try point(a, "to_x", "to_y")
            if let raw = a["from"] {
                guard let from = raw as? [String: Any], a["x"] == nil, a["y"] == nil else {
                    throw BadArgs(description: "drag 起点请使用 from 或 x/y")
                }
                if from["x"] != nil || from["y"] != nil { return .drag(from: try point(from), to: end) }
                return .dragFrom(try target(from), to: end)
            }
            if let t = try optionalTarget(), a["x"] == nil, a["y"] == nil { return .dragFrom(t, to: end) }
            return .drag(from: try point(a), to: end)
        case "ax_action":
            guard case .ref(let r) = try target(a), let name = a["name"] as? String else {
                throw BadArgs(description: "ax_action 需要 index+version 和 name")
            }
            return .axAction(r, name: name)
        default:
            throw BadArgs(description: "未知动作类型 \(a["type"] ?? "nil")")
        }
    }

    public static func expectation(_ o: Any?) throws -> Expectation {
        guard let e = o as? [String: Any], let t = e["type"] as? String, t != "none" else { return .none }
        let sel = selector(e["selector"]), value = e["value"] as? String
        func needSel() throws -> UISelector { guard let sel else { throw BadArgs(description: "expect.\(t) 需要 selector") }; return sel }
        func needVal() throws -> String { guard let value else { throw BadArgs(description: "expect.\(t) 需要 value") }; return value }
        switch t {
        case "exists": return .exists(try needSel())
        case "gone": return .gone(try needSel())
        case "focused": return .focused(try needSel())
        case "value_equals", "selected_text_equals":
            let target = e["selector"] == nil ? UISelector(focused: true) : try needSel()
            return t == "value_equals" ? .valueEquals(target, try needVal()) : .selectedTextEquals(target, try needVal())
        case "window_title_contains": return .windowTitleContains(try needVal())
        default: throw BadArgs(description: "未知 expect 类型 \(t)")
        }
    }

    /// Steps that name an element by index but leave out the version get the version of the last
    /// state this client read for the app. Staleness is still checked against that version.
    public static func fillVersion(_ o: Any?, version: UInt64?) -> Any? {
        guard let version else { return o }
        var o = o
        if let s = o as? String, let d = s.data(using: .utf8), let parsed = try? JSONSerialization.jsonObject(with: d) { o = parsed }
        if let one = o as? [String: Any] { o = [one] }
        guard let arr = o as? [[String: Any]] else { return o }
        func fill(_ d: [String: Any]) -> [String: Any] {
            var d = d
            if (d["index"] ?? d["element_index"]) != nil, (d["version"] ?? d["state_version"]) == nil { d["version"] = NSNumber(value: version) }
            for k in ["from", "action"] { if let inner = d[k] as? [String: Any] { d[k] = fill(inner) } }
            return d
        }
        return arr.map(fill)
    }

    public static func steps(_ o: Any?) throws -> [ActStep] {
        // Some models send the array as a JSON string, or a single step object.
        var o = o
        if let s = o as? String, let d = s.data(using: .utf8) { o = try? JSONSerialization.jsonObject(with: d) }
        if let one = o as? [String: Any] { o = [one] }
        guard let arr = o as? [[String: Any]], !arr.isEmpty else { throw BadArgs(description: "steps 不能为空") }
        var out: [ActStep] = []
        for s in arr {
            // Check-only step: {"type":"check","expect":{…}}, {"expect":{…}} or {"type":"value_equals",…}.
            // There is no no-op action, so it becomes the expectation of the previous step.
            let t = s["type"] as? String
            let isCheck = t == "check" || (t.map(checkTypes.contains) ?? false) || (t == nil && s["action"] == nil && s["expect"] != nil)
            if isCheck {
                var e = s["expect"] as? [String: Any] ?? [:]
                if let t, t != "check" { e = s.filter { $0.key != "type" && $0.key != "timeout_ms" }.merging(["type": t]) { a, _ in a } }
                guard let prev = out.popLast() else { throw BadArgs(description: "校验步骤要跟在一个动作后面（或者写进该动作的 expect）") }
                let timeout = (s["timeout_ms"] as? NSNumber)?.intValue ?? prev.timeoutMs
                out.append(ActStep(prev.action, expect: try expectation(e), timeoutMs: timeout))
                continue
            }
            out.append(try step(s))
        }
        return out
    }

    static func step(_ s: [String: Any]) throws -> ActStep {
        // Flat steps ({"type": …}) are the documented form; the nested {"action": {…}} form and
        // {"action": "click", …} are accepted for compatibility.
        let a: [String: Any]
        if let nested = s["action"] as? [String: Any] {
            a = nested
        } else if let name = s["action"] as? String {
            a = s.merging(["type": name]) { _, new in new }
        } else if s["type"] is String {
            a = s
        } else {
            throw BadArgs(description: "step 缺少 type")
        }
        return ActStep(try action(a), expect: try expectation(s["expect"]),
                       timeoutMs: (s["timeout_ms"] as? NSNumber)?.intValue ?? 1500)
    }

    /// Whether `act` should append the post-action state (default on: saves the model a get_app_state round trip).
    public static func returnState(_ a: [String: Any]) -> Bool { (a["return_state"] as? Bool) ?? true }

    public static func reportText(_ r: ActReport, total: Int) -> String {
        let verb = r.timings.contains { $0.note != nil } ? "已派发" : "完成"
        var lines = ["\(verb) \(r.completed)/\(total) 步"]
        if let i = r.failedIndex { lines.append("第 \(i + 1) 步失败：\(r.reason ?? "未知原因")") }
        for (i, t) in r.timings.enumerated() {
            lines.append(String(format: "  步骤%d dispatch=%.2fms effect=%.2fms verifyMs=%.2f probeCount=%d fullReads=%d",
                                i + 1, t.dispatchMs, t.effectMs, t.verifyMs, t.probeCount, t.fullReads))
            if let need = t.need, let decision = t.decision {
                lines[lines.count - 1] += " need=\(need.rawValue) decision=\(decision)"
            }
            if let text = t.selectedText, !text.isEmpty {
                lines.append("  实际选中 \(String(text.prefix(160)).debugDescription)" + (text.count > 160 ? "…" : ""))
            }
            if let note = t.note { lines.append("  \(note)") }
        }
        if !r.diff.added.isEmpty { lines.append("新增：" + r.diff.added.joined(separator: "；")) }
        if !r.diff.removed.isEmpty { lines.append("消失：" + r.diff.removed.joined(separator: "；")) }
        if !r.diff.changed.isEmpty { lines.append("变化：" + r.diff.changed.joined(separator: "；")) }
        if let changed = r.screenChanged, let ratio = r.changedRatio {
            lines.append("screen_changed: \(changed) changed_ratio: \(ratio)")
        }
        if let warning = r.warning { lines.append("warning: \(warning)") }
        return lines.joined(separator: "\n")
    }
}
