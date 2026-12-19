import AppKit
import ApplicationServices
import Geometry

/// Keep AX handles off the main actor. Only observer installation needs the main run loop.
public actor LiveAXBackend: AXBackend {
    private struct Snapshot {
        let state: AppState
        let window: AXUIElement?
        let handles: [AXUIElement]
    }
    private var snapshot: Snapshot?
    private var version = UInt64.random(in: 1 ... (1 << 52))

    public init() {
        // AX applies a system-wide element's timeout to this client's subsequent requests.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.15)
    }

    public nonisolated func listApps() -> [AppSummary] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, !app.isTerminated else { return nil }
            return AppSummary(pid: app.processIdentifier, bundleID: app.bundleIdentifier,
                              name: app.localizedName ?? app.bundleIdentifier ?? String(app.processIdentifier))
        }
    }

    private func check(_ error: AXError, _ operation: String) throws {
        switch error {
        case .success: break
        case .invalidUIElement: throw CUAError.stale
        case .apiDisabled: throw CUAError.failure("请在系统设置的隐私与安全性中开启辅助功能权限")
        default: throw CUAError.failure("\(operation) AXError \(error.rawValue)")
        }
    }

    private func attributes(_ node: AXUIElement, _ keys: [String]) throws -> [AnyObject] {
        var result: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(node, keys as CFArray, [], &result)
        try check(status, "读取属性")
        guard let values = result as? [AnyObject], values.count == keys.count else {
            throw CUAError.failure("AX 属性数量不匹配")
        }
        return values
    }

    private func window(_ pid: pid_t) throws -> AXUIElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.15)
        let values = try attributes(app, [kAXFocusedWindowAttribute, kAXMainWindowAttribute])
        for value in values where CFGetTypeID(value) == AXUIElementGetTypeID() {
            return (value as! AXUIElement)
        }
        return nil
    }

    private static let fields = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXValueAttribute,
        kAXDescriptionAttribute, kAXIdentifierAttribute, kAXPositionAttribute, kAXSizeAttribute,
        kAXEnabledAttribute, kAXFocusedAttribute, "AXHidden", kAXMinimizedAttribute
    ]
    private static let editable: Set<String> = [
        "AXTextArea", "AXTextField", "AXComboBox", "AXSlider", "AXPopUpButton", "AXCheckBox",
        "AXRadioButton", "AXButton", "AXLink", "AXMenuButton", "AXIncrementor", "AXTab"
    ]

    private func frame(_ fields: [AnyObject]) -> CGRect {
        var origin = CGPoint.zero, size = CGSize.zero
        guard CFGetTypeID(fields[6]) == AXValueGetTypeID(), CFGetTypeID(fields[7]) == AXValueGetTypeID(),
              AXValueGetValue(fields[6] as! AXValue, .cgPoint, &origin),
              AXValueGetValue(fields[7] as! AXValue, .cgSize, &size) else { return .zero }
        return CGRect(origin: origin, size: size)
    }

    private func info(_ fields: [AnyObject], at index: Int, actions: [String], depth: Int = 0) -> UIElementInfo {
        let subrole = fields[1] as? String
        let secure = subrole == "AXSecureTextField"
        let value = secure ? nil : (fields[3] as? String ?? (fields[3] as? NSNumber)?.stringValue)
        return UIElementInfo(index: index, role: fields[0] as? String ?? "", subrole: subrole,
            title: fields[2] as? String, value: value.map { String($0.prefix(160)) },
            desc: fields[4] as? String, identifier: fields[5] as? String, frame: frame(fields),
            enabled: fields[8] as? Bool ?? true, focused: fields[9] as? Bool ?? false, actions: actions, depth: depth)
    }

    private func actionNames(_ node: AXUIElement) throws -> [String] {
        var result: CFArray?
        let status = AXUIElementCopyActionNames(node, &result)
        if status == .cannotComplete { try check(status, "读取动作") }
        return result as? [String] ?? []
    }

    private static let treeFields = fields + [kAXVisibleChildrenAttribute, kAXChildrenAttribute]

    /// Share visibility, clipping and child selection between the numbered DFS
    /// and the bounded probe. A failed children read is not evidence of absence.
    private func inspect(_ node: AXUIElement, root: Bool, clip: CGRect?, displays: [DisplayInfo],
                         selector: UISelector?, index: Int, depth: Int) throws
        -> (title: String?, element: UIElementInfo?, clip: CGRect?, children: [AXUIElement]?) {
        let values = try attributes(node, Self.treeFields)
        let title = values[2] as? String
        if values[10] as? Bool == true || values[11] as? Bool == true { return (title, nil, clip, []) }
        let role = values[0] as? String ?? ""
        let rect = frame(values)
        let visible = !rect.isEmpty && (clip?.intersects(rect) ?? true)
            && displays.contains { $0.frame.intersects(rect) }
        var element: UIElementInfo?
        if visible, !root, !role.isEmpty {
            if let selector {
                let candidate = info(values, at: index, actions: [])
                if selector.matches(candidate) {
                    if Self.editable.contains(role) || candidate.focused {
                        element = candidate
                    } else if try !actionNames(node).isEmpty {
                        element = candidate
                    }
                }
            } else {
                let actions = try actionNames(node)
                if !actions.isEmpty || Self.editable.contains(role) || values[9] as? Bool == true {
                    element = info(values, at: index, actions: actions, depth: depth)
                }
            }
        }
        var nextClip = clip
        if !rect.isEmpty && (root || role == "AXScrollArea") {
            guard visible else { return (title, element, clip, []) }
            nextClip = clip?.intersection(rect) ?? rect
        }
        if let children = values[12] as? [AXUIElement] ?? values[13] as? [AXUIElement] {
            return (title, element, nextClip, children)
        }
        var error = AXError.success
        if CFGetTypeID(values[13]) == AXValueGetTypeID(),
           AXValueGetValue(values[13] as! AXValue, .axError, &error),
           error != .attributeUnsupported && error != .noValue {
            return (title, element, nextClip, nil)
        }
        return (title, element, nextClip, [])
    }

    public func read(_ app: AppSummary, maxElements: Int) throws -> AppState {
        let start = ContinuousClock.now
        guard AXIsProcessTrusted() else { throw CUAError.failure("未授予辅助功能权限") }
        let root = try window(app.pid)
        let displays = try DisplayLayout.current().displays
        var title: String?
        var elements = [UIElementInfo]()
        var handles = [AXUIElement]()
        var stack: [(AXUIElement, CGRect?, Int)] = root.map { [($0, nil, 0)] } ?? []
        var visited = Set<AXUIElement>()
        var incomplete = false
        while let (node, clip, depth) = stack.popLast() {
            try Task.checkCancellation()
            guard visited.count < 3000, elements.count < maxElements else { incomplete = true; break }
            guard visited.insert(node).inserted else { continue }
            let item = try inspect(node, root: visited.count == 1, clip: clip, displays: displays,
                                   selector: nil, index: handles.count, depth: depth)
            if visited.count == 1 { title = item.title }
            if let element = item.element {
                elements.append(element)
                handles.append(node)
            }
            guard let children = item.children else { incomplete = true; continue }
            let childDepth = item.element == nil ? depth : depth + 1
            for child in children.reversed() { stack.append((child, item.clip, childDepth)) }
        }
        // Stable only while numbered handles still denote the same controls in the same window.
        // Expanding a capped read leaves all previously issued indices valid.
        let sameMapping = snapshot.map { old in
            old.state.pid == app.pid && old.window == root && old.handles.count <= handles.count &&
            zip(old.handles, handles).allSatisfy { CFEqual($0, $1) } &&
            zip(old.state.elements, elements).allSatisfy { a, b in
                a.role == b.role && a.identifier == b.identifier && a.title == b.title && a.desc == b.desc
            }
        } ?? false
        if !sameMapping { version &+= 1 }
        let state = AppState(app: app, windowTitle: title, stateVersion: version, elements: elements,
                             readMs: start.duration(to: .now).millisecondsDouble, truncated: incomplete)
        snapshot = Snapshot(state: state, window: root, handles: handles)
        return state
    }

    private func lookup(_ ref: ElementRef, pid: pid_t) throws -> (AXUIElement, UIElementInfo) {
        guard let snapshot, snapshot.state.pid == pid, snapshot.state.stateVersion == ref.stateVersion,
              snapshot.handles.indices.contains(ref.index) else { throw CUAError.stale }
        return (snapshot.handles[ref.index], snapshot.state.elements[ref.index])
    }

    private func focused(_ attribute: String, pid: pid_t) throws -> AXUIElement? {
        let value = try attributes(AXUIElementCreateApplication(pid), [attribute])[0]
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    public func probe(_ e: Expectation, pid: pid_t, hint: ElementRef?) async throws -> Bool? {
        try Task.checkCancellation()
        do {
            switch e {
            case .none: return true
            case .focused(let selector):
                guard let node = try focused(kAXFocusedUIElementAttribute, pid: pid) else { return nil }
                return try selector.matches(info(attributes(node, Self.fields), at: -1, actions: []))
            case .windowTitleContains(let part):
                guard let root = try focused(kAXFocusedWindowAttribute, pid: pid) else { return nil }
                let title = try attributes(root, [kAXTitleAttribute])[0] as? String
                return title?.localizedCaseInsensitiveContains(part)
            case .valueEquals(let selector, let text), .selectedTextEquals(let selector, let text):
                guard let hint else { return nil }
                let (node, prior) = try lookup(hint, pid: pid)
                guard prior.subrole != "AXSecureTextField" else { return nil }
                let selected: Bool
                if case .selectedTextEquals = e { selected = true } else { selected = false }
                let fields = selected ? Self.fields + [kAXSelectedTextAttribute] : Self.fields
                let values = try attributes(node, fields)
                let current = info(values, at: hint.index, actions: [])
                guard current.subrole != "AXSecureTextField", selector.matches(current),
                      values[10] as? Bool != true else { return nil }
                let full = values[selected ? Self.fields.count : 3]
                guard let value = full as? String ?? (full as? NSNumber)?.stringValue else { return nil }
                return value == text
            case .exists(let selector), .gone(let selector):
                guard let root = try focused(kAXFocusedWindowAttribute, pid: pid) else { return nil }
                guard let found = try search(root, selector: selector) else { return nil }
                if case .gone = e { return !found }
                return found
            }
        } catch CUAError.stale {
            // A disappearing hint says nothing about the selector's new location.
            return nil
        }
    }

    /// Bound both the queue and the number of AX node reads. A match is
    /// conclusive even when this level has more children than fit in the queue.
    private func search(_ root: AXUIElement, selector: UISelector) throws -> Bool? {
        let displays = try DisplayLayout.current().displays
        var queue: [(AXUIElement, CGRect?)] = [(root, nil)]
        var seen: Set<AXUIElement> = [root]
        var index = 0
        var truncated = false
        while index < queue.count {
            try Task.checkCancellation()
            let (node, clip) = queue[index]
            let item = try inspect(node, root: index == 0, clip: clip, displays: displays,
                                   selector: selector, index: -1, depth: 0)
            if item.element != nil { return true }
            index += 1
            guard let children = item.children else { truncated = true; continue }
            for child in children where !seen.contains(child) {
                guard queue.count < 150 else { truncated = true; break }
                seen.insert(child)
                queue.append((child, item.clip))
            }
        }
        return truncated ? nil : false
    }

    public func canReuse(_ ref: ElementRef, after hint: ElementRef, pid: pid_t) async throws -> Bool {
        guard let snapshot, let root = snapshot.window, try window(pid) == root else { return false }
        for candidate in Set([hint, ref]) {
            guard let (node, old) = try? lookup(candidate, pid: pid),
                  let fields = try? attributes(node, Self.fields + [kAXWindowAttribute]),
                  CFEqual(fields[Self.fields.count], root), fields[10] as? Bool != true else { return false }
            let now = info(fields, at: candidate.index, actions: old.actions, depth: old.depth)
            guard old.role == now.role, old.subrole == now.subrole, old.identifier == now.identifier,
                  old.title == now.title, old.desc == now.desc else { return false }
            // dispatch performs the final value/frame check against this snapshot.
            if candidate == ref && (now.enabled != old.enabled || now.frame != old.frame || now.value != old.value) {
                return false
            }
        }
        return true
    }

    public func hitTest(_ point: CGPoint, pid: pid_t) throws -> UIElementInfo? {
        let hit = try InputEvents.hitTest(point, pid: pid)
        if let snapshot, snapshot.state.pid == pid,
           let index = snapshot.handles.firstIndex(where: { CFEqual($0, hit) }) {
            let old = snapshot.state.elements[index]
            let current = try info(attributes(hit, Self.fields), at: index, actions: old.actions, depth: old.depth)
            guard old == current else { throw CUAError.stale }
            return current
        }
        return try info(attributes(hit, Self.fields), at: -1, actions: actionNames(hit))
    }

    public func textEquals(_ ref: ElementRef, pid: pid_t, text: String, selected: Bool) throws -> Bool {
        let (node, e) = try lookup(ref, pid: pid)
        guard e.subrole != "AXSecureTextField" else { return false }
        let key = selected ? kAXSelectedTextAttribute : kAXValueAttribute
        let value = try attributes(node, [key])[0]
        return (value as? String ?? (value as? NSNumber)?.stringValue) == text
    }

    // The only cross-actor use of these immutable CF handles is notification registration.
    private struct ObserverTargets: @unchecked Sendable { let nodes: [AXUIElement] }

    public func observe(pid: pid_t, ref: ElementRef?, notify: @escaping @Sendable () -> Void)
        async -> @Sendable () async -> Void {
        let target = ref.flatMap { try? lookup($0, pid: pid).0 }
        let targets = ObserverTargets(nodes: [snapshot?.window, target].compactMap { $0 })
        let subscription = await MainActor.run {
            AXObservation(pid: pid, elements: targets.nodes, notify: notify)
        }
        return { await subscription.stop() }
    }

    public func dispatch(_ action: CUAAction, pid: pid_t) throws {
        try Task.checkCancellation()
        guard let snapshot, snapshot.state.pid == pid, try window(pid) == snapshot.window else {
            throw CUAError.stale
        }
        func validated(_ ref: ElementRef) throws -> AXUIElement {
            let (node, prior) = try lookup(ref, pid: pid)
            let now = info(try attributes(node, Self.fields), at: ref.index, actions: prior.actions)
            guard now.enabled, now.role == prior.role, now.identifier == prior.identifier,
                  now.label == prior.label, now.frame == prior.frame, now.value == prior.value else {
                throw CUAError.stale
            }
            return node
        }
        switch action {
        case .press(.ref(let ref)):
            let node = try validated(ref)
            let status = AXUIElementPerformAction(node, kAXPressAction as CFString)
            if status == .actionUnsupported { throw CUAError.unsupportedPress }
            try check(status, "AXPress")
        case .axAction(let ref, let name):
            try check(AXUIElementPerformAction(try validated(ref), name as CFString), name)
        case .setValue(.ref(let ref), let value):
            try check(AXUIElementSetAttributeValue(try validated(ref), kAXValueAttribute as CFString,
                                                   value as CFString), "AXSetValue")
        case .focus(.ref(let ref)):
            try check(AXUIElementSetAttributeValue(try validated(ref), kAXFocusedAttribute as CFString,
                                                   kCFBooleanTrue), "AXFocus")
        case .press, .setValue, .focus: throw CUAError.failure("需要已解析的元素编号")
        case .typeText, .pressKey:
            if let focused = snapshot.state.elements.first(where: \.focused) {
                let expected = try validated(snapshot.state.ref(focused.index))
                let current = try attributes(AXUIElementCreateApplication(pid), [kAXFocusedUIElementAttribute])[0]
                guard CFEqual(current, expected) else { throw CUAError.stale }
            }
            try InputEvents.post(action, pid: pid)
        default: try InputEvents.post(action, pid: pid)
        }
    }
}
