import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Geometry

/// Keep AX handles off the main actor. Only observer installation needs the main run loop.
public actor LiveAXBackend: AXBackend {
    private struct Snapshot {
        let state: AppState
        let window: AXUIElement?
        let handles: [AXUIElement]
        let labels: [Int: AXUIElement]
    }
    private var snapshot: Snapshot?
    private var lastSelection: (ref: ElementRef, range: NSRange)?
    private var version = UInt64.random(in: 1 ... (1 << 52))
    private var windowID = UInt64.random(in: 1 ... (1 << 52))
    private let writer: any AXAttributeWriter
    private let idleTimeout: Duration
    private let injectedTree: (@Sendable (AppSummary, Int) throws -> AppState)?
    private var assertions: [pid_t: AXEnablementAssertion] = [:]
    private var closed = false

    public init(attributeWriter: (any AXAttributeWriter)? = nil) {
        writer = attributeWriter ?? SystemAXAttributeWriter()
        idleTimeout = .seconds(60)
        injectedTree = nil
        // AX applies a system-wide element's timeout to this client's subsequent requests.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.15)
    }

    init(attributeWriter: any AXAttributeWriter, idleTimeout: Duration = .seconds(60),
         readTree: @escaping @Sendable (AppSummary, Int) throws -> AppState) {
        writer = attributeWriter
        self.idleTimeout = idleTimeout
        injectedTree = readTree
    }

    public func close() async {
        closed = true
        snapshot = nil
        assertions.removeAll()
    }

    public func secureInputEnabled() async -> Bool { IsSecureEventInputEnabled() }

    public func isFrontmost(pid: pid_t) async -> Bool {
        NSRunningApplication(processIdentifier: pid)?.isActive == true
    }

    public func isFocused(_ ref: ElementRef, pid: pid_t) async throws -> Bool {
        touch(pid)
        let (node, _) = try lookup(ref, pid: pid)
        return try hasFocus(node, pid: pid)
    }

    private func hasFocus(_ node: AXUIElement, pid: pid_t) throws -> Bool {
        if let current = try focused(kAXFocusedUIElementAttribute, pid: pid) {
            return CFEqual(current, node)
        }
        return try attributes(node, [kAXFocusedAttribute])[0] as? Bool == true
    }

    private func touch(_ pid: pid_t) {
        assertions[pid]?.lastUse = .now
    }

    // Keep just one sleeper per pid. Probes only advance lastUse.
    private func armExpiry(_ pid: pid_t) {
        guard let entry = assertions[pid] else { return }
        let deadline = entry.lastUse.advanced(by: idleTimeout)
        entry.timer = Task { [weak self] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            await self?.expire(pid)
        }
    }

    private func expire(_ pid: pid_t) {
        guard !Task.isCancelled, let entry = assertions[pid] else { return }
        if entry.lastUse.duration(to: .now) >= idleTimeout {
            assertions[pid] = nil
        } else {
            armExpiry(pid)
        }
    }

    public nonisolated func listApps() -> [AppSummary] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard app.activationPolicy == .regular, !app.isTerminated else { return nil }
            return AppSummary(pid: app.processIdentifier, bundleID: app.bundleIdentifier,
                              name: app.localizedName ?? app.bundleIdentifier ?? String(app.processIdentifier),
                              isActive: app.isActive && !app.isHidden)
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
        kAXEnabledAttribute, kAXFocusedAttribute, "AXHidden", kAXMinimizedAttribute, kAXURLAttribute,
        kAXSelectedTextRangeAttribute, kAXSelectedTextAttribute
    ]
    private static let editable: Set<String> = [
        "AXTextArea", "AXTextField", "AXSecureTextField", "AXComboBox", "AXSlider", "AXPopUpButton", "AXCheckBox",
        "AXRadioButton", "AXButton", "AXLink", "AXMenuButton", "AXIncrementor", "AXTab"
    ]

    private func frame(_ fields: [AnyObject]) -> CGRect {
        var origin = CGPoint.zero, size = CGSize.zero
        guard CFGetTypeID(fields[6]) == AXValueGetTypeID(), CFGetTypeID(fields[7]) == AXValueGetTypeID(),
              AXValueGetValue(fields[6] as! AXValue, .cgPoint, &origin),
              AXValueGetValue(fields[7] as! AXValue, .cgSize, &size) else { return .zero }
        return CGRect(origin: origin, size: size)
    }

    private func selectionRange(_ value: AnyObject) -> NSRange? {
        var range = CFRange()
        guard CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    private func info(_ fields: [AnyObject], at index: Int, actions: [String], depth: Int = 0) -> UIElementInfo {
        let subrole = fields[1] as? String
        let secure = subrole == "AXSecureTextField" || fields[0] as? String == "AXSecureTextField"
        let value = secure ? nil : (fields[3] as? String ?? (fields[3] as? NSNumber)?.stringValue)
        return UIElementInfo(index: index, role: fields[0] as? String ?? "", subrole: subrole,
            title: fields[2] as? String, value: value.map { String($0.prefix(160)) },
            desc: fields[4] as? String, identifier: fields[5] as? String, frame: frame(fields),
            enabled: fields[8] as? Bool ?? true, focused: fields[9] as? Bool ?? false, actions: actions, depth: depth,
            url: (fields[12] as? URL)?.absoluteString ?? fields[12] as? String,
            selectedText: fields[14] as? String, selectionRange: selectionRange(fields[13]))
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
            if role == "AXStaticText" {
                if selector == nil { element = info(values, at: -1, actions: [], depth: depth) }
            } else if let selector {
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
        let childrenValue = values[Self.fields.count + 1]
        if let children = values[Self.fields.count] as? [AXUIElement] ?? childrenValue as? [AXUIElement] {
            return (title, element, nextClip, children)
        }
        var error = AXError.success
        if CFGetTypeID(childrenValue) == AXValueGetTypeID(),
           AXValueGetValue(childrenValue as! AXValue, .axError, &error),
           error != .attributeUnsupported && error != .noValue {
            return (title, element, nextClip, nil)
        }
        return (title, element, nextClip, [])
    }

    public func read(_ app: AppSummary, maxElements: Int) async throws -> AppState {
        try Task.checkCancellation()
        guard !closed else { throw CUAError.failure("CUA 已关闭") }
        guard injectedTree != nil || AXIsProcessTrusted() else { throw CUAError.failure("未授予辅助功能权限") }
        let start = ContinuousClock.now
        let pid = app.pid
        let identity = writer.identity(pid: pid)
        if assertions[pid]?.identity != identity {
            assertions[pid] = nil
            if snapshot?.state.pid == pid { snapshot = nil }
            if let identity {
                let entry = AXEnablementAssertion(pid: pid, identity: identity, writer: writer)
                assertions[pid] = entry
                armExpiry(pid)
            }
        }
        touch(pid)
        defer { touch(pid) }
        while true {
            let state = try injectedTree?(app, maxElements) ?? readTree(app, maxElements: maxElements, start: start)
            guard state.elements.count <= 2, maxElements > 2,
                  let until = assertions[pid]?.warmupDeadline, ContinuousClock.now < until else {
                assertions[pid]?.warmupDeadline = nil
                return state
            }
            try await Task.sleep(until: min(until, .now + .milliseconds(50)), clock: .continuous)
            guard !closed, writer.identity(pid: pid) == identity else { throw CUAError.stale }
        }
    }

    private func readTree(_ app: AppSummary, maxElements: Int, start: ContinuousClock.Instant) throws -> AppState {
        let root = try window(app.pid)
        let displays = try DisplayLayout.current().displays
        var title: String?
        var windowFrame: CGRect?
        var elements = [UIElementInfo]()
        var handles = [AXUIElement]()
        var outline = [UIElementInfo]()
        var sources = [AXUIElement]()
        var stack: [(AXUIElement, CGRect?, Int)] = root.map { [($0, nil, 0)] } ?? []
        var visited = Set<AXUIElement>()
        var incomplete = false
        while let (node, clip, depth) = stack.popLast() {
            try Task.checkCancellation()
            guard visited.count < 3000, elements.count < maxElements else { incomplete = true; break }
            guard visited.insert(node).inserted else { continue }
            let item = try inspect(node, root: visited.count == 1, clip: clip, displays: displays,
                                   selector: nil, index: handles.count, depth: depth)
            if visited.count == 1 {
                title = item.title
                // inspect already excludes hidden, minimized and off-screen roots.
                windowFrame = item.clip
            }
            if let element = item.element {
                outline.append(element)
                sources.append(node)
            }
            let numbered = (item.element?.index ?? -1) >= 0
            if numbered, let element = item.element {
                elements.append(element)
                handles.append(node)
            }
            guard let children = item.children else { incomplete = true; continue }
            let childDepth = numbered ? depth + 1 : depth
            for child in children.reversed() { stack.append((child, item.clip, childDepth)) }
        }
        var labels = [Int: AXUIElement]()
        for (target, source) in Outline.labelSources(outline) {
            let index = outline[target].index
            guard elements.indices.contains(index), let label = Outline.staticLabel(outline[source]) else { continue }
            elements[index].title = label
            labels[index] = sources[source]
        }
        // Stable only while numbered handles still denote the same controls in the same window.
        // Expanding a capped read leaves all previously issued indices valid.
        let sameMapping = snapshot.map { old in
            old.state.pid == app.pid && old.window == root && old.handles.count <= handles.count &&
            zip(old.handles, handles).allSatisfy { CFEqual($0, $1) } &&
            zip(old.state.elements, elements).allSatisfy { a, b in
                a.role == b.role && a.subrole == b.subrole && a.identifier == b.identifier &&
                a.title == b.title && a.desc == b.desc && a.url == b.url
            }
        } ?? false
        if !sameMapping { version &+= 1 }
        if snapshot?.state.pid != app.pid || snapshot?.window != root { windowID &+= 1 }
        let number = root.flatMap(WindowChoice.number)
        let state = AppState(app: app, windowTitle: title, stateVersion: version, elements: elements,
                             readMs: start.duration(to: .now).millisecondsDouble, truncated: incomplete,
                             windowID: windowID, windowNumber: number, windowFrame: windowFrame,
                             windowVisible: windowFrame != nil,
                             displayFrames: displays.map(\.frame))
        snapshot = Snapshot(state: state, window: root, handles: handles, labels: labels)
        return state
    }

    private func currentInfo(_ fields: [AnyObject], prior: UIElementInfo) throws -> UIElementInfo {
        var current = info(fields, at: prior.index, actions: prior.actions, depth: prior.depth)
        if let label = snapshot?.labels[prior.index],
           current.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            current.title = try Outline.staticLabel(info(attributes(label, Self.fields), at: -1, actions: []))
        }
        return current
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
        touch(pid)
        do {
            switch e {
            case .none: return true
            case .focused(let selector):
                guard let node = try focused(kAXFocusedUIElementAttribute, pid: pid) else { return nil }
                let candidate = try info(attributes(node, Self.fields), at: -1, actions: [])
                if selector.matches(candidate) { return true }
                return selector.titleContains == nil ? false : nil
            case .windowTitleContains(let part):
                guard let root = try focused(kAXFocusedWindowAttribute, pid: pid) else { return nil }
                let title = try attributes(root, [kAXTitleAttribute])[0] as? String
                return title?.localizedCaseInsensitiveContains(part)
            case .valueEquals(let selector, let text), .selectedTextEquals(let selector, let text):
                let values: [AnyObject]
                let current: UIElementInfo
                if selector.focused == true {
                    guard let node = try focused(kAXFocusedUIElementAttribute, pid: pid) else { return nil }
                    values = try attributes(node, Self.fields)
                    current = info(values, at: -1, actions: [])
                } else {
                    guard let hint else { return nil }
                    let (node, prior) = try lookup(hint, pid: pid)
                    guard !prior.isSecure else { return nil }
                    values = try attributes(node, Self.fields)
                    current = try currentInfo(values, prior: prior)
                }
                let selected: Bool
                if case .selectedTextEquals = e { selected = true } else { selected = false }
                guard !current.isSecure, selector.matches(current),
                      values[10] as? Bool != true else { return nil }
                let full = values[selected ? 14 : 3]
                if selected, text.isEmpty, current.selectionRange?.length == 0 { return true }
                guard let value = full as? String ?? (full as? NSNumber)?.stringValue else { return nil }
                return selected ? TextSelection.equals(value, text) : value == text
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
        // A negative title match may miss a static label paired only by the full walk.
        return truncated || selector.titleContains != nil ? nil : false
    }

    public func canReuse(_ ref: ElementRef, after hint: ElementRef, pid: pid_t) async throws -> Bool {
        touch(pid)
        guard let snapshot, let root = snapshot.window, try window(pid) == root else { return false }
        for candidate in Set([hint, ref]) {
            guard let (node, old) = try? lookup(candidate, pid: pid),
                  let fields = try? attributes(node, Self.fields + [kAXWindowAttribute]),
                  CFEqual(fields[Self.fields.count], root), fields[10] as? Bool != true else { return false }
            guard let now = try? currentInfo(fields, prior: old) else { return false }
            guard old.role == now.role, old.subrole == now.subrole, old.identifier == now.identifier,
                  old.title == now.title, old.desc == now.desc, old.url == now.url else { return false }
            // dispatch performs the final value/frame check against this snapshot.
            if candidate == ref && (now.enabled != old.enabled || now.frame != old.frame || now.value != old.value) {
                return false
            }
        }
        return true
    }

    public func hitTest(_ point: CGPoint, pid: pid_t) throws -> UIElementInfo? {
        touch(pid)
        let hit = try InputEvents.hitTest(point, pid: pid)
        if let snapshot, snapshot.state.pid == pid,
           let index = snapshot.handles.firstIndex(where: { CFEqual($0, hit) }) {
            let old = snapshot.state.elements[index]
            let current = try currentInfo(attributes(hit, Self.fields), prior: old)
            guard old == current else { throw CUAError.stale }
            return current
        }
        return try info(attributes(hit, Self.fields), at: -1, actions: actionNames(hit))
    }

    public func textEquals(_ ref: ElementRef, pid: pid_t, text: String, selected: Bool) throws -> Bool {
        touch(pid)
        let (node, e) = try lookup(ref, pid: pid)
        guard !e.isSecure else { return false }
        let key = selected ? kAXSelectedTextAttribute : kAXValueAttribute
        let values = try attributes(node, [key, kAXRoleAttribute, kAXSubroleAttribute, kAXSelectedTextRangeAttribute])
        guard values[1] as? String != "AXSecureTextField", values[2] as? String != "AXSecureTextField" else { return false }
        if selected, text.isEmpty, selectionRange(values[3])?.length == 0 { return true }
        let value = values[0] as? String ?? (values[0] as? NSNumber)?.stringValue
        return selected ? TextSelection.equals(value, text) : value == text
    }

    public func selectionMatches(_ ref: ElementRef, pid: pid_t, text: String) async throws -> Bool {
        try await verifiedSelection(ref, pid: pid, text: text) != nil
    }

    public func verifiedSelection(_ ref: ElementRef, pid: pid_t, text: String) async throws -> String? {
        touch(pid)
        let (node, prior) = try lookup(ref, pid: pid)
        guard !prior.isSecure, let expected = lastSelection, expected.ref == ref else { throw CUAError.stale }
        let values = try attributes(node, [kAXSelectedTextRangeAttribute, kAXSelectedTextAttribute,
                                           kAXRoleAttribute, kAXSubroleAttribute])
        guard values[2] as? String == prior.role, values[3] as? String == prior.subrole else { throw CUAError.stale }
        guard selectionRange(values[0]) == expected.range else { return nil }
        // Some AX implementations return no value for a zero-length selection.
        let actual = values[1] as? String ?? ""
        return TextSelection.equals(actual, text) ? actual : nil
    }

    // The only cross-actor use of these immutable CF handles is notification registration.
    private struct ObserverTargets: @unchecked Sendable { let nodes: [AXUIElement] }

    public func observe(pid: pid_t, ref: ElementRef?, notify: @escaping @Sendable () -> Void)
        async -> @Sendable () async -> Void {
        touch(pid)
        let target = ref.flatMap { try? lookup($0, pid: pid).0 }
        let targets = ObserverTargets(nodes: [snapshot?.window, target].compactMap { $0 })
        let subscription = await MainActor.run {
            AXObservation(pid: pid, elements: targets.nodes, notify: notify)
        }
        return { await subscription.stop() }
    }

    public func dispatch(_ action: CUAAction, pid: pid_t) throws {
        try Task.checkCancellation()
        touch(pid)
        guard let snapshot, snapshot.state.pid == pid else { throw CUAError.stale }
        func validated(_ ref: ElementRef, fields: [AnyObject]? = nil) throws -> AXUIElement {
            let (node, prior) = try lookup(ref, pid: pid)
            let now = try currentInfo(fields ?? attributes(node, Self.fields), prior: prior)
            if case .setValue = action { try now.requireWritableValue() }
            guard now.enabled, now.role == prior.role, now.identifier == prior.identifier,
                  now.subrole == prior.subrole, now.url == prior.url,
                  now.label == prior.label, now.frame == prior.frame, now.value == prior.value else {
                throw CUAError.stale
            }
            return node
        }
        switch action {
        case .typeText, .pressKey, .typeTextAt, .pressKeyAt:
            let prior: UIElementInfo?
            if case .ref(let ref) = action.keyboardTarget {
                prior = try lookup(ref, pid: pid).1
            } else {
                prior = snapshot.state.elements.first(where: \.focused)
            }
            let focusChanged = CUAError.failure("键盘输入焦点已变化，请重新确认目标")
            if action.keyboardTarget != nil, prior == nil { throw focusChanged }
            var first = true
            try InputEvents.postKeyboard(action, pid: pid, windowReady: {
                guard let current = try window(pid) else { return false }
                guard current == snapshot.window else { throw focusChanged }
                if let prior {
                    let node = snapshot.handles[prior.index]
                    guard try hasFocus(node, pid: pid) else { throw focusChanged }
                    if first {
                        let now = try currentInfo(attributes(node, Self.fields), prior: prior)
                        try InputEvents.checkKeyboardFocus(now, prior: prior, target: action.keyboardTarget)
                    }
                }
                first = false
                return true
            })
            return
        default:
            guard try window(pid) == snapshot.window else { throw CUAError.stale }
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
        case .selectText(.ref(let ref), let text, let occurrence, let before, let after):
            let (node, prior) = try lookup(ref, pid: pid)
            guard !prior.isSecure else { throw CUAError.failure("安全文本框禁止选取文本") }
            let fields = try attributes(node, Self.fields)
            _ = try validated(ref, fields: fields)
            if prior.focused {
                guard fields[9] as? Bool == true, try hasFocus(node, pid: pid)
                else { throw CUAError.stale }
            }
            guard let value = fields[3] as? String else { throw CUAError.failure("无法读取文本元素的 AXValue") }
            let range = try TextSelection.range(in: value, text: text, occurrence: occurrence, before: before, after: after)
            var cfRange = CFRange(location: range.location, length: range.length)
            guard let selection = AXValueCreate(.cfRange, &cfRange) else { throw CUAError.failure("无法创建选区") }
            try Task.checkCancellation()
            try check(AXUIElementSetAttributeValue(node, kAXSelectedTextRangeAttribute as CFString, selection),
                      "AXSelectedTextRange")
            lastSelection = (ref, range)
        case .focus(.ref(let ref)):
            try check(AXUIElementSetAttributeValue(try validated(ref), kAXFocusedAttribute as CFString,
                                                   kCFBooleanTrue), "AXFocus")
        case .press, .setValue, .focus, .selectText: throw CUAError.failure("需要已解析的元素编号")
        default: try InputEvents.postPointer(action, pid: pid)
        }
    }
}
