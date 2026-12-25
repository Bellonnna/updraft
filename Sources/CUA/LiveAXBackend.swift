import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Geometry
import UpdraftCore

/// Keep AX handles off the main actor. Only observer installation needs the main run loop.
public actor LiveAXBackend: AXBackend {
    private struct Snapshot {
        let state: AppState
        let process: AXProcessIdentity?
        let window: AXUIElement?
        let handles: [AXUIElement]
        let labels: [Int: AXUIElement]
        var joined: [Int: [AXUIElement]] = [:]
    }
    private var snapshot: Snapshot?
    private var history = ElementHistory<AXUIElement>()
    private var lastSelection: (ref: ElementRef, range: NSRange)?
    private var verifyingText = Set<pid_t>()
    private var windowID = UInt64.random(in: 1 ... (1 << 52))
    private let writer: any AXAttributeWriter
    private let idleTimeout: Duration
    private let warmupTimeout: Duration
    private let foregroundReadTimeout: Duration
    private let injectedTree: (@Sendable (AppSummary, Int) throws -> AppState)?
    private let webWindow: @Sendable (pid_t, CGWindowID) -> WebWindow?
    private let isActive: @Sendable (pid_t) -> Bool?
    private var assertions: [pid_t: AXEnablementAssertion] = [:]
    private var closed = false

    public init(attributeWriter: (any AXAttributeWriter)? = nil) {
        writer = attributeWriter ?? SystemAXAttributeWriter()
        idleTimeout = .seconds(60)
        warmupTimeout = .milliseconds(600)
        foregroundReadTimeout = .milliseconds(4000)
        injectedTree = nil
        webWindow = WebWindow.live
        isActive = { NSRunningApplication(processIdentifier: $0)?.isActive }
        // AX applies a system-wide element's timeout to this client's subsequent requests.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.15)
    }

    init(attributeWriter: any AXAttributeWriter, idleTimeout: Duration = .seconds(60),
         warmupTimeout: Duration = .milliseconds(600),
         foregroundReadTimeout: Duration = .milliseconds(2500),
         webWindow: @escaping @Sendable (pid_t, CGWindowID) -> WebWindow? = { _, _ in nil },
         isActive: @escaping @Sendable (pid_t) -> Bool? = { _ in nil },
         readTree: @escaping @Sendable (AppSummary, Int) throws -> AppState) {
        writer = attributeWriter
        self.idleTimeout = idleTimeout
        self.warmupTimeout = warmupTimeout
        self.foregroundReadTimeout = foregroundReadTimeout
        injectedTree = readTree
        self.webWindow = webWindow
        self.isActive = isActive
    }

    public func release() async {
        snapshot = nil
        history = ElementHistory()
        assertions.removeAll()   // ends AX enablement in other apps; re-asserted on the next read
    }

    public func close() async {
        closed = true
        snapshot = nil
        history = ElementHistory()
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

    private static func selectionRange(_ value: AnyObject) -> NSRange? {
        var range = CFRange()
        guard CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, .cfRange, &range),
              range.location >= 0, range.length >= 0 else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    static func typingState(read: ([String]) throws -> [AnyObject]) -> LiteralTyping.State {
        let values = try? read([kAXNumberOfCharactersAttribute, kAXSelectedTextRangeAttribute])
        var count = (values?.first as? NSNumber)?.intValue
        let selection = values.flatMap { $0.count == 2 ? selectionRange($0[1]) : nil }
        // Avoid fetching a potentially large document when the caret is available.
        if count == nil, selection == nil, let value = try? read([kAXValueAttribute]).first as? String {
            count = value.utf16.count
        }
        return .init(count: count, selection: selection)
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
            selectedText: fields[14] as? String, selectionRange: Self.selectionRange(fields[13]))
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
                         selector: UISelector?, index: Int, depth: Int, webProcess: Bool) throws
        -> (title: String?, element: UIElementInfo?, clip: CGRect?, children: [AXUIElement]?, populated: Bool) {
        let values = try attributes(node, Self.treeFields)
        let title = values[2] as? String
        if values[10] as? Bool == true || values[11] as? Bool == true { return (title, nil, clip, [], false) }
        let role = values[0] as? String ?? ""
        let rect = frame(values)
        let visible = !rect.isEmpty && (clip?.intersects(rect) ?? true)
            && displays.contains { $0.frame.intersects(rect) }
        var element: UIElementInfo?
        if visible, !root, !role.isEmpty {
            // A web document can expose children before it advertises actions.
            let includeRole = Self.editable.contains(role) || (webProcess && role == "AXWebArea")
            if role == "AXStaticText" {
                if selector == nil { element = info(values, at: -1, actions: [], depth: depth) }
            } else if let selector {
                let candidate = info(values, at: index, actions: [])
                if selector.matches(candidate) {
                    if includeRole || candidate.focused {
                        element = candidate
                    } else if try !actionNames(node).isEmpty {
                        element = candidate
                    }
                }
            } else {
                let actions = try actionNames(node)
                if !actions.isEmpty || includeRole || values[9] as? Bool == true {
                    element = info(values, at: index, actions: actions, depth: depth)
                }
            }
        }
        var nextClip = clip
        if !rect.isEmpty && (root || role == "AXScrollArea") {
            guard visible else { return (title, element, clip, [], false) }
            nextClip = clip?.intersection(rect) ?? rect
        }
        let childrenValue = values[Self.fields.count + 1]
        if let children = WebAreaScan.children(visible: values[Self.fields.count] as? [AXUIElement],
                                                all: childrenValue as? [AXUIElement], webProcess: webProcess) {
            return (title, element, nextClip, children, role == "AXWebArea" && !children.isEmpty)
        }
        var error = AXError.success
        if CFGetTypeID(childrenValue) == AXValueGetTypeID(),
           AXValueGetValue(childrenValue as! AXValue, .axError, &error),
           error != .attributeUnsupported && error != .noValue {
            return (title, element, nextClip, nil, false)
        }
        return (title, element, nextClip, [], false)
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
            if let old = snapshot, old.state.pid == pid, old.process != identity {
                history.retire()
                snapshot = nil
            }
            if let identity {
                let entry = AXEnablementAssertion(pid: pid, identity: identity, writer: writer, warmup: warmupTimeout)
                assertions[pid] = entry
                armExpiry(pid)
            }
        }
        touch(pid)
        defer { touch(pid) }
        let webProcess = assertions[pid]?.webProcess == true
        func walk() throws -> (state: AppState, populated: Bool?) {
            if let injectedTree {
                let state = try injectedTree(app, maxElements)
                let populated = zip(state.elements, state.elements.dropFirst()).contains {
                    $0.role == "AXWebArea" && $1.depth > $0.depth
                }
                return (state, populated ? true : (state.truncated ? nil : false))
            }
            return try readTree(app, maxElements: maxElements, start: start, webProcess: webProcess)
        }

        // Use the actual outline walk as the first probe. A populated page
        // costs neither a second traversal nor any enablement attribute I/O.
        var result = try walk()
        while true {
            try Task.checkCancellation()
            let hidden = result.state.windowVisible == false
            let foregroundWait = assertions[pid]?.waitingForForegroundPage == true
            if !hidden, let until = assertions[pid]?.warmupDeadline, result.populated == false,
               ContinuousClock.now < until, !foregroundWait || isActive(pid) == true {
                // While Chrome initializes, poll just role + children off the
                // actor. Refresh the snapshot after suspension (other reads can
                // replace its handles) and before escalating to either flag.
                var next = ContinuousClock.now
                repeat {
                    next = min(until, next + .milliseconds(100))
                    try await Task.sleep(until: next, clock: .continuous)
                    guard !closed, writer.identity(pid: pid) == identity else { throw CUAError.stale }
                    guard injectedTree == nil, assertions[pid]?.warmupDeadline == until,
                          ContinuousClock.now < until, !foregroundWait || isActive(pid) == true else { break }
                    let ready = await WebAreaScan.focusedWindow(pid: pid, until: until)
                    try Task.checkCancellation()
                    guard !closed, writer.identity(pid: pid) == identity else { throw CUAError.stale }
                    if ready == true || assertions[pid]?.warmupDeadline != until { break }
                } while ContinuousClock.now < until
            } else {
                // Sample after any warmup suspension. AppSummary can predate a
                // foreground change, and even a populated tree can be a thumbnail.
                let window = result.state.windowNumber.flatMap { webWindow(pid, $0) }
                result.state.isWindowThumbnail = window?.isThumbnail(of: result.state) == true
                result.state.isWebProcess = webProcess
                guard webProcess else { break }
                let active = isActive(pid)
                result.state.isBackgroundWebProcess = active == false
                let background = WebWindow.isBackground(result.state, active: active, window: window)
                // A window on another Space also needs foreground access for
                // web interactions, even when AX exposes a complete page.
                result.state.isWebWindowHidden = hidden || window?.onScreen == false
                    || result.state.isWindowThumbnail || background
                if result.populated == false, background {
                    result.state.webContentUnavailable = "background_window"
                    break
                }
                // AX can have no root during launch or minimization even when
                // CG still lists the window. Preserve the pending warmup.
                guard !hidden, assertions[pid]?.warmupDeadline != nil else { break }
                let foreground = active == true && !result.state.isWebWindowHidden
                assertions[pid]?.finishWarmup(webAreaMissing: result.populated == false,
                                              foregroundDeadline: foreground ? start + foregroundReadTimeout : nil)
                guard assertions[pid]?.warmupDeadline != nil else { break }
            }
            result = try walk()
        }
        // A freshly enabled Chromium can take several seconds to build the page tree. Say so
        // rather than return what looks like an empty page.
        if webProcess, result.populated == false, result.state.webContentUnavailable == nil,
           result.state.windowVisible != false, !result.state.isWebWindowHidden, isActive(pid) == true {
            result.state.webContentUnavailable = "loading"
        }
        return result.state
    }

    private func readTree(_ app: AppSummary, maxElements: Int, start: ContinuousClock.Instant,
                          webProcess: Bool) throws -> (state: AppState, populated: Bool?) {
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
        var populated = false
        while let (node, clip, depth) = stack.popLast() {
            try Task.checkCancellation()
            guard visited.count < 3000, elements.count < maxElements else { incomplete = true; break }
            guard visited.insert(node).inserted else { continue }
            let item = try inspect(node, root: visited.count == 1, clip: clip, displays: displays,
                                   selector: nil, index: handles.count, depth: depth, webProcess: webProcess)
            if item.populated { populated = true }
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
        var joined = [Int: [AXUIElement]]()
        for (target, captions) in Outline.joinedSources(outline) {
            let index = outline[target].index
            guard elements.indices.contains(index), labels[index] == nil,
                  let label = Outline.joinedLabel(captions.map { outline[$0] }) else { continue }
            elements[index].title = label
            joined[index] = captions.map { sources[$0] }
        }
        let process = writer.identity(pid: app.pid)
        let version = history.update(pid: app.pid, process: process, window: root,
                                     handles: handles, elements: elements)
        if snapshot?.state.pid != app.pid || snapshot?.window != root { windowID &+= 1 }
        let number = root.flatMap(WindowChoice.number)
        let state = AppState(app: app, windowTitle: title, stateVersion: version, elements: elements,
                             readMs: start.duration(to: .now).millisecondsDouble, truncated: incomplete,
                             windowID: windowID, windowNumber: number, windowFrame: windowFrame,
                             windowVisible: windowFrame != nil,
                             displayFrames: displays.map(\.frame))
        snapshot = Snapshot(state: state, process: process, window: root, handles: handles, labels: labels, joined: joined)
        return (state, populated ? true : (incomplete ? nil : false))
    }

    public func readForModel(_ app: AppSummary, maxElements: Int) async throws -> AppState {
        let state = try await read(app, maxElements: maxElements)
        history.pin(state.stateVersion)
        return state
    }

    public func revalidatedIndex(_ ref: ElementRef, in state: AppState) async throws -> Int {
        guard let snapshot, snapshot.state.pid == state.pid,
              snapshot.state.stateVersion == state.stateVersion else { throw CUAError.stale }
        return try history.index(ref, in: state, process: snapshot.process,
                                 window: snapshot.window, handles: snapshot.handles)
    }

    private func currentInfo(_ fields: [AnyObject], prior: UIElementInfo) throws -> UIElementInfo {
        var current = info(fields, at: prior.index, actions: prior.actions, depth: prior.depth)
        if let label = snapshot?.labels[prior.index],
           current.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            current.title = try Outline.staticLabel(info(attributes(label, Self.fields), at: -1, actions: []))
        } else if let captions = snapshot?.joined[prior.index],
                  current.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            current.title = try Outline.joinedLabel(captions.map { try info(attributes($0, Self.fields), at: -1, actions: []) })
        }
        return current
    }

    private func lookup(_ ref: ElementRef, pid: pid_t) throws -> (AXUIElement, UIElementInfo) {
        guard let snapshot, snapshot.state.pid == pid else { throw CUAError.stale("process") }
        // Another state request can refresh the table while a confirmation is open.
        let index = snapshot.state.stateVersion == ref.stateVersion ? ref.index :
            try history.index(ref, in: snapshot.state, process: snapshot.process,
                              window: snapshot.window, handles: snapshot.handles)
        guard snapshot.handles.indices.contains(index) else { throw CUAError.stale }
        let handle = snapshot.handles[index]
        var owner: pid_t = 0
        guard AXUIElementGetPid(handle, &owner) == .success else { throw CUAError.stale("gone") }
        guard owner == pid else { throw CUAError.stale("process") }
        return (handle, snapshot.state.elements[index])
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
                guard let found = try search(root, selector: selector, webProcess: assertions[pid]?.webProcess == true)
                else { return nil }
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
    private func search(_ root: AXUIElement, selector: UISelector, webProcess: Bool) throws -> Bool? {
        let displays = try DisplayLayout.current().displays
        var queue: [(AXUIElement, CGRect?)] = [(root, nil)]
        var seen: Set<AXUIElement> = [root]
        var index = 0
        var truncated = false
        while index < queue.count {
            try Task.checkCancellation()
            let (node, clip) = queue[index]
            let item = try inspect(node, root: index == 0, clip: clip, displays: displays,
                                   selector: selector, index: -1, depth: 0, webProcess: webProcess)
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
        if selected, text.isEmpty, Self.selectionRange(values[3])?.length == 0 { return true }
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
        guard Self.selectionRange(values[0]) == expected.range else { return nil }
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

    static func unlistedFocus(owner: pid_t, target: pid_t, inspect: () throws -> UIElementInfo) throws -> UIElementInfo? {
        guard owner > 0 else { throw CUAError.stale("process") }
        // Remote save panels receive host PID keys. Don't inspect foreign AX
        // controls or run checkKeyboardFocus on them. Global secure input is
        // checked before every key-down, and explicit targets still fail closed.
        guard owner == target else { return nil }
        return try inspect()
    }

    static func sameFocus(_ current: AXUIElement?, _ previous: AXUIElement?) -> Bool {
        switch (current, previous) {
        case (nil, nil): true
        case let (lhs?, rhs?): CFEqual(lhs, rhs)
        default: false
        }
    }

    /// Global secure input can remain off in a background app. Read only
    /// role and subrole, never the new field's text, after Tab or Return.
    static func checkNavigatedFocus(_ fields: [AnyObject]?) throws {
        let unknown = CUAError.failure("无法确认切换后的键盘焦点是否安全")
        guard let fields, fields.count == 2, let role = fields[0] as? String,
              !role.isEmpty, role != "AXUnknown" else { throw unknown }
        let subrole = fields[1] as? String
        try InputEvents.checkKeyboardFocus(.init(index: -1, role: role, subrole: subrole), target: nil)
        if subrole == nil {
            // Many ordinary text fields legitimately have no subrole. A
            // timeout, malformed reply or stale handle is not such evidence.
            var status = AXError.success
            guard CFGetTypeID(fields[1]) == AXValueGetTypeID(),
                  AXValueGetValue(fields[1] as! AXValue, .axError, &status),
                  status == .noValue || status == .attributeUnsupported else { throw unknown }
        }
    }

    private func requireIdleInput(_ pid: pid_t) throws {
        guard !verifyingText.contains(pid) else { throw CUAError.failure("正在核实上一次文本写入，请稍后再操作") }
    }

    func verifyInsertion(pid: pid_t, before: LiteralTyping.State,
                         read: () -> LiteralTyping.State) async throws -> String? {
        // Polling yields the actor. Another dispatch must not supply our evidence.
        try requireIdleInput(pid)
        verifyingText.insert(pid)
        defer { verifyingText.remove(pid) }
        return try await LiteralTyping.verify(before, read: read).note
    }

    public func dispatch(_ action: CUAAction, pid: pid_t) async throws {
        _ = try await dispatchWithNote(action, pid: pid)
    }

    public func dispatchWithNote(_ action: CUAAction, pid: pid_t) async throws -> String? {
        try Task.checkCancellation()
        try requireIdleInput(pid)
        guard let snapshot, snapshot.state.pid == pid, writer.identity(pid: pid) == snapshot.process
        else { throw CUAError.stale("process") }
        // Direct callers of this public backend can supply their own AppSummary to read().
        try AppSummary(pid: pid, bundleID: snapshot.process?.bundleID ?? snapshot.state.bundleID,
                       name: snapshot.state.name).requireExternalTarget()
        touch(pid)
        func validated(_ ref: ElementRef, fields: [AnyObject]? = nil) throws -> AXUIElement {
            let (node, prior) = try lookup(ref, pid: pid)
            let now = try currentInfo(fields ?? attributes(node, Self.fields), prior: prior)
            if case .setValue = action { try now.requireWritableValue() }
            try RowIdentity(prior).validate(now)
            guard now.enabled else { throw CUAError.failure("目标不可用") }
            if !prior.isText, now.value != prior.value {
                // Quote selection has its own compare-and-set, including on nonstandard roles.
                guard case .selectText = action else { throw CUAError.stale("value") }
            }
            return node
        }
        switch action {
        case .typeText, .pressKey, .typeTextAt, .pressKeyAt:
            try InputEvents.checkKeyboardSafety(action, secure: IsSecureEventInputEnabled())
            let control: (node: AXUIElement, prior: UIElementInfo)?
            var remoteFocus: AXUIElement?
            // The app's own focused element wins over per-node AXFocused flags: some apps
            // (Calculator's history cells) report AXFocused=true on several rows at once, and
            // picking the first of those made every untargeted key press fail as "focus changed".
            let appFocus = action.keyboardTarget == nil ? try focused(kAXFocusedUIElementAttribute, pid: pid) : nil
            if case .ref(let ref) = action.keyboardTarget {
                control = try lookup(ref, pid: pid)
            } else if let node = appFocus, let i = snapshot.handles.firstIndex(where: { CFEqual($0, node) }) {
                control = try lookup(snapshot.state.ref(i), pid: pid)
            } else if appFocus == nil, let row = snapshot.state.elements.first(where: \.focused) {
                control = try lookup(snapshot.state.ref(row.index), pid: pid)
            } else if let node = appFocus {
                // The focused node can lie beyond the capped outline.
                var owner: pid_t = 0
                guard AXUIElementGetPid(node, &owner) == .success else { throw CUAError.stale("process") }
                let prior = try Self.unlistedFocus(owner: owner, target: pid) {
                    try info(attributes(node, Self.fields), at: -1, actions: [])
                }
                control = prior.map { (node, $0) }
                if prior == nil { remoteFocus = node }
            } else {
                control = nil
            }
            let focusChanged = CUAError.failure("键盘输入焦点已变化，请重新确认目标")
            if action.keyboardTarget != nil, control == nil { throw focusChanged }
            func windowReady(_ check: InputEvents.KeyboardCheck) throws -> Bool {
                guard let current = try window(pid) else { return false }
                if check == .ownedWindow {
                    var owner: pid_t = 0
                    guard AXUIElementGetPid(current, &owner) == .success, owner == pid else { return false }
                    guard let next = try focused(kAXFocusedUIElementAttribute, pid: pid),
                          AXUIElementGetPid(next, &owner) == .success, owner == pid else {
                        throw CUAError.failure("无法确认切换后的键盘焦点是否安全")
                    }
                    try Self.checkNavigatedFocus(attributes(next, [kAXRoleAttribute, kAXSubroleAttribute]))
                    return true
                }
                guard Self.sameFocus(current, snapshot.window) else { throw focusChanged }
                if let (node, prior) = control {
                    guard try hasFocus(node, pid: pid) else { throw focusChanged }
                    if check == .initial {
                        let now = try currentInfo(attributes(node, Self.fields), prior: prior)
                        if case .ref = action.keyboardTarget { try RowIdentity(prior).validate(now) }
                        try InputEvents.checkKeyboardFocus(now, prior: prior, target: action.keyboardTarget)
                    }
                } else if try !Self.sameFocus(focused(kAXFocusedUIElementAttribute, pid: pid), remoteFocus) {
                    throw focusChanged
                }
                return true
            }
            if let control {
                func readState() -> LiteralTyping.State {
                    Self.typingState { try attributes(control.node, $0) }
                }
                let baseline = try LiteralTyping.insertIfSupported(action, in: control.prior,
                    secure: { IsSecureEventInputEnabled() }, writable: {
                        var writable = DarwinBoolean(false)
                        let status = AXUIElementIsAttributeSettable(control.node, kAXSelectedTextAttribute as CFString, &writable)
                        return (status, writable.boolValue)
                    }, windowReady: { try windowReady(.initial) }, read: readState, insert: { value in
                        AXUIElementSetAttributeValue(control.node, kAXSelectedTextAttribute as CFString, value as CFString)
                    })
                if let baseline {
                    return try await verifyInsertion(pid: pid, before: baseline, read: readState)
                }
            }
            try InputEvents.postKeyboard(action, pid: pid, windowReady: windowReady)
            return nil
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
            let node = try validated(ref)
            let input: CFTypeRef
            if try lookup(ref, pid: pid).1.role == "AXSlider" {
                guard let number = Double(value), number.isFinite else { throw CUAError.failure("滑块需要数值") }
                input = NSNumber(value: number)
            } else { input = value as CFString }
            try check(AXUIElementSetAttributeValue(node, kAXValueAttribute as CFString, input), "AXSetValue")
        case .selectText(.ref(let ref), let text, let occurrence, let before, let after, let prefix, let suffix):
            let (node, prior) = try lookup(ref, pid: pid)
            guard !prior.isSecure else { throw CUAError.failure("安全文本框禁止选取文本") }
            try TextSelection.apply(read: {
                if prior.focused, try !hasFocus(node, pid: pid) { throw CUAError.stale }
                let fields = try attributes(node, Self.fields)
                _ = try validated(ref, fields: fields)
                if prior.focused, fields[9] as? Bool != true { throw CUAError.stale }
                guard let value = fields[3] as? String else { throw CUAError.failure("无法读取文本元素的 AXValue") }
                return value
            }, resolve: { value in
                try TextSelection.range(in: value, text: text, occurrence: occurrence, before: before,
                                        after: after, prefix: prefix, suffix: suffix)
            }, write: { range in
                var cfRange = CFRange(location: range.location, length: range.length)
                guard let selection = AXValueCreate(.cfRange, &cfRange) else { throw CUAError.failure("无法创建选区") }
                try check(AXUIElementSetAttributeValue(node, kAXSelectedTextRangeAttribute as CFString, selection),
                          "AXSelectedTextRange")
                lastSelection = (ref, range)
            })
        case .focus(.ref(let ref)):
            try check(AXUIElementSetAttributeValue(try validated(ref), kAXFocusedAttribute as CFString,
                                                   kCFBooleanTrue), "AXFocus")
        case .press, .setValue, .focus, .selectText: throw CUAError.failure("需要已解析的元素编号")
        default: try await InputEvents.postPointer(action, pid: pid)
        }
        return nil
    }
}

extension LiveAXBackend: SliderBackend {
    func slider(_ ref: ElementRef, pid: pid_t) throws -> SliderState {
        guard let snapshot, writer.identity(pid: pid) == snapshot.process,
              try window(pid) == snapshot.window else { throw CUAError.stale }
        let (node, prior) = try lookup(ref, pid: pid)
        let keys = Self.fields + [kAXMinValueAttribute, kAXMaxValueAttribute]
        let fields = try attributes(node, keys)
        let current = try currentInfo(Array(fields.prefix(Self.fields.count)), prior: prior)
        try RowIdentity(prior).validate(current)
        guard current.role == "AXSlider", current.enabled, !current.isSecure,
              let value = current.value.flatMap(Double.init), value.isFinite else {
            throw CUAError.failure("无法读取滑块值")
        }
        func number(_ field: AnyObject) -> Double? {
            (field as? NSNumber)?.doubleValue ?? (field as? String).flatMap(Double.init)
        }
        return SliderState(value: value, minimum: number(fields[Self.fields.count]),
                           maximum: number(fields[Self.fields.count + 1]), frame: current.frame)
    }
}

extension LiveAXBackend: BackgroundClickBackend {
    func prepareBackgroundClick(at point: CGPoint, in state: AppState) throws -> BackgroundClick {
        try Task.checkCancellation()
        if SessionState.screenLocked { throw CUAError.failure(SessionState.lockedMessage) }
        let pid = state.pid
        guard !closed, pid > 0, pid != getpid(), Float(point.x).isFinite, Float(point.y).isFinite,
              let snapshot, snapshot.state.pid == pid, snapshot.state.stateVersion == state.stateVersion,
              let root = snapshot.window, try window(pid) == root,
              let number = state.windowNumber, number == WindowChoice.number(root)
        else { throw CUAError.failure("后台点击目标窗口已变化或不可用") }
        touch(pid)
        // Global hit testing here would inspect the app obscuring our target. Query the
        // requested application only, and retain the result for post-approval validation.
        var node: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(pid),
                                                     Float(point.x), Float(point.y), &node)
        var hit: UIElementInfo?
        if status == .success, let node {
            var owner: pid_t = 0
            guard AXUIElementGetPid(node, &owner) == .success, owner == pid else { throw CUAError.stale }
            if !CFEqual(root, node) {
                let fields = try attributes(node, Self.fields + [kAXWindowAttribute])
                guard CFEqual(fields[Self.fields.count], root) else { throw CUAError.stale }
                if let index = snapshot.handles.firstIndex(where: { CFEqual($0, node) }) {
                    let prior = snapshot.state.elements[index]
                    hit = try currentInfo(fields, prior: prior)
                } else {
                    hit = info(fields, at: -1, actions: [])
                }
            }
        } else if status != .noValue && status != .attributeUnsupported && status != .notImplemented {
            throw CUAError.failure("无法确认后台点击位置的元素")
        }
        return try .live(state: state, point: point, hit: hit)
    }

    func dispatchBackgroundClick(_ action: CUAAction, target: BackgroundClick) throws {
        try requireIdleInput(target.pid)
        guard let state = snapshot?.state, state.pid == target.pid else { throw CUAError.stale }
        try WindowPointerPoster.live.click(action, target: target) {
            guard try prepareBackgroundClick(at: target.point, in: state) == target else {
                throw CUAError.failure("后台点击目标已变化，请刷新状态")
            }
        }
    }
}
