import Foundation

enum Outline {
    static func describe(_ s: AppState, since previous: AppState?) -> String {
        var lines = ["\(s.name) pid=\(s.pid) v=\(s.stateVersion) \(s.windowTitle ?? "")"]
        if s.webContentUnavailable == "background_window" {
            lines.append("web_content_unavailable: \"background_window\"")
            lines.append("后台窗口（可能在台前调度侧栏或已最小化）未提供网页内容。请用户切到前台再读取。")
        }
        if s.webContentUnavailable == "loading" {
            lines.append("web_content_unavailable: \"loading\"")
            lines.append("网页内容的辅助功能树还在生成（浏览器刚启动或刚开启辅助功能），1–2 秒后再读一次。")
        }
        if s.isWindowThumbnail {
            lines.append("窗口可能在台前调度侧栏，系统只提供缩略图。无法提供完整截图，请勿用缩略图定位。")
            if s.isBackgroundWebProcess {
                lines.append("后台网页按钮可能不响应，请设置 expect 核实效果。")
            }
        }
        let current = rows(s.elements)
        if let previous, sameWindow(previous, s), let changes = delta(rows(previous.elements), current) {
            lines += changes
        } else {
            lines += full(current)
        }
        if s.truncated { lines.append("…") }
        return lines.joined(separator: "\n")
    }

    private static func sameWindow(_ a: AppState, _ b: AppState) -> Bool {
        guard a.pid == b.pid else { return false }
        if let lhs = a.windowID, let rhs = b.windowID { return lhs == rhs }
        return a.windowTitle == b.windowTitle
    }

    private static func nonblank(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    // Live snapshots already put associated static text in title. Raw outlines
    // can also supply it here, before falling back to AXDescription.
    static func displayLabel(_ e: UIElementInfo, adjacent: String? = nil) -> String? {
        nonblank(e.title) ?? adjacent ?? nonblank(e.desc)
    }

    static func staticLabel(_ e: UIElementInfo) -> String? {
        guard e.role == "AXStaticText" else { return nil }
        return nonblank(e.title.map(visible)) ?? (e.isSecure ? nil : nonblank(e.value.map(visible)))
    }

    /// Drop invisible bidi marks (Calculator wraps every operand in U+200E).
    static func visible(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            !(0x200E...0x200F).contains($0.value) && !(0x202A...0x202E).contains($0.value)
                && !(0x2066...0x2069).contains($0.value)
        }))
    }

    /// Untitled containers whose only text is several captions, e.g. a history
    /// row holding "12×34" and "408": show the captions joined.
    static func joinedSources(_ elements: [UIElementInfo]) -> [Int: [Int]] {
        joinedSources(elements, nodes(elements))
    }

    static func joinedLabel(_ captions: [UIElementInfo]) -> String? {
        let labels = captions.compactMap(staticLabel)
        return labels.count > 1 ? String(labels.joined(separator: " ").prefix(200)) : nil
    }

    private static func joinedSources(_ elements: [UIElementInfo], _ nodes: [Node]) -> [Int: [Int]] {
        let sources = labelSources(elements, nodes)
        let claimed = Set(sources.values)
        var result = [Int: [Int]]()
        for (parent, children) in Dictionary(grouping: nodes, by: \.parent) {
            guard let parent, elements[parent].role != "AXStaticText", nonblank(elements[parent].title) == nil,
                  sources[parent] == nil else { continue }
            let captions = children.map(\.offset).filter {
                !claimed.contains($0) && staticLabel(elements[$0]) != nil
            }
            if captions.count > 1 { result[parent] = captions }
        }
        return result
    }

    private static let layout: Set<String> = [
        "AXGroup", "AXSplitGroup", "AXScrollArea", "AXLayoutArea", "AXLayoutItem", "AXTabGroup"
    ]

    private struct Node {
        let offset: Int
        let parent: Int?
        let depth: Int
    }

    // Keep the original offsets for the backend, even for unnumbered label nodes.
    private static func nodes(_ elements: [UIElementInfo]) -> [Node] {
        var stack = [Int]()
        var result = [Node]()
        for (i, e) in elements.enumerated() {
            while let last = stack.last, elements[last].depth >= e.depth { stack.removeLast() }
            if layout.contains(e.role), e.actions.isEmpty, nonblank(e.title) == nil { continue }
            result.append(Node(offset: i, parent: stack.last, depth: stack.count))
            if e.role != "AXStaticText" { stack.append(i) }
        }
        return result
    }

    static func labelSources(_ elements: [UIElementInfo]) -> [Int: Int] {
        labelSources(elements, nodes(elements))
    }

    private static func labelSources(_ elements: [UIElementInfo], _ nodes: [Node]) -> [Int: Int] {
        guard elements.contains(where: { $0.role == "AXStaticText" }) else { return [:] }
        var sources = [Int: Int]()
        let families = Dictionary(grouping: nodes, by: \.parent)
        func needsLabel(_ i: Int) -> Bool {
            elements[i].role != "AXStaticText" && nonblank(elements[i].title) == nil && sources[i] == nil
        }
        // A control's own text takes priority over a neighboring caption.
        for (parent, children) in families where children.count == 1 {
            if let parent, needsLabel(parent), staticLabel(elements[children[0].offset]) != nil {
                sources[parent] = children[0].offset
            }
        }
        for siblings in families.values {
            for (i, node) in siblings.enumerated() where staticLabel(elements[node.offset]) != nil {
                for j in [i + 1, i - 1] where siblings.indices.contains(j) && needsLabel(siblings[j].offset) {
                    sources[siblings[j].offset] = node.offset
                    break
                }
            }
        }
        return sources
    }

    private struct Row {
        let element: UIElementInfo
        let depth: Int
        let title: String?
        let value: String?
        let url: String?

        var prefix: String {
            String(repeating: "  ", count: min(12, depth)) + "[\(element.index)] \(element.role)"
        }

        var selection: String? {
            let e = element
            guard e.focused, !e.isSecure else { return nil }
            if let range = e.selectionRange, range.length == 0 { return "caret=\(range.location)" }
            guard let text = e.selectedText, !text.isEmpty else { return nil }
            return "selected=" + String(text.prefix(60)).debugDescription
        }

        var line: String {
            let e = element
            var text = prefix
            var fields = [title, e.desc == title ? nil : e.desc, e.identifier, value]
            if let url {
                let label = title ?? url
                let caption = label.prefix(100).split(whereSeparator: \.isNewline).joined(separator: " ")
                let target = url.split(whereSeparator: \.isNewline).joined(separator: "")
                text += " [\(caption)](\(target))"
                fields = [e.desc == label ? nil : e.desc, e.identifier]
            }
            for case let field? in fields where !field.isEmpty {
                text += " " + String(field.prefix(100)).debugDescription
            }
            if e.focused { text += " *" }
            if let selection { text += " " + selection }
            if !e.enabled { text += " disabled" }
            return text
        }
    }

    private static func rows(_ elements: [UIElementInfo]) -> [Row] {
        let tree = nodes(elements)
        let sources = labelSources(elements, tree)
        let joined = joinedSources(elements, tree).mapValues { joinedLabel($0.map { elements[$0] }) }
        return tree.compactMap { node in
            let e = elements[node.offset]
            guard e.role != "AXStaticText" else { return nil }
            let adjacent = sources[node.offset].flatMap { staticLabel(elements[$0]) } ?? joined[node.offset] ?? nil
            let title = displayLabel(e, adjacent: adjacent)
            let value = e.isSecure ? nil : e.value
            let url = e.role == "AXLink" ? nonblank(e.url) ?? nonblank(value) : nil
            return Row(element: e, depth: node.depth, title: title, value: value, url: url)
        }
    }

    private static func full(_ rows: [Row]) -> [String] {
        var lines = [String]()
        var i = 0
        while i < rows.count {
            let first = rows[i]
            var end = i + 1
            if first.title == nil, first.selection == nil {
                while end < rows.count, rows[end].depth == first.depth,
                      rows[end].element.role == first.element.role, rows[end].title == nil, rows[end].selection == nil {
                    end += 1
                }
            }
            if end - i >= 5 {
                lines.append("\(first.prefix) …×\(end - i)")
            } else {
                lines += rows[i..<end].map(\.line)
            }
            i = end
        }
        return lines
    }

    private struct Key: Hashable {
        let role: String
        let identifier, label, value, url: String?

        init(_ row: Row, exact: Bool) {
            role = row.element.role
            identifier = nonblank(row.element.identifier)
            label = identifier == nil ? row.title : nil
            value = exact ? row.value : nil
            url = exact ? row.url : nil
        }
    }

    private static func delta(_ old: [Row], _ new: [Row]) -> [String]? {
        var used = Array(repeating: false, count: old.count)
        var matches = [Int?](repeating: nil, count: new.count)
        // Match unchanged duplicates first, then pair remaining controls in traversal order.
        for exact in [true, false] {
            var buckets = Dictionary(grouping: old.indices.reversed().filter { !used[$0] }) {
                Key(old[$0], exact: exact)
            }
            for i in new.indices where matches[i] == nil {
                if let j = buckets[Key(new[i], exact: exact)]?.popLast() {
                    matches[i] = j
                    used[j] = true
                }
            }
        }
        var changes = [String]()
        for (i, row) in new.enumerated() {
            if let j = matches[i] {
                if row.value != old[j].value || row.url != old[j].url || row.selection != old[j].selection {
                    changes.append("~ " + row.line)
                }
            } else {
                changes.append("+ " + row.line)
            }
        }
        for j in old.indices where !used[j] { changes.append("- " + old[j].line) }
        return changes.count * 5 > max(old.count, new.count) * 2 ? nil : changes
    }
}
