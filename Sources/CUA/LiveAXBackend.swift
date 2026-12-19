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
        let keys = Self.fields + [kAXVisibleChildrenAttribute, kAXChildrenAttribute]
        while let (node, clip, depth) = stack.popLast() {
            try Task.checkCancellation()
            guard visited.count < 3000, elements.count < maxElements else { incomplete = true; break }
            guard visited.insert(node).inserted else { continue }
            let values = try attributes(node, keys)
            let role = values[0] as? String ?? ""
            if visited.count == 1 { title = values[2] as? String }
            if values[10] as? Bool == true || values[11] as? Bool == true { continue }
            let rect = frame(values)
            let visible = !rect.isEmpty && (clip?.intersects(rect) ?? true)
                && displays.contains { $0.frame.intersects(rect) }
            var childDepth = depth
            if visible, visited.count != 1, !role.isEmpty {
                let actions = try actionNames(node)
                if !actions.isEmpty || Self.editable.contains(role) || values[9] as? Bool == true {
                    elements.append(info(values, at: handles.count, actions: actions, depth: depth))
                    handles.append(node)
                    childDepth += 1
                }
            }
            var nextClip = clip
            if !rect.isEmpty && (visited.count == 1 || role == "AXScrollArea") {
                guard visible else { continue }
                nextClip = clip?.intersection(rect) ?? rect
            }
            let children = values[12] as? [AXUIElement] ?? values[13] as? [AXUIElement] ?? []
            for child in children.reversed() { stack.append((child, nextClip, childDepth)) }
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
