import ApplicationServices
import Foundation

/// Stage Manager can leave AX reporting the full window frame while the
/// WindowServer is displaying a small, partly off-screen thumbnail.
struct WebWindow: Sendable {
    let onScreen: Bool
    let bounds: CGRect?

    static func live(pid: pid_t, number: CGWindowID) -> WebWindow? {
        guard number != 0,
              let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[String: Any]],
              let row = rows.first, row[kCGWindowNumber as String] as? CGWindowID == number,
              row[kCGWindowOwnerPID as String] as? pid_t == pid else { return nil }
        let rect = row[kCGWindowBounds as String] as? [String: Any]
        return WebWindow(onScreen: row[kCGWindowIsOnscreen as String] as? Bool ?? false,
                         bounds: rect.flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) })
    }

    static func isBackground(_ state: AppState, active: Bool?, window: WebWindow?) -> Bool {
        if (window?.onScreen ?? state.windowVisible) == false { return true }
        guard let frame = window?.bounds ?? state.windowFrame else { return false }
        if frame.isEmpty { return true }
        // Do not mistake a small foreground popup for a strip thumbnail.
        if active != true {
            if frame.width < 320, frame.height < 240 { return true }
            if WindowChoice.isThumbnail(scSize: window?.bounds?.size, axSize: state.windowFrame?.size) { return true }
        }
        guard let displays = state.displayFrames, !displays.isEmpty else { return false }
        // Count portions on both sides of a display seam, ignoring mirrored duplicates.
        let visible = Set(displays).reduce(CGFloat.zero) { area, display in
            let portion = frame.intersection(display)
            return area + portion.width * portion.height
        }
        return visible < frame.width * frame.height / 2
    }
}

/// A web area need not be actionable or in the numbered outline. Only a complete
/// negative search is evidence that Enhanced UI is needed. nil means unknown.
enum WebAreaScan {
    /// Chrome can return an empty visible list for a populated web container
    /// on the first walk. Keep nonempty visible lists to prune long documents.
    static func children<Node>(visible: [Node]?, all: @autoclosure () -> [Node]?,
                               webProcess: Bool) -> [Node]? {
        if let visible, !webProcess || !visible.isEmpty { return visible }
        return all()
    }

    private static func timeout(until deadline: ContinuousClock.Instant) -> Float? {
        let seconds = ContinuousClock.now.duration(to: deadline).millisecondsDouble / 1000
        return seconds > 0 ? Float(min(0.05, seconds)) : nil
    }

    static func search<Node: Hashable>(
        from root: Node, until deadline: ContinuousClock.Instant, limit: Int = 3000,
        inspect: (Node, Float) -> (isWebArea: Bool, children: [Node])?
    ) -> Bool? {
        var pending = [root]
        var seen = Set<Node>()
        while let node = pending.popLast() {
            guard !Task.isCancelled, let budget = timeout(until: deadline) else { return nil }
            guard seen.insert(node).inserted else { continue }
            guard seen.count <= limit, let item = inspect(node, budget),
                  !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            if item.isWebArea && !item.children.isEmpty { return true }
            guard item.children.count <= limit - pending.count else { return nil }
            pending.append(contentsOf: item.children.reversed())
        }
        return false
    }

    /// Keep all AX handles local to the worker. Neither the caller's AX actor nor
    /// the main actor should be occupied while a remote app is bootstrapping.
    static func focusedWindow(pid: pid_t, until: ContinuousClock.Instant) async -> Bool? {
        let worker = Task.detached(priority: .userInitiated) { () -> Bool? in
            let deadline = min(until, ContinuousClock.now + .milliseconds(100))
            let app = AXUIElementCreateApplication(pid)
            var windows: CFArray?
            guard let budget = timeout(until: deadline),
                  AXUIElementSetMessagingTimeout(app, budget) == .success,
                  AXUIElementCopyMultipleAttributeValues(app, [kAXFocusedWindowAttribute, kAXMainWindowAttribute] as CFArray,
                                                          [], &windows) == .success,
                  let roots = windows as? [AnyObject],
                  let focused = roots.first(where: { CFGetTypeID($0) == AXUIElementGetTypeID() }) else { return nil }
            let keys = [kAXRoleAttribute, kAXChildrenAttribute] as CFArray
            return search(from: focused as! AXUIElement, until: deadline) { node, budget in
                var result: CFArray?
                guard AXUIElementSetMessagingTimeout(node, budget) == .success,
                      AXUIElementCopyMultipleAttributeValues(node, keys, [], &result) == .success,
                      let values = result as? [AnyObject], values.count == 2,
                      let role = values[0] as? String else { return nil }
                if let children = values[1] as? [AXUIElement] { return (role == "AXWebArea", children) }
                var error = AXError.success
                guard CFGetTypeID(values[1]) == AXValueGetTypeID(),
                      AXValueGetValue(values[1] as! AXValue, .axError, &error),
                      error == .attributeUnsupported || error == .noValue else { return nil }
                return (false, [])
            }
        }
        return await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
    }
}
