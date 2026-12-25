import Foundation
import CoreGraphics
import UpdraftCore

public actor CUAEngine {
    private nonisolated let stepPipe = AsyncStream<CUAStepEvent>.makeStream(bufferingPolicy: .bufferingNewest(64))
    /// Single-consumer, best-effort events. A slow renderer drops old events, never stalls input.
    public nonisolated var steps: AsyncStream<CUAStepEvent> { stepPipe.stream }
    private var nextStepID: UInt64 = 0
    private var stage: (pid: pid_t, window: CGWindowID, visible: Bool, expires: ContinuousClock.Instant)?
    private let backend: any AXBackend
    private let options: CUAOptions
    private let sampler: WindowSampler?
    private var progress = ProgressGuard()
    private var baseline: WindowSampler.Pending?
    private var pendingWindow: CGWindowID?
    private let snapshotSource: @Sendable (pid_t, CGWindowID?) async throws -> WindowSnapshot
    private let preflight: @Sendable (ActionDescriptor) async -> Bool
    private var acting = false
    private var lastRead: (pid: pid_t, limit: Int, windowNumber: CGWindowID?)?

    public init(backend: any AXBackend = LiveAXBackend(),
                progressSource: (@Sendable (pid_t, CGWindowID) async throws -> CGImage?)? = nil,
                windowSource: (@Sendable (pid_t) async throws -> CGImage)? = nil,
                options: CUAOptions = .init(),
                preflight: @escaping @Sendable (ActionDescriptor) async -> Bool) {
        self.options = options
        if let progressSource {
            sampler = WindowSampler(source: progressSource)
        } else if let windowSource {
            sampler = WindowSampler { pid, _ in try await windowSource(pid) }
        } else {
            sampler = backend is LiveAXBackend ? WindowSampler(source: WindowSnapshots.progressImage) : nil
        }
        self.backend = backend
        if let windowSource {
            snapshotSource = { pid, _ in
                let image = try await windowSource(pid)
                return try WindowSnapshot(jpeg: WindowSnapshots.jpeg(image), windowID: nil, windowTitle: nil)
            }
        } else {
            snapshotSource = WindowSnapshots.capture
        }
        self.preflight = preflight
    }

    init(backend: any AXBackend,
         snapshotSource: @escaping @Sendable (pid_t, CGWindowID?) async throws -> WindowSnapshot,
         sampler: WindowSampler? = nil,
         preflight: @escaping @Sendable (ActionDescriptor) async -> Bool) {
        options = .init()
        self.sampler = sampler
        self.backend = backend
        self.snapshotSource = snapshotSource
        self.preflight = preflight
    }

    public nonisolated func listApps() -> [AppSummary] { backend.listApps() }

    /// Capture the window directly, without activating it or requiring AX permission.
    public func windowSnapshot(pid: pid_t, windowID: CGWindowID? = nil) async throws -> Data {
        try await windowSnapshotWithMetadata(pid: pid, windowID: windowID).jpeg
    }

    /// Pass state.windowNumber to pin a particular read across concurrent requests.
    /// The result identifies the actual SCWindow, including when the requested one closed.
    public func windowSnapshotWithMetadata(pid: pid_t, windowID: CGWindowID? = nil) async throws -> WindowSnapshot {
        guard pid > 0 else { throw CUAError.failure("无效的目标 pid") }
        try Task.checkCancellation()
        let preferred = windowID ?? (lastRead?.pid == pid ? lastRead?.windowNumber : nil)
        let snapshot: WindowSnapshot
        do {
            snapshot = try await snapshotSource(pid, preferred)
            if snapshot.isThumbnail {
                throw WindowSnapshots.ThumbnailError(windowID: snapshot.windowID ?? preferred ?? 0)
            }
        } catch let error as WindowSnapshots.ThumbnailError {
            stage = (pid, error.windowID, false, .now + .seconds(3))
            throw error
        }
        try Task.checkCancellation()
        // Reuse only visibility, never retain the image or request a screenshot for the cursor.
        stage = nil
        if let window = snapshot.windowID, let visible = snapshot.isOnScreen {
            stage = (pid, window, visible, .now + .seconds(3))
        }
        return snapshot
    }

    private func onStage(_ state: AppState, app: AppSummary) -> Bool {
        if state.isWindowThumbnail { return false }
        if let stage, stage.pid == state.pid, stage.window == state.windowNumber, stage.expires > .now {
            return stage.visible
        }
        // Background AX frames alone cannot distinguish Stage Manager thumbnails.
        return app.isActive != false
    }

    /// Stand-by: release other apps and caches, keep the engine (and the agent cursor's step stream) alive.
    public func release() async {
        stage = nil
        lastRead = nil
        await backend.release()
    }

    public func close() async {
        stepPipe.continuation.finish()
        stage = nil
        lastRead = nil
        await backend.close()
    }

    deinit { stepPipe.continuation.finish() }

    private func resolve(_ target: AppTarget) throws -> AppSummary {
        let apps = listApps().filter { app in
            switch target {
            case .pid(let pid): app.pid == pid
            case .name(let name): app.name.caseInsensitiveCompare(name) == .orderedSame
            case .bundleID(let id): app.bundleID == id
            }
        }
        guard apps.count == 1 else {
            throw CUAError.failure(apps.isEmpty ? "找不到目标应用" : "应用不唯一，请指定 pid")
        }
        return apps[0]
    }

    public func state(of target: AppTarget, maxElements: Int = 300) async throws -> AppState {
        guard maxElements > 0 else { throw CUAError.failure("maxElements 必须大于 0") }
        let app = try resolve(target)
        let result = try await backend.readForModel(app, maxElements: maxElements)
        lastRead = (app.pid, maxElements, result.windowNumber)
        return result
    }

    public nonisolated func describe(_ s: AppState) -> String {
        describe(s, since: nil)
    }

    public nonisolated func describe(_ s: AppState, since previous: AppState?) -> String {
        Outline.describe(s, since: previous)
    }

    public func perform(_ action: CUAAction, in target: AppTarget) async throws -> ActReport {
        await act([ActStep(action)], in: target)
    }

    /// Classify the requested operation before resolving a selector that
    /// might only appear once a hidden browser window is brought forward.
    public nonisolated static func need(for action: CUAAction, target: AppState) -> StepNeed {
        switch action {
        case .drag, .dragFrom, .hover, .hoverAt, .scroll: .pointer
        case .click: .foreground
        default:
            target.webContentUnavailable == "background_window" ||
            (target.isWebProcess && (target.isWebWindowHidden || target.isWindowThumbnail || target.windowVisible == false))
                ? .foreground : .background
        }
    }

    private func enter(_ gate: (any CUAStepGate)?, need: StepNeed, pid: pid_t,
                       timing: inout StepTiming) async throws {
        timing.need = need
        timing.decision = "error"
        try Task.checkCancellation()
        let decision = try await gate?.enter(need, pid: pid) ?? .go
        switch decision {
        case .go: timing.decision = "go"
        case .goThenRestore: timing.decision = "goThenRestore"
        case .waitForUser(let reason):
            timing.decision = "waitForUser"
            throw CUAError.failure(reason)
        case .pause(let reason):
            timing.decision = "pause"
            throw CUAError.failure(reason)
        }
        try Task.checkCancellation()
    }

    /// Successful probe-only batches skip the final tree walk unless explicitly requested.
    /// Failures still return a best-effort diff, without redispatching any action.
    public func act(_ steps: [ActStep], in target: AppTarget, includeDiff: Bool = false,
                    gate: (any CUAStepGate)? = nil) async -> ActReport {
        var report = ActReport()
        guard !steps.isEmpty else { return report }
        guard !acting else {
            report.failedIndex = 0
            report.reason = "另一批操作尚未结束"
            return report
        }
        acting = true
        lastRead?.windowNumber = nil
        defer { acting = false; pendingWindow = nil; baseline = nil }

        let app: AppSummary
        let first: AppState
        let limit: Int
        do {
            app = try resolve(target)
            try app.requireExternalTarget()
            limit = lastRead.flatMap { $0.pid == app.pid ? max(300, $0.limit) : nil } ?? 300
            try Task.checkCancellation()
            first = try await readForAction(steps[0].action, app: app, limit: limit)
        } catch {
            report.failedIndex = 0
            report.reason = String(describing: error)
            return report
        }
        let evidence = AXEvidence()
        var finalObserver: (@Sendable () async -> Void)?
        var finalSettle: AXSettle?
        var countForProgress = false
        pendingWindow = first.isWindowThumbnail ? nil : first.windowNumber
        var latest = first
        var dirty = false
        var timedOut: Expectation?
        var hint: ElementRef?
        do {
            for step in steps {
                try Task.checkCancellation()
                nextStepID &+= 1
                let stepID = nextStepID
                let index = report.completed
                var event: CUAStepEvent?
                defer {
                    // Preparation failures have no dispatch, but still complete the step.
                    let attempt = event ?? CUAStepEvent(id: stepID, action: step.action, state: latest,
                                                        element: nil, onStage: false)
                    stepPipe.continuation.yield(attempt.done(ok: report.completed > index))
                }
                guard step.timeoutMs >= 0 else { throw CUAError.failure("无效的超时") }
                if dirty {
                    var reusable = false
                    if gate == nil, let ref = step.action.explicitRef, let hint, ref.stateVersion == latest.stateVersion {
                        reusable = try await backend.canReuse(ref, after: hint, pid: app.pid)
                    }
                    if !reusable {
                        report.timings[report.completed - 1].fullReads += 1
                        latest = try await readForAction(step.action, app: app, limit: limit) {
                            report.timings[report.completed - 1].fullReads += 1
                        }
                        dirty = false
                    }
                }
                var timing = StepTiming()
                let need = Self.need(for: step.action, target: latest)
                let plan: Plan
                do {
                    try await enter(gate, need: need, pid: app.pid, timing: &timing)
                    if gate != nil, need != .background {
                        // Activation can replace a strip thumbnail, reveal web
                        // controls and change geometry. Resolve only afterwards.
                        let prior = latest.windowNumber
                        latest = try await readForAction(step.action, app: app, limit: limit)
                        timing.fullReads += 1
                        if let prior, let current = latest.windowNumber, prior != current {
                            throw CUAError.failure("激活后目标窗口已变化，请重新读取状态")
                        }
                    }
                    plan = try await prepare(step.action, state: latest)
                } catch {
                    report.timings.append(timing)
                    throw error
                }
                let settle = AXSettle()
                let (signals, sink) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let stop = await backend.observe(pid: app.pid, ref: plan.ref) {
                    settle.notify()
                    evidence.notify()
                    sink.yield(())
                }
                do {
                    let start = ContinuousClock.now
                    var checkFocus: ElementRef?
                    do {
                        checkFocus = try await send(plan, app: app, gate: gate, timing: &timing) { dispatched in
                            if dispatched.countsForProgress { countForProgress = true }
                            guard event == nil else { return } // AXPress fallback is still one step.
                            settle.arm()
                            evidence.arm()
                            let pending = CUAStepEvent(id: stepID, action: step.action.resolvedPointer(plan.action), state: latest,
                                                       element: plan.element, onStage: onStage(latest, app: app))
                            event = pending
                            stepPipe.continuation.yield(pending)
                        }
                    } catch {
                        timing.dispatchMs = start.duration(to: .now).millisecondsDouble
                        throw error
                    }
                    let sent = ContinuousClock.now
                    if latest.isBackgroundWebProcess, case .none = step.expect {
                        switch step.action {
                        case .press, .click, .axAction(_, "AXPress"):
                            timing.note = "后台网页操作已派发，效果未核实。请读取状态或设置 expect 确认。"
                        default: break
                        }
                    }
                    // Count two frames from the end of dispatch (including multi-chunk typing).
                    settle.arm()
                    timing.dispatchMs = start.duration(to: sent).millisecondsDouble
                    hint = plan.ref
                    dirty = true
                    defer { timing.effectMs = sent.duration(to: .now).millisecondsDouble }
                    let deadline = sent.advanced(by: .milliseconds(step.timeoutMs))
                    // A buffered signal covers changes arriving during dispatch or the first read.
                    let poller = Task {
                        while !Task.isCancelled {
                            let next = min(deadline, ContinuousClock.now.advanced(by: .milliseconds(150)))
                            do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
                            sink.yield(())
                            if next == deadline { return }
                        }
                    }
                    defer { poller.cancel() }
                    var changes = signals.makeAsyncIterator()
                    var checkSelection: String?
                    if case .selectText(_, let text, _, let before, let after, _, _) = plan.action {
                        checkSelection = before || after ? "" : text
                    }
                    while true {
                        try Task.checkCancellation()
                        if checkSelection == nil, checkFocus == nil, case .none = step.expect { break }
                        let checking = ContinuousClock.now
                        do {
                            defer { timing.verifyMs += checking.duration(to: .now).millisecondsDouble }
                            if let ref = checkFocus {
                                timing.probeCount += 1
                                if try await backend.isFocused(ref, pid: app.pid) {
                                    if plan.element?.focused == false { evidence.notify() }
                                    checkFocus = nil
                                }
                            }
                            if let text = checkSelection, let ref = plan.ref {
                                timing.probeCount += 1
                                if let actual = try await backend.verifiedSelection(ref, pid: app.pid, text: text) {
                                    timing.selectedText = actual
                                    if (plan.element?.selectedText ?? "") != String(actual.prefix(60)) { evidence.notify() }
                                    checkSelection = nil
                                } else {
                                    guard ContinuousClock.now < deadline else { throw CUAError.failure("选区校验失败") }
                                }
                            }
                            if checkSelection == nil, checkFocus == nil {
                                if case .none = step.expect { break }
                                timing.probeCount += 1
                                if let result = try await backend.probe(step.expect, pid: app.pid, hint: hint) {
                                    dirty = true
                                    if result {
                                        if baseline != nil { evidence.verified(step.expect, from: latest) }
                                        break
                                    }
                                } else {
                                    timing.fullReads += 1
                                    latest = try await backend.read(app, maxElements: limit)
                                    dirty = false
                                    if try await satisfied(step.expect, in: latest) { break }
                                }
                            }
                        }
                        guard ContinuousClock.now < deadline else {
                            if checkFocus != nil { throw CUAError.failure("后台聚焦校验失败") }
                            if checkSelection != nil { throw CUAError.failure("选区校验失败") }
                            timedOut = step.expect
                            throw CUAError.failure("等待后置条件超时")
                        }
                        _ = await changes.next()
                    }
                    report.completed += 1
                } catch {
                    report.failedIndex = report.completed
                    if case CUAError.stale = error, step.action.isKeyboard, step.action.explicitRef == nil {
                        // A partial Unicode post is possible. Never replay the key or text.
                        report.reason = "键盘输入期间焦点或窗口已变化，请检查当前状态"
                    } else {
                        report.reason = String(describing: error)
                    }
                }
                sink.finish()
                if baseline != nil, event != nil, report.failedIndex != nil || report.completed == steps.count {
                    finalObserver = stop
                    finalSettle = settle
                } else {
                    await stop()
                }
                report.timings.append(timing)
                if report.failedIndex != nil { break }
            }
        } catch {
            report.failedIndex = report.completed
            report.reason = String(describing: error)
        }
        if dirty, (includeDiff || report.failedIndex != nil), !Task.isCancelled, !report.timings.isEmpty {
            report.timings[report.timings.count - 1].fullReads += 1
            if let final = try? await backend.read(app, maxElements: limit) {
                latest = final
                dirty = false
            }
        }
        if !dirty {
            report.diff = StateDiff.between(first, latest)
            if let timedOut, let hint = Self.closestLabel(for: timedOut, in: latest) {
                report.reason?.append("，最接近的候选为 \(hint)")
            }
        }
        if let baseline, let window = first.windowNumber, let finalSettle,
           let (before, after) = await sampler?.finish(baseline, pid: app.pid, window: window, settle: finalSettle) {
            let axChanged = evidence.changed || first.elements != latest.elements ||
                first.windowTitle != latest.windowTitle || first.windowNumber != latest.windowNumber
            progress.record(pid: app.pid, before: before, after: after, axChanged: axChanged,
                            count: countForProgress, report: &report)
        }
        await finalObserver?()
        await gate?.finish()
        return report
    }

    private func readForAction(_ action: CUAAction, app: AppSummary, limit: Int,
                               onRetry: () -> Void = {}) async throws -> AppState {
        do { return try await backend.read(app, maxElements: limit) }
        catch CUAError.stale where action.isKeyboard && action.explicitRef == nil {
            // Editing may invalidate a child mid-walk. Only retry this read, before any write.
            try Task.checkCancellation()
            onRetry()
            do { return try await backend.read(app, maxElements: limit) }
            catch CUAError.stale { throw CUAError.failure("窗口正在变化，无法确认当前键盘焦点") }
        }
    }

    // Use only the post-dispatch snapshot already read for verification or diff.
    private static func closestLabel(for expectation: Expectation, in state: AppState) -> String? {
        var selector: UISelector
        switch expectation {
        case .exists(let s), .gone(let s), .focused(let s),
             .valueEquals(let s, _), .selectedTextEquals(let s, _): selector = s
        case .windowTitleContains, .none: return nil
        }
        guard let title = selector.titleContains, !title.isEmpty else { return nil }
        selector.titleContains = nil
        let query = Array(title.prefix(100).lowercased())
        var best: (distance: Int, hint: String)?
        for element in state.elements where selector.matches(element) {
            guard let label = Outline.displayLabel(element) else { continue }
            switch expectation {
            case .focused where !element.focused: continue
            case .valueEquals(_, let text):
                guard !element.isSecure, element.value == String(text.prefix(160)) else { continue }
            case .selectedTextEquals(_, let text):
                guard !element.isSecure, TextSelection.equals(element.selectedText, String(text.prefix(60))) ||
                        (text.isEmpty && element.selectionRange?.length == 0) else { continue }
            default: break
            }
            let shown = String(label.prefix(100))
            let distance = label.localizedCaseInsensitiveContains(title) ? 0 : editDistance(query, shown.lowercased())
            if distance < (best?.distance ?? Int.max) {
                best = (distance, "[\(element.index)] \(shown.debugDescription)")
                if distance == 0 { break }
            }
        }
        return best?.hint
    }

    private static func editDistance(_ query: [Character], _ label: String) -> Int {
        var row = Array(0...query.count)
        for character in label {
            var diagonal = row[0]
            row[0] += 1
            for i in query.indices {
                let previous = row[i + 1]
                row[i + 1] = min(row[i] + 1, previous + 1, diagonal + (character == query[i] ? 0 : 1))
                diagonal = previous
            }
        }
        return row[query.count]
    }

    private func satisfied(_ expectation: Expectation, in s: AppState) async throws -> Bool {
        switch expectation {
        case .none: return true
        case .windowTitleContains(let part): return s.windowTitle?.localizedCaseInsensitiveContains(part) == true
        case .exists(let sel): return s.elements.contains(where: sel.matches)
        case .gone(let sel): return !s.truncated && !s.elements.contains(where: sel.matches)
        case .focused(let sel): return s.elements.contains { sel.matches($0) && $0.focused }
        case .valueEquals(let sel, let text), .selectedTextEquals(let sel, let text):
            let selected: Bool
            if case .selectedTextEquals = expectation { selected = true } else { selected = false }
            for e in s.elements where sel.matches(e) {
                if try await backend.textEquals(s.ref(e.index), pid: s.pid, text: text, selected: selected) {
                    return true
                }
            }
            return false
        }
    }

    private struct Plan {
        let action: CUAAction
        let descriptor: ActionDescriptor
        let element: UIElementInfo?
        let ref: ElementRef?
        var destination: UIElementInfo?
        var requiresFrontmost = false
        var backgroundClick: BackgroundClick?
    }

    private func prepare(_ action: CUAAction, state s: AppState) async throws -> Plan {
        // Reject before passing text to preflight. The live event path checks again at key-down.
        switch action {
        case .typeText, .pressKey, .typeTextAt, .pressKeyAt:
            try InputEvents.checkKeyboardSafety(action, secure: await backend.secureInputEnabled())
        case .drag, .scroll, .hover:
            try InputEvents.checkPointerSafety(frontmost: await backend.isFrontmost(pid: s.pid))
        default: break
        }
        let remapped: Int?
        if let ref = action.explicitRef, ref.stateVersion != s.stateVersion {
            remapped = try await backend.revalidatedIndex(ref, in: s)
        } else { remapped = nil }
        func resolveElement(_ target: ElementTarget) throws -> UIElementInfo {
            let element: UIElementInfo
            switch target {
            case .ref(let ref):
                guard let match = s.elements.first(where: { $0.index == (remapped ?? ref.index) })
                else { throw CUAError.stale }
                element = match
            case .selector(let sel):
                guard !s.truncated else {
                    throw CUAError.failure("状态树已截断，无法确认 selector 唯一性，请提高 maxElements 或使用 ref")
                }
                let matches = s.elements.filter(sel.matches)
                guard matches.count == 1 else {
                    throw CUAError.failure(matches.isEmpty ? "selector 未命中" : "selector 不唯一，请缩小范围")
                }
                element = matches[0]
            }
            guard element.enabled else { throw CUAError.failure("目标不可用") }
            return element
        }
        func keyboardFocus() throws -> UIElementInfo? {
            let focused: UIElementInfo?
            if case .ref(let ref) = action.keyboardTarget {
                let explicit = try resolveElement(.ref(ref))
                guard explicit.focused else { throw CUAError.failure("请先聚焦指定的键盘输入目标") }
                focused = explicit
            } else {
                focused = s.elements.first(where: \.focused)
            }
            if case .selector = action.keyboardTarget, focused == nil {
                throw CUAError.failure("没有匹配 selector 的焦点，请先聚焦目标元素")
            }
            if let focused {
                try InputEvents.checkKeyboardFocus(focused, target: action.keyboardTarget)
            }
            return focused
        }
        func center(_ target: ElementTarget) throws -> CGPoint {
            let frame = try resolveElement(target).frame
            guard !frame.isEmpty, !frame.isInfinite else { throw CUAError.failure("无法确定元素中心") }
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        func plan(_ kind: String, _ resolved: CUAAction, _ e: UIElementInfo? = nil,
                  text: String? = nil, label: String? = nil) -> Plan {
            Plan(action: resolved, descriptor: ActionDescriptor(kind: kind, appBundleID: s.bundleID,
                 targetLabel: label ?? e?.label, text: text), element: e, ref: e.map { s.ref($0.index) })
        }
        switch action {
        case .press(let t):
            let e = try resolveElement(t)
            return plan("press", .press(.ref(s.ref(e.index))), e)
        case .setValue(let t, let value):
            let e = try resolveElement(t)
            try e.requireWritableValue()
            return plan("set_value", .setValue(.ref(s.ref(e.index)), value), e, text: value)
        case .selectText(let target, let text, let occurrence, let before, let after, let prefix, let suffix):
            guard (occurrence ?? 1) > 0, !text.isEmpty, !(before && after) else {
                throw CUAError.failure("select_text 参数无效")
            }
            let e: UIElementInfo
            if let target {
                e = try resolveElement(target)
            } else {
                let focused = s.elements.filter { $0.focused && ($0.isText || $0.isSecure) }
                guard focused.count == 1, let match = focused.first, match.enabled else {
                    throw CUAError.failure("没有唯一可用的聚焦文本元素，请指定 selector")
                }
                e = match
            }
            guard !e.isSecure else { throw CUAError.failure("安全文本框禁止选取文本") }
            let resolved = CUAAction.selectText(.ref(s.ref(e.index)), text, occurrence: occurrence,
                                                before: before, after: after, prefix: prefix, suffix: suffix)
            return plan("select_text", resolved, e, text: text)
        case .focus(let t):
            let e = try resolveElement(t)
            return plan("focus", .focus(.ref(s.ref(e.index))), e)
        case .axAction(let ref, let name):
            let e = try resolveElement(.ref(ref))
            return plan("ax_action", .axAction(s.ref(e.index), name: name), e, text: name, label: "\(e.label) \(name)")
        case .click(let point, let button, let count):
            let frontmost = await backend.isFrontmost(pid: s.pid)
            if !frontmost, options.backgroundPointerClicks, let pointer = backend as? any BackgroundClickBackend {
                let click = try await pointer.prepareBackgroundClick(at: point, in: s)
                var routed = plan("click", action, label: click.label)
                routed.backgroundClick = click
                return routed
            }
            try InputEvents.checkPointerSafety(frontmost: frontmost)
            let hit = try await backend.hitTest(point, pid: s.pid)
            if let hit, button == .left, count == 1, hit.actions.contains("AXPress"),
               s.elements.contains(hit) {
                var press = try await prepare(.press(.ref(s.ref(hit.index))), state: s)
                press.requiresFrontmost = true
                return press
            }
            return plan("click", action, hit)
        case .pressKey(let combo), .pressKeyAt(_, let combo):
            let canonical = try InputEvents.canonicalCombo(combo)
            let target = remapped.map { ElementTarget.ref(s.ref($0)) } ?? action.keyboardTarget
            let resolved = target.map { CUAAction.pressKeyAt($0, canonical) } ?? .pressKey(canonical)
            return try plan("press_key", resolved, keyboardFocus(), text: canonical)
        case .typeText(let value), .typeTextAt(_, let value):
            let resolved = remapped.map { CUAAction.typeTextAt(.ref(s.ref($0)), value) } ?? action
            return try plan("type", resolved, keyboardFocus(), text: value)
        case .scroll: return plan("scroll", action)
        case .hoverAt(let target, let dwell):
            return try await prepare(.hover(center(target), dwellMs: dwell), state: s)
        case .dragFrom(let target, let to):
            return try await prepare(.drag(from: center(target), to: to), state: s)
        case .hover(let point, let dwell):
            guard (0...10000).contains(dwell) else { throw CUAError.failure("无效的悬停时长") }
            return plan("hover", action, try await backend.hitTest(point, pid: s.pid))
        case .drag(let from, let to):
            let start = try await backend.hitTest(from, pid: s.pid)
            let end = try await backend.hitTest(to, pid: s.pid)
            var drag = plan("drag", action, start, label: "\(start?.label ?? "") \(end?.label ?? "")")
            drag.destination = end
            return drag
        }
    }

    /// Return the exact element to verify if a background press became AXFocus.
    private func send(_ plan: Plan, app: AppSummary, gate: (any CUAStepGate)?, timing: inout StepTiming,
                      willDispatch: (CUAAction) -> Void) async throws -> ElementRef? {
        func authorizedDispatch(_ action: CUAAction, _ descriptor: ActionDescriptor,
                                verifying alternate: Plan? = nil) async throws {
            let checked = alternate ?? plan
            try Task.checkCancellation()
            guard await preflight(descriptor) else { throw CUAError.failure("preflight 拒绝派发 \(descriptor.kind)") }
            // An embedded Return can send a message. Approve all such keys
            // before posting even the first character of this action.
            if descriptor.kind == "type", let text = descriptor.text {
                for character in text where InputEvents.controlKey(character) == "return" {
                    var key = descriptor
                    key.kind = "press_key"
                    key.text = "return"
                    try Task.checkCancellation()
                    guard await preflight(key) else { throw CUAError.failure("preflight 拒绝派发 Return") }
                }
            }
            if let window = pendingWindow {
                pendingWindow = nil
                baseline = sampler?.start(pid: app.pid, window: window)
            }
            try Task.checkCancellation()
            if plan.requiresFrontmost {
                try InputEvents.checkPointerSafety(frontmost: await backend.isFrontmost(pid: app.pid))
            }
            // A confirmation can outlive the UI it referred to, even within one window.
            switch action {
            case .click(let point, _, _):
                if let click = plan.backgroundClick, let pointer = backend as? any BackgroundClickBackend {
                    try await InputEvents.checkLease(options.pointerLeaseValid)
                    willDispatch(action)
                    try await pointer.dispatchBackgroundClick(action, target: click)
                    return
                }
                guard try await backend.hitTest(point, pid: app.pid) == plan.element else { throw CUAError.stale }
            case .hover(let point, _):
                guard try await backend.hitTest(point, pid: app.pid) == plan.element else { throw CUAError.stale }
            case .drag(let from, let to):
                guard try await backend.hitTest(from, pid: app.pid) == checked.element,
                      try await backend.hitTest(to, pid: app.pid) == checked.destination else { throw CUAError.stale }
            default: break
            }
            switch action {
            case .drag, .hover, .click, .scroll: try await InputEvents.checkLease(options.pointerLeaseValid)
            default: try Task.checkCancellation()
            }
            willDispatch(action)
            switch action {
            case .drag, .hover:
                try await InputEvents.$dragLeaseValid.withValue(options.pointerLeaseValid) {
                    try await backend.dispatch(action, pid: app.pid)
                }
            case .scroll:
                let borrowed = timing.decision == "goThenRestore"
                timing.note = try await InputEvents.$pointerBorrowed.withValue(borrowed) {
                    try await backend.dispatchWithNote(action, pid: app.pid)
                }
            default:
                timing.note = try await backend.dispatchWithNote(action, pid: app.pid)
            }
        }
        func focus(_ ref: ElementRef) async throws -> ElementRef {
            var descriptor = plan.descriptor
            descriptor.kind = "focus"
            try await authorizedDispatch(.focus(.ref(ref)), descriptor)
            return ref
        }
        if case .setValue(.ref(let ref), let value) = plan.action, plan.element?.role == "AXSlider" {
            guard let slider = backend as? any SliderBackend, let wanted = Double(value) else {
                throw CUAError.failure("滑块需要可读回的数值")
            }
            let initial = try await slider.slider(ref, pid: app.pid)
            try initial.check(wanted)
            try await authorizedDispatch(plan.action, plan.descriptor)
            if try await slider.readBack(ref, pid: app.pid, before: initial, wanted: wanted, afterDrag: false) {
                return nil
            }
            // AX accepted the value but did nothing. Never inherit background
            // permission for a physical drag, or repeat a partial edit.
            try await enter(gate, need: .pointer, pid: app.pid, timing: &timing)
            let live = try await slider.slider(ref, pid: app.pid)
            if live.matches(wanted, afterDrag: false) { return nil }
            guard live == initial else { throw CUAError.stale("slider") }
            let drag = try live.drag(to: wanted)
            guard case .drag(let from, let to) = drag else { throw CUAError.stale }
            try InputEvents.checkPointerSafety(frontmost: await backend.isFrontmost(pid: app.pid))
            let start = try await backend.hitTest(from, pid: app.pid)
            let end = try await backend.hitTest(to, pid: app.pid)
            guard start?.index == ref.index, end?.index == ref.index else {
                throw CUAError.failure("滑块轨道被遮挡或位置已变化")
            }
            var descriptor = plan.descriptor
            descriptor.kind = "drag"
            let fallback = Plan(action: drag, descriptor: descriptor, element: start, ref: ref, destination: end)
            try await authorizedDispatch(drag, descriptor, verifying: fallback)
            _ = try await slider.readBack(ref, pid: app.pid, before: live, wanted: wanted, afterDrag: true)
            return nil
        }
        if case .press(.ref(let ref)) = plan.action, !plan.requiresFrontmost,
           plan.element?.actions.contains("AXPress") == false, !(await backend.isFrontmost(pid: app.pid)) {
            return try await focus(ref)
        }
        do {
            try await authorizedDispatch(plan.action, plan.descriptor)
            return nil
        } catch CUAError.unsupportedPress {
            // Never retry an ambiguous timeout. Only a definitive unsupported action is safe to replace.
            guard case .press(.ref(let ref)) = plan.action, let e = plan.element else {
                throw CUAError.unsupportedPress
            }
            if !(await backend.isFrontmost(pid: app.pid)) {
                return try await focus(ref)
            }
            guard !e.frame.isEmpty else { throw CUAError.unsupportedPress }
            if timing.need == .background {
                try await enter(gate, need: .foreground, pid: app.pid, timing: &timing)
            }
            let point = CGPoint(x: e.frame.midX, y: e.frame.midY)
            var descriptor = plan.descriptor
            descriptor.kind = "click"
            try await authorizedDispatch(.click(point), descriptor)
            return nil
        }
    }
}

private extension CUAAction {
    func resolvedPointer(_ resolved: CUAAction) -> CUAAction {
        switch self {
        case .hoverAt, .dragFrom: resolved
        default: self
        }
    }

    var explicitRef: ElementRef? {
        switch self {
        case .press(.ref(let ref)), .focus(.ref(let ref)), .setValue(.ref(let ref), _), .axAction(let ref, _),
             .typeTextAt(.ref(let ref), _), .pressKeyAt(.ref(let ref), _),
             .selectText(.ref(let ref), _, _, _, _, _, _), .hoverAt(.ref(let ref), _), .dragFrom(.ref(let ref), _):
            return ref
        default: return nil
        }
    }
}

extension StateDiff {
    static func between(_ before: AppState, _ after: AppState) -> StateDiff {
        func keyed(_ s: AppState) -> [String: UIElementInfo] {
            var counts = [String: Int]()
            var entries = [String: UIElementInfo]()
            for e in s.elements {
                let base = "\(e.role) \(e.identifier ?? e.title ?? e.desc ?? "")"
                counts[base, default: 0] += 1
                entries["\(base)#\(counts[base]!)"] = e
            }
            return entries
        }
        let old = keyed(before), new = keyed(after)
        var diff = StateDiff()
        diff.added = Array(new.keys.filter { old[$0] == nil }.sorted().prefix(12))
        diff.removed = Array(old.keys.filter { new[$0] == nil }.sorted().prefix(12))
        if before.windowTitle != after.windowTitle { diff.changed.append("windowTitle") }
        for key in new.keys.sorted() where diff.changed.count < 12 {
            guard let a = old[key], let b = new[key] else { continue }
            var fields = [String]()
            if a.value != b.value { fields.append("value") }
            if a.selectionRange != b.selectionRange || a.selectedText != b.selectedText { fields.append("selection") }
            if a.focused != b.focused { fields.append("focused") }
            if a.enabled != b.enabled { fields.append("enabled") }
            if a.title != b.title { fields.append("title") }
            if a.frame != b.frame { fields.append("frame") }
            if !fields.isEmpty { diff.changed.append("\(key) \(fields.joined(separator: ","))") }
        }
        return diff
    }
}
