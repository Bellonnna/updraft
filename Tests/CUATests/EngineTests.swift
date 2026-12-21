import XCTest
@testable import CUA
import UpdraftCore

private actor MockAX: AXBackend, SliderBackend {
    enum Effect { case immediate, notification, silent, never, unsupportedPress, staleAfterTyping, staleDuringKey, unverifiable }

    private let effect: Effect
    private let allowCount: Int
    private let probeResult: Bool?
    private let invalidateAfterWrite: Bool
    private(set) var reads = 0
    private(set) var probes: [ElementRef?] = []
    private var version: UInt64 = 1
    private var invalidateNextRead = false
    private var text = ""
    private(set) var selection: NSRange?
    private var selected: String? {
        selection.map { (text as NSString).substring(with: $0) }
    }
    private var moved = false
    private var truncated = false
    private var secure = false
    private var secureInput = false
    private var frontmost = true
    private var thumbnail = false
    private var webApp = false
    func setThumbnail(web: Bool) { thumbnail = true; webApp = web; frontmost = false }
    private var controls: [UIElementInfo] = []
    private var sliderValue = 0.0
    private var ignoreSliderWrite = true
    private var scrubResult = 15.99
    func configureSlider(ignoreWrite: Bool, result: Double) {
        ignoreSliderWrite = ignoreWrite
        scrubResult = result
        controls = [.init(index: 0, role: "AXSlider", value: "0",
                          frame: CGRect(x: 20, y: 10, width: 324, height: 16))]
    }
    func slider(_ ref: ElementRef, pid: pid_t) throws -> SliderState {
        guard let row = controls.first, row.role == "AXSlider" else { throw CUAError.stale }
        return .init(value: sliderValue, minimum: 0, maximum: 60, frame: row.frame)
    }
    func setControls(_ elements: [UIElementInfo]) { controls = elements }
    private(set) var focusChecks = [ElementRef]()
    private var notify: (@Sendable () -> Void)?
    private(set) var approvals: [ActionDescriptor] = []
    private(set) var writes: [CUAAction] = []
    private(set) var checks: [Bool] = []
    private(set) var observedAtDispatch = false

    init(_ effect: Effect = .immediate, allowCount: Int = .max,
         probeResult: Bool? = nil, invalidateAfterWrite: Bool = false) {
        self.effect = effect
        self.allowCount = allowCount
        self.probeResult = probeResult
        self.invalidateAfterWrite = invalidateAfterWrite
    }

    nonisolated func engine() -> CUAEngine {
        CUAEngine(backend: self) { await self.approve($0) }
    }

    private func approve(_ action: ActionDescriptor) -> Bool {
        approvals.append(action)
        return approvals.count <= allowCount
    }

    nonisolated func listApps() -> [AppSummary] {
        [.init(pid: 42, bundleID: "test.editor", name: "Editor")]
    }

    private var button: UIElementInfo {
        .init(index: 1, role: "AXButton", title: "Send", identifier: "send",
              frame: CGRect(x: 50, y: 10, width: 40, height: 20), actions: ["AXPress"])
    }

    func replaceElements() { version += 1 }
    func load(_ value: String) { text = value; selection = nil }
    func moveButton() { moved = true }
    func truncate() { truncated = true }
    func makeSecure() { secure = true }
    func enableSecureInput() { secureInput = true }
    func background() { frontmost = false }
    func isFrontmost(pid: pid_t) async -> Bool { frontmost }
    func isFocused(_ ref: ElementRef, pid: pid_t) async throws -> Bool {
        focusChecks.append(ref)
        return effect != .never
    }
    func secureInputEnabled() async -> Bool { secureInput }

    func read(_ app: AppSummary, maxElements: Int) throws -> AppState {
        reads += 1
        if invalidateNextRead {
            invalidateNextRead = false
            throw CUAError.stale
        }
        let editor = UIElementInfo(index: 0, role: "AXTextArea", subrole: secure ? "AXSecureTextField" : nil,
                                   value: String(text.prefix(8)),
                                   identifier: "body", frame: CGRect(x: 0, y: 100, width: 200, height: 200),
                                   focused: true, selectedText: selected, selectionRange: selection)
        if !controls.isEmpty {
            return AppState(app: app, windowTitle: "Draft", stateVersion: version, elements: controls)
        }
        var state = AppState(app: app, windowTitle: "Draft", stateVersion: version,
                        elements: Array([editor, button].prefix(maxElements)), truncated: truncated || maxElements < 2,
                        windowID: 987654, windowNumber: 72, windowVisible: frontmost)
        state.isWindowThumbnail = thumbnail
        state.isBackgroundWebProcess = webApp
        return state
    }

    func probe(_ e: Expectation, pid: pid_t, hint: ElementRef?) async throws -> Bool? {
        probes.append(hint)
        if case .gone = e, truncated { return nil }
        if effect == .notification, probes.count <= 2, probeResult != nil {
            notify?()
            return false
        }
        return probeResult
    }

    func canReuse(_ ref: ElementRef, after hint: ElementRef, pid: pid_t) async throws -> Bool {
        hint.stateVersion == version && ref.stateVersion == version
    }

    func observe(pid: pid_t, ref: ElementRef?, notify: @escaping @Sendable () -> Void)
        -> @Sendable () async -> Void {
        self.notify = notify
        return { await self.removeObserver() }
    }

    private func removeObserver() { notify = nil }

    func hitTest(_ point: CGPoint, pid: pid_t) -> UIElementInfo? {
        if let row = controls.first(where: { $0.frame.contains(point) }) { return row }
        return !moved && button.frame.contains(point) ? button : nil
    }

    func dispatchWithNote(_ action: CUAAction, pid: pid_t) async throws -> String? {
        try dispatch(action, pid: pid)
        return effect == .unverifiable ? LiteralTyping.Verification.unverifiable.note : nil
    }

    func dispatch(_ action: CUAAction, pid: pid_t) throws {
        observedAtDispatch = notify != nil
        writes.append(action)
        switch action {
        case .press(.ref) where effect == .unsupportedPress: throw CUAError.unsupportedPress
        case .setValue(.ref(let ref), let value):
            guard ref == ElementRef(index: 0, stateVersion: version) else { throw CUAError.stale }
            if controls.first?.role == "AXSlider" {
                if !ignoreSliderWrite { sliderValue = Double(value) ?? 0 }
                return
            }
            load(value)
            if invalidateAfterWrite { version += 1 }
        case .selectText(.ref(let ref), let needle, let occurrence, let before, let after, let prefix, let suffix):
            guard ref == ElementRef(index: 0, stateVersion: version) else { throw CUAError.stale }
            selection = try TextSelection.range(in: text, text: needle, occurrence: occurrence,
                                                before: before, after: after, prefix: prefix, suffix: suffix)
        case .typeText(let value), .typeTextAt(_, let value):
            if effect == .staleAfterTyping {
                load(value)
                version += 1
                invalidateNextRead = true
            }
        case .pressKey, .pressKeyAt:
            if effect == .staleDuringKey { throw CUAError.stale }
        case .drag: sliderValue = scrubResult
        case .click, .press(.ref), .focus(.ref), .hover, .scroll: break
        default: throw CUAError.failure("Unexpected or unresolved mock action")
        }
    }

    func verifiedSelection(_ ref: ElementRef, pid: pid_t, text: String) -> String? {
        textEquals(ref, pid: pid, text: text, selected: true) ? selected : nil
    }

    func textEquals(_ ref: ElementRef, pid: pid_t, text: String, selected: Bool) -> Bool {
        checks.append(selected)
        if let e = controls.first(where: { $0.index == ref.index }) {
            return (selected ? e.selectedText : e.value) == text
        }
        switch effect {
        case .notification where checks.count <= 2:
            // A change during the check must be retained until the next wait.
            notify?()
            return false
        case .silent where checks.count == 1: return false
        case .never: return false
        default:
            if ref.index == 1 { return text == "unfocused" }
            return ref.index == 0 && (selected ? TextSelection.equals(self.selected ?? self.text, text) : self.text == text)
        }
    }
}

private actor TestStepGate: CUAStepGate {
    let presence: Presence
    private(set) var needs: [StepNeed] = []
    private(set) var finished = false
    init(_ presence: Presence) { self.presence = presence }
    func enter(_ need: StepNeed, pid: pid_t) -> ActDecision {
        needs.append(need)
        return ActPolicy.decide(need, presence)
    }
    func finish() { finished = true }
}

@MainActor
final class EngineTests: XCTestCase {
    func testStepNeedUsesLiveWindowAndAction() {
        var state = AppState(app: .init(pid: 42, bundleID: nil, name: "Test"), windowTitle: nil,
                             stateVersion: 1, elements: [], windowVisible: true)
        let ref = ElementRef(index: 0, stateVersion: 1)
        let target = ElementTarget.ref(ref)
        let ax: [CUAAction] = [.press(target), .setValue(target, "x"), .selectText(target, "x"),
                               .focus(target), .typeText("x"), .pressKey("tab"), .axAction(ref, name: "AXPress")]
        for (web, hidden, expected) in [(false, true, StepNeed.background), (true, false, .background),
                                         (true, true, .foreground)] {
            state.isWebProcess = web
            state.isWebWindowHidden = hidden && web
            state.isWindowThumbnail = hidden
            for action in ax { XCTAssertEqual(CUAEngine.need(for: action, target: state), expected) }
            XCTAssertEqual(CUAEngine.need(for: .click(.zero), target: state), .foreground)
            // Scrolling lands under the pointer, so a borrowed screen must be allowed to move it.
            for action in [CUAAction.hover(.zero), .hoverAt(target), .drag(from: .zero, to: .zero),
                           .dragFrom(target, to: .zero), .scroll(dx: 1, dy: 1)] {
                XCTAssertEqual(CUAEngine.need(for: action, target: state), .pointer)
            }
        }
    }

    func testPointerSelectorsResolveAfterGateAndDeniedStepNeverDispatches() async {
        let button = ElementTarget.selector(.init(role: "AXButton"))
        let end = CGPoint(x: 200, y: 100)
        let steps = [ActStep(.hoverAt(button)), ActStep(.dragFrom(button, to: end))]
        let ax = MockAX(), gate = TestStepGate(.away)
        let report = await ax.engine().act(steps, in: app, gate: gate)
        XCTAssertEqual(report.completed, 2, report.reason ?? "")
        let actions = await ax.writes
        guard actions.count == 2, case .hover(let point, 400) = actions[0],
              case .drag(let from, let to) = actions[1] else { return XCTFail("Missing pointer actions") }
        XCTAssertEqual(point, CGPoint(x: 70, y: 20))
        XCTAssertEqual(from, point)
        XCTAssertEqual(to, end)
        XCTAssertTrue(CUAToolSchema.reportText(report, total: 2).contains("need=pointer decision=goThenRestore"))
        let busy = TestStepGate(.busy(fullscreen: false))
        let blocked = await ax.engine().act(steps, in: app, gate: busy)
        XCTAssertEqual(blocked.failedIndex, 0)
        XCTAssertTrue(blocked.reason?.contains("鼠标") == true)
        XCTAssertEqual(blocked.timings.first?.decision, "waitForUser")
        let finished = await busy.finished, writes = await ax.writes
        XCTAssertTrue(finished)
        XCTAssertEqual(writes.count, 2)
    }

    func testUnsupportedAXPressCannotBypassBusyGateViaCoordinateFallback() async {
        let ax = MockAX(.unsupportedPress), gate = TestStepGate(.busy(fullscreen: false))
        let report = await ax.engine().act([ActStep(send)], in: app, gate: gate)
        let needs = await gate.needs, writes = await ax.writes
        XCTAssertEqual(needs, [.background, .foreground])
        XCTAssertEqual(writes.count, 1)
        XCTAssertEqual(report.failedIndex, 0)
        XCTAssertEqual(report.timings.first?.decision, "waitForUser")
    }

    func testSliderSilentWriteEscalatesOnlyWhenNeededAndVerifiesDrag() async {
        let step = ActStep(.setValue(.selector(.init(role: "AXSlider")), "15"))
        for (ignored, presence, result, success) in [
            (false, Presence.busy(fullscreen: false), 0.0, true),
            (true, .busy(fullscreen: false), 0, false),
            (true, .away, 15.99, true), (true, .away, 0, false), (true, .away, 40, false)
        ] {
            let ax = MockAX(), gate = TestStepGate(presence)
            await ax.configureSlider(ignoreWrite: ignored, result: result)
            let report = await ax.engine().act([step], in: app, gate: gate)
            XCTAssertEqual(report.completed, success ? 1 : 0, report.reason ?? "")
            let needs = await gate.needs, writes = await ax.writes, finished = await gate.finished
            XCTAssertTrue(finished)
            XCTAssertEqual(needs, ignored ? [.background, .pointer] : [.background])
            if ignored && presence == .away {
                guard writes.count == 2, case .drag(let from, let to) = writes[1] else {
                    XCTFail("No drag"); continue
                }
                XCTAssertEqual(from, CGPoint(x: 21, y: 18))
                XCTAssertEqual(to, CGPoint(x: 101, y: 18))
            } else { XCTAssertEqual(writes.count, 1) }
        }
    }
    func testUnverifiableWriteSucceedsWithVisibleNote() async {
        let ax = MockAX(.unverifiable)
        let report = await ax.engine().act([ActStep(.typeText("text"))], in: .pid(42))
        XCTAssertEqual(report.completed, 1)
        XCTAssertNil(report.failedIndex)
        XCTAssertTrue(CUAToolSchema.reportText(report, total: 1).contains("无法核实"))
        let actions = await ax.writes
        XCTAssertEqual(actions.count, 1)
    }

    func testTypedReturnRequiresApprovalBeforeAnyDispatch() async {
        let ax = MockAX(allowCount: 2)
        let action = CUAAction.typeTextAt(.ref(.init(index: 0, stateVersion: 1)), "a\r\nb\t\n")
        let report = await ax.engine().act([ActStep(action)], in: .pid(42))
        XCTAssertEqual(report.completed, 0)
        let approvals = await ax.approvals
        XCTAssertEqual(approvals.map(\.kind), ["type", "press_key", "press_key"])
        XCTAssertEqual(approvals.compactMap(\.text), ["a\r\nb\t\n", "return", "return"])
        XCTAssertTrue(approvals.allSatisfy { $0.appBundleID == "test.editor" })
        let writes = await ax.writes
        XCTAssertTrue(writes.isEmpty)
    }

    func testStepStreamPreservesRequestedCoordinatesAndDoesNotReadAX() async throws {
        let ax = MockAX(), engine = ax.engine()
        let point = CGPoint(x: 55, y: 15), end = CGPoint(x: -110, y: 50)
        let report = await engine.act([
            ActStep(.press(.selector(.init(role: "AXButton")))),
            ActStep(.click(point)), // optimized to AXPress, but still a coordinate step
            ActStep(.typeText("private text")), ActStep(.pressKey("return")),
            ActStep(.drag(from: point, to: end))
        ], in: .pid(42))
        XCTAssertEqual(report.completed, 5, report.reason ?? "")
        let reads = await ax.reads
        XCTAssertEqual(reads, 5)
        await engine.close()
        var events: [CUAStepEvent] = []
        for await event in engine.steps { events.append(event) }
        XCTAssertEqual(events.count, 10)
        guard events.count == 10 else { return }
        for i in stride(from: 0, to: events.count, by: 2) {
            XCTAssertEqual(events[i].phase, .willDispatch)
            XCTAssertEqual(events[i+1], events[i].done(ok: true))
            XCTAssertEqual(events[i].pid, 42)
            XCTAssertTrue(events[i].isVisible)
        }
        XCTAssertEqual(events.map(\.id), [1,1,2,2,3,3,4,4,5,5])
        XCTAssertEqual(events.filter { $0.phase == .willDispatch }.map(\.kind),
                       [.press, .click, .typeText, .pressKey, .drag])
        XCTAssertEqual(events[0].rect, CGRect(x: 50, y: 10, width: 40, height: 20))
        XCTAssertEqual(events[2].point, point)
        XCTAssertNil(events[2].rect)
        XCTAssertEqual(events[4].rect, CGRect(x: 0, y: 100, width: 200, height: 200))
        XCTAssertEqual(events[6].rect, events[4].rect)
        XCTAssertEqual(events[8].from, point)
        XCTAssertEqual(events[8].point, end)
        let data = try JSONEncoder().encode(events)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private text"))
    }

    func testFailedStepAndBackgroundTargetsAreReportedWithoutRetryEvents() async {
        let ax = MockAX(.unsupportedPress)
        await ax.background()
        let engine = ax.engine()
        let report = await engine.act([ActStep(send, expect: .exists(.init(role: "Missing")), timeoutMs: 0)],
                                      in: .pid(42))
        XCTAssertEqual(report.failedIndex, 0)
        await engine.close()
        var events: [CUAStepEvent] = []
        for await event in engine.steps { events.append(event) }
        XCTAssertEqual(events.map(\.phase), [.willDispatch, .done(ok: false)])
        XCTAssertTrue(events.allSatisfy { !$0.isVisible && $0.kind == .press })
        let reads = await ax.reads
        XCTAssertEqual(reads, 2)
    }

    func testOffscreenTargetsHaveNoVisibleCursor() {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let state = AppState(app: .init(pid: 42, bundleID: nil, name: "Test"), windowTitle: nil,
                             stateVersion: 1, elements: [], windowFrame: bounds, displayFrames: [bounds])
        let point = CGPoint(x: -200, y: 10)
        let button = UIElementInfo(index: 0, role: "AXButton", frame: CGRect(origin: point, size: CGSize(width: 40, height: 20)))
        XCTAssertFalse(CUAStepEvent(id: 1, action: send, state: state, element: button).isVisible)
        XCTAssertFalse(CUAStepEvent(id: 2, action: .click(point), state: state, element: nil).isVisible)
    }

    func testBackgroundWebPressWithoutExpectationReportsUnverifiedAndSkipsProgress() async throws {
        for web in [true, false] {
            let ax = MockAX(probeResult: true)
            await ax.setThumbnail(web: web)
            let engine = CUAEngine(backend: ax, progressSource: { _, _ in
                XCTFail("Thumbnail must not become a progress frame")
                return nil
            }) { _ in true }
            let state = try await engine.state(of: app)
            XCTAssertTrue(engine.describe(state).contains("缩略图"))
            let report = await engine.act([ActStep(send)], in: app)
            XCTAssertEqual(report.completed, 1)
            XCTAssertNil(report.screenChanged)
            let message = CUAToolSchema.reportText(report, total: 1)
            XCTAssertEqual(message.hasPrefix("已派发"), web)
            XCTAssertEqual(message.contains("效果未核实"), web)
            let verified = await engine.act([ActStep(send, expect: .exists(editor))], in: app)
            XCTAssertEqual(verified.completed, 1)
            XCTAssertNil(verified.timings.first?.note)
            let writes = await ax.writes
            XCTAssertEqual(writes.count, 2)
        }
    }

    func testKnownThumbnailSuppressesCursorOnlyForMatchingWindow() async throws {
        let ax = MockAX()
        let engine = CUAEngine(backend: ax, snapshotSource: { _, id in
            WindowSnapshot(jpeg: Data(), windowID: id, windowTitle: "Draft",
                           axSize: CGSize(width: 627, height: 877), scSize: CGSize(width: 53, height: 108),
                           isOnScreen: true)
        }) { _ in true }
        for id: CGWindowID in [72, 99] {
            do {
                _ = try await engine.windowSnapshot(pid: 42, windowID: id)
                XCTFail("Thumbnail returned for grounding")
            } catch let error as WindowSnapshots.ThumbnailError {
                XCTAssertEqual(error.windowID, id)
                XCTAssertTrue(error.description.contains("缩略图"))
            }
            _ = await engine.act([ActStep(send)], in: app)
        }
        await engine.close()
        var events: [CUAStepEvent] = []
        for await event in engine.steps { events.append(event) }
        XCTAssertEqual(events.map(\.isVisible), [false, false, true, true])
        let reads = await ax.reads
        XCTAssertEqual(reads, 2)
    }

    func testSlowConsumerCannotBlockDispatchOrVerification() async {
        let ax = MockAX(probeResult: true), engine = ax.engine()
        let stream = engine.steps
        let observer = Task {
            for await _ in stream {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        defer { observer.cancel() }
        let batch = Array(repeating: ActStep(.pressKey("return"), expect: .exists(editor)), count: 80)
        let start = ContinuousClock.now
        let report = await engine.act(batch, in: .pid(42))
        let elapsed = start.duration(to: .now)
        XCTAssertEqual(report.completed, batch.count)
        XCTAssertLessThan(elapsed, .seconds(1))
        let reads = await ax.reads, probes = await ax.probes
        XCTAssertEqual(reads, batch.count)
        XCTAssertEqual(probes.count, batch.count)
        await engine.close()
    }

    func testSnapshotUsesAXWindowNumberAndReportsActualWindow() async throws {
        let engine = CUAEngine(backend: MockAX(), snapshotSource: { pid, preferred in
            if pid == 43 { XCTAssertNil(preferred) }
            return WindowSnapshot(jpeg: Data([UInt8(preferred ?? 0)]), windowID: 72, windowTitle: "Draft")
        }) { _ in false }
        let state = try await engine.state(of: .pid(42))
        let jpeg = try await engine.windowSnapshot(pid: state.pid)
        XCTAssertEqual(jpeg, Data([72]))
        let fallback = try await engine.windowSnapshotWithMetadata(pid: state.pid, windowID: 99)
        XCTAssertEqual(fallback.jpeg, Data([99]))
        XCTAssertEqual(fallback.windowID, state.windowNumber)
        XCTAssertEqual(fallback.windowTitle, state.windowTitle)
        _ = try await engine.windowSnapshot(pid: 43)
    }

    private let app = AppTarget.pid(42)
    private let editor = UISelector(role: "AXTextArea", identifier: "body")
    private let send = CUAAction.press(.selector(.init(role: "AXButton", titleContains: "send")))
    private let sample = "Longer than the preview"

    func testBackgroundEditorPressFocusesThenTypesAndSaves() async {
        let ax = MockAX()
        await ax.background()
        let report = await ax.engine().act([ActStep(.press(.selector(editor))), ActStep(.typeText("后台输入")),
                                            ActStep(.pressKey("cmd+s"))], in: app)
        XCTAssertEqual(report.completed, 3, report.reason ?? "")
        let checks = await ax.focusChecks, approvals = await ax.approvals
        XCTAssertEqual(checks, [ElementRef(index: 0, stateVersion: 1)])
        XCTAssertEqual(approvals.map(\.kind), ["focus", "type", "press_key"])
    }

    func testBackgroundKeyboardRefreshesAfterTypingWithAndWithoutSelector() async throws {
        let selector = ["role": "AXTextArea"]
        let batches: [[[String: Any]]] = [
            [["type": "click", "index": 0, "version": 1],
             ["type": "type_text", "value": "Updraft 对比测试"], ["type": "press_key", "value": "return"]],
            [["type": "press_key", "value": "return", "selector": selector],
             ["type": "type_text", "value": "Hello", "selector": selector],
             ["type": "press_key", "value": "return", "selector": selector]]
        ]
        for batch in batches {
            let ax = MockAX(.staleAfterTyping)
            await ax.background()
            let engine = ax.engine()
            let report = await engine.act(try CUAToolSchema.steps(batch), in: app)
            XCTAssertEqual(report.completed, 3, report.reason ?? "")
            XCTAssertEqual(report.timings.map(\.fullReads), [1, 2, 0])
            for type in ["press_key", "type_text"] {
                let stale = try CUAToolSchema.action(["type": type, "value": "return", "index": 0, "version": 1])
                let rejected = await engine.act([ActStep(stale)], in: app)
                XCTAssertTrue(rejected.reason?.contains("编号已过期") == true)
                let wrong = try CUAToolSchema.action(["type": type, "value": "return", "selector": ["role": "AXButton"]])
                let mismatch = await engine.act([ActStep(wrong)], in: app)
                XCTAssertTrue(mismatch.reason?.contains("selector") == true)
            }
            let writes = await ax.writes
            XCTAssertEqual(writes.count, 3)
        }
    }

    func testKeyboardAllowsEditingButRejectsChangedIdentityAndNeverReplays() async {
        let prior = UIElementInfo(index: 1, role: "AXTextArea", value: "", identifier: "body", focused: true)
        let current = UIElementInfo(index: 2, role: "AXTextArea", value: "Hello", identifier: "body",
                                    frame: CGRect(x: 0, y: 10, width: 200, height: 200), focused: true)
        XCTAssertNoThrow(try InputEvents.checkKeyboardFocus(current, prior: prior, target: .selector(editor)))
        let other = UIElementInfo(index: 1, role: "AXTextArea", identifier: "other", focused: true)
        XCTAssertThrowsError(try InputEvents.checkKeyboardFocus(other, prior: prior, target: nil))
        let ax = MockAX(.staleDuringKey)
        let report = await ax.engine().act([ActStep(.pressKey("return"))], in: app)
        XCTAssertTrue(report.reason?.contains("焦点") == true)
        let writes = await ax.writes
        XCTAssertEqual(writes.count, 1)
    }

    func testSelectTextPrefersExactThenVerifiesActualCapitalization() async throws {
        let ax = MockAX(), engine = ax.engine()
        let prefix = "中文🌊"
        await ax.load(prefix + "Hello world")
        let step = ActStep(.selectText(nil, "hello world"),
                           expect: .selectedTextEquals(editor, "hello world"), timeoutMs: 0)
        let report = await engine.act([step], in: app)
        XCTAssertEqual(report.completed, 1, report.reason ?? "")
        XCTAssertEqual(report.timings.first?.selectedText, "Hello world")
        XCTAssertTrue(CUAToolSchema.reportText(report, total: 1).contains("实际选中 \"Hello world\""))
        let selection = await ax.selection
        XCTAssertEqual(selection, NSRange(location: prefix.utf16.count, length: 11))
        let source = "Hello hello HELLO"
        XCTAssertEqual(try TextSelection.range(in: source, text: "hello", occurrence: 1, before: false, after: false),
                       NSRange(location: 6, length: 5))
        XCTAssertEqual(try TextSelection.range(in: source, text: "hello", occurrence: 3, before: false, after: true),
                       NSRange(location: 17, length: 0))
        XCTAssertFalse(TextSelection.equals("Hello world!", "hello world"))
    }

    func testBackgroundPressFallbackReauthorizesAndVerifiesExactRef() async {
        let ax = MockAX(.unsupportedPress)
        await ax.background()
        let result = await ax.engine().act([ActStep(send)], in: app)
        XCTAssertEqual(result.completed, 1, result.reason ?? "")
        let approvals = await ax.approvals, checks = await ax.focusChecks
        XCTAssertEqual(approvals.map(\.kind), ["press", "focus"])
        XCTAssertEqual(checks, [ElementRef(index: 1, stateVersion: 1)])
        let blocked = MockAX(.unsupportedPress, allowCount: 1)
        await blocked.background()
        let denied = await blocked.engine().act([ActStep(send)], in: app)
        XCTAssertEqual(denied.failedIndex, 0)
        let writes = await blocked.writes
        XCTAssertEqual(writes.count, 1)
    }

    func testBackgroundFocusFailureStopsBeforeTyping() async {
        let ax = MockAX(.never)
        await ax.background()
        let result = await ax.engine().act([ActStep(.press(.selector(editor)), timeoutMs: 0),
                                            ActStep(.typeText("ignored"))], in: app)
        XCTAssertEqual(result.failedIndex, 0)
        XCTAssertEqual(result.reason, "后台聚焦校验失败")
        let writes = await ax.writes
        XCTAssertEqual(writes.count, 1)
    }

    func testBackgroundCoordinateActionsStayBlockedEvenWhenAXPressIsSupported() async {
        let ax = MockAX(), engine = ax.engine()
        await ax.background()
        let point = CGPoint(x: 55, y: 15)
        for action in [CUAAction.click(point), .drag(from: point, to: .zero), .scroll(dx: 0, dy: -1)] {
            let report = await engine.act([ActStep(action)], in: app)
            XCTAssertEqual(report.completed, 0)
            XCTAssertTrue(report.reason?.contains("改用元素 index/selector，或 select_text") == true)
        }
        let writes = await ax.writes
        XCTAssertTrue(writes.isEmpty)
        let report = await engine.act([ActStep(send)], in: app)
        XCTAssertEqual(report.completed, 1)
        let approvals = await ax.approvals
        XCTAssertEqual(approvals.map(\.kind), ["press"])
    }

    func testSelectTextUsesFullUTF16AndVerifiesBeforeBold() async throws {
        let ax = MockAX(), prefix = String(repeating: "甲", count: 180) + "🌊行\n中👩‍💻"
        await ax.load(prefix + "🌊行")
        let engine = ax.engine()
        let steps = try CUAToolSchema.steps([
            ["type": "select_text", "text": "🌊行", "occurrence": 2],
            ["type": "press_key", "value": "cmd+b"]
        ])
        let report = await engine.act(steps, in: app)
        XCTAssertEqual(report.completed, 2, report.reason ?? "")
        let range = await ax.selection
        XCTAssertEqual(range, NSRange(location: prefix.utf16.count, length: 3))
        let checks = await ax.checks, approvals = await ax.approvals
        XCTAssertEqual(checks, [true])
        XCTAssertEqual(approvals.map(\.kind), ["select_text", "press_key"])
        let state = try await engine.state(of: app)
        XCTAssertTrue(engine.describe(state).contains("selected=\"🌊行\""))
    }

    func testContextSelectionRejectsAmbiguityAndCountsAnchoredQuotes() async throws {
        let ax = MockAX(), engine = ax.engine()
        let before = "旁例：猫。\n甲🌊猫。\n乙🌊猫！\n丙🌊"
        await ax.load(before + "猫。")
        var step: [String: Any] = ["type": "select_text", "value": "猫", "prefix": "🌊", "suffix": "。"]
        let failed = await engine.act(try CUAToolSchema.steps([step]), in: app)
        XCTAssertEqual(failed.failedIndex, 0)
        XCTAssertTrue(failed.reason?.contains("选中目标不唯一（2 处）") == true)
        XCTAssertTrue(failed.reason?.contains("甲🌊猫") == true)
        XCTAssertTrue(failed.reason?.contains("丙🌊猫") == true)
        let initial = await ax.selection
        XCTAssertNil(initial)
        step["occurrence"] = 2
        let success = await engine.act(try CUAToolSchema.steps([step]), in: app)
        XCTAssertEqual(success.completed, 1, success.reason ?? "")
        let range = await ax.selection
        XCTAssertEqual(range, NSRange(location: before.utf16.count, length: 1))
    }

    func testBeforeAfterPlaceCaretAndDescribeOffset() async throws {
        let ax = MockAX()
        await ax.load("甲🌊乙")
        let engine = ax.engine()
        for (key, offset) in [("before", 1), ("after", 3)] {
            let action = try CUAToolSchema.action(["type": "select_text", "value": "🌊", key: true,
                                                   "selector": ["identifier": "body"]])
            let report = try await engine.perform(action, in: app)
            XCTAssertEqual(report.completed, 1, report.reason ?? "")
            let state = try await engine.state(of: app)
            XCTAssertEqual(state.elements[0].selectionRange, NSRange(location: offset, length: 0))
            XCTAssertTrue(engine.describe(state).contains("caret=\(offset)"))
            XCTAssertFalse(engine.describe(state).contains("selected="))
        }
    }

    func testSelectionMissHasBoundedPreviewAndSecureTextStaysHidden() async {
        let ax = MockAX(), prefix = String(repeating: "好", count: 80)
        await ax.load(prefix + "private")
        let engine = ax.engine()
        let steps = [ActStep(.selectText(nil, "missing"))]
        let miss = await engine.act(steps, in: app)
        XCTAssertEqual(miss.failedIndex, 0)
        XCTAssertTrue(miss.reason?.contains("未找到文本") == true)
        XCTAssertTrue(miss.reason?.contains(prefix) == true)
        XCTAssertFalse(miss.reason?.contains("private") == true)
        await ax.makeSecure()
        let secure = await engine.act(steps, in: app)
        XCTAssertEqual(secure.failedIndex, 0)
        XCTAssertFalse(secure.reason?.contains(prefix) == true)
        let writes = await ax.writes
        XCTAssertEqual(writes.count, 1)
    }

    func testImplicitSelectionCheckStopsBatchAndCannotBeBypassedByExpect() async {
        let ax = MockAX(.never)
        await ax.load("second")
        let report = await ax.engine().act([
            ActStep(.selectText(nil, "second"), expect: .exists(editor), timeoutMs: 0),
            ActStep(.pressKey("cmd+b"))
        ], in: app)
        XCTAssertEqual(report.failedIndex, 0)
        XCTAssertEqual(report.reason, "选区校验失败")
        let writes = await ax.writes
        XCTAssertEqual(writes.count, 1)
    }

    func testTextExpectationsDefaultToFocusedAndDescriptionTruncates() async throws {
        let ax = MockAX(), needle = String(repeating: "🌊", count: 61)
        let engine = ax.engine()
        await ax.load(needle + "x")
        for (type, value) in [("selected_text_equals", needle), ("value_equals", needle + "x")] {
            let expectation = try CUAToolSchema.expectation(["type": type, "value": value])
            let result = await engine.act([ActStep(.selectText(nil, needle), expect: expectation, timeoutMs: 0)], in: app)
            XCTAssertEqual(result.completed, 1)
            let invalid = try CUAToolSchema.expectation(["type": type, "value": "unfocused"])
            let failure = await engine.act([ActStep(.pressKey("cmd+a"), expect: invalid, timeoutMs: 0)], in: app)
            XCTAssertEqual(failure.failedIndex, 0)
        }
        let state = try await engine.state(of: app)
        XCTAssertTrue(engine.describe(state).contains("selected=\"\(needle.prefix(60))\""))
    }

    private func write(timeout: Int = 500) -> ActStep {
        ActStep(.setValue(.selector(editor), sample), expect: .valueEquals(editor, sample), timeoutMs: timeout)
    }

    func testSecureInputStopsKeyboardBeforePreflightButAllowsOrdinaryAXWrite() async {
        let ax = MockAX()
        await ax.enableSecureInput()
        let engine = ax.engine()
        for action in [CUAAction.typeText("secret"), .pressKey("cmd+a")] {
            let report = await engine.act([ActStep(action)], in: app)
            XCTAssertEqual(report.reason, "系统处于安全输入状态（如密码框），已拒绝键盘注入")
        }
        let approvals = await ax.approvals
        let writes = await ax.writes
        XCTAssertTrue(approvals.isEmpty)
        XCTAssertTrue(writes.isEmpty)
        let allowed = await engine.act([write()], in: app)
        XCTAssertEqual(allowed.completed, 1)
    }

    func testSecureFieldRefusesSetValueEvenWithApproval() async {
        let ax = MockAX()
        await ax.makeSecure()
        let report = await ax.engine().act([write()], in: app)
        XCTAssertEqual(report.failedIndex, 0)
        XCTAssertTrue(report.reason?.contains("安全文本框") == true)
        let writes = await ax.writes
        XCTAssertTrue(writes.isEmpty)
    }

    func testDeniedActionNeverDispatched() async throws {
        let ax = MockAX(allowCount: 0)
        let report = try await ax.engine().perform(send, in: app)
        XCTAssertEqual(report.completed, 0)
        XCTAssertEqual(report.failedIndex, 0)
        XCTAssertNotNil(report.reason)
        let approvals = await ax.approvals
        XCTAssertEqual(approvals.first?.appBundleID, "test.editor")
        XCTAssertTrue(approvals.first?.targetLabel?.contains("Send") == true)
        let writes = await ax.writes
        XCTAssertTrue(writes.isEmpty)
    }

    func testBatchStopsOnDeniedStepAndKeepsDiff() async {
        let ax = MockAX(allowCount: 1)
        let report = await ax.engine().act([write(), ActStep(send), write()], in: .name("Editor"))
        XCTAssertEqual(report.completed, 1)
        XCTAssertEqual(report.failedIndex, 1)
        XCTAssertFalse(report.diff.changed.isEmpty)
        let approvals = await ax.approvals
        let writes = await ax.writes
        XCTAssertEqual(approvals.count, 2)
        XCTAssertEqual(writes.count, 1)
    }

    func testStaleRefDoesNotRedirectToNewElementAtSameIndex() async throws {
        let ax = MockAX()
        let engine = ax.engine()
        let first = try await engine.state(of: .bundleID("test.editor"))
        await ax.replaceElements()
        let report = await engine.act([ActStep(.press(.ref(first.ref(1))))], in: app)
        XCTAssertEqual(report.failedIndex, 0)
        XCTAssertTrue(report.reason?.contains("selector") == true)
        let writes = await ax.writes
        XCTAssertTrue(writes.isEmpty)
    }

    func testImmediateCheckUsesFullTextAndSelectedText() async {
        let ax = MockAX()
        let select = ActStep(.pressKey("cmd+a"), expect: .selectedTextEquals(editor, sample))
        let report = await ax.engine().act([write(), select], in: app)
        XCTAssertEqual(report.completed, 2)
        XCTAssertEqual(report.timings.count, 2)
        let checks = await ax.checks
        XCTAssertEqual(checks, [false, true])
    }

    func testDescriptionLabelsWorkForEverySelectorExpectation() async {
        let ax = MockAX()
        await ax.setControls([
            .init(index: 18, role: "AXCheckBox", value: "1", desc: "粗体"),
            .init(index: 19, role: "AXTextArea", value: "abc", desc: "正文", focused: true, selectedText: "b")
        ])
        let bold = UISelector(role: "AXCheckBox", titleContains: "粗体", valueContains: "1")
        let body = UISelector(role: "AXTextArea", titleContains: "正文")
        let engine = ax.engine()
        let conditions: [Expectation] = [.exists(bold), .focused(body), .valueEquals(body, "abc"),
                                         .selectedTextEquals(body, "b"), .gone(bold)]
        let report = await engine.act(conditions.map { ActStep(.pressKey("cmd+b"), expect: $0, timeoutMs: 0) }, in: app)
        XCTAssertEqual(report.completed, 4)
        XCTAssertEqual(report.failedIndex, 4)
        XCTAssertTrue(report.reason?.contains("[18] \"粗体\"") == true)
    }

    func testTimeoutSuggestsClosestLabelMatchingOtherFieldsWithoutExtraRead() async {
        for result: Bool? in [nil, false] {
            let ax = MockAX(probeResult: result)
            await ax.setControls([
                .init(index: 11, role: "AXCheckBox", title: "下划线", value: "1"),
                .init(index: 12, role: "AXCheckBox", title: "粗休", value: "0"),
                .init(index: 13, role: "AXButton", title: "粗休", value: "1"),
                .init(index: 18, role: "AXCheckBox", value: "1", desc: "粗体")
            ])
            let selector = UISelector(role: "AXCheckBox", titleContains: "粗休", valueContains: "1")
            let step = ActStep(.pressKey("cmd+b"), expect: .exists(selector), timeoutMs: 0)
            let report = await ax.engine().act([step], in: app)
            XCTAssertEqual(report.failedIndex, 0)
            XCTAssertTrue(report.reason?.contains("超时") == true)
            XCTAssertTrue(report.reason?.contains("[18] \"粗体\"") == true)
            XCTAssertEqual(report.timings.first?.fullReads, 1)
            let reads = await ax.reads
            XCTAssertEqual(reads, 2)
        }
    }

    func testObserverIsReadyBeforeDispatchAndWakesRecheck() async {
        let ax = MockAX(.notification)
        // Two changes before the 150 ms polling interval. A deadline-only
        // recheck cannot satisfy the third check.
        let report = await ax.engine().act([write(timeout: 100)], in: app)
        let observing = await ax.observedAtDispatch
        XCTAssertTrue(observing)
        XCTAssertEqual(report.completed, 1)
        let checks = await ax.checks
        XCTAssertEqual(checks.count, 3)
    }

    func testMissedNotificationFallsBackToPolling() async {
        let ax = MockAX(.silent)
        let report = await ax.engine().act([write()], in: app)
        XCTAssertEqual(report.completed, 1)
        let checks = await ax.checks
        XCTAssertEqual(checks.count, 2)
    }

    func testTimeoutDoesNotRedispatchOrContinue() async {
        let ax = MockAX(.never)
        let report = await ax.engine().act([write(timeout: 20), ActStep(send)], in: app)
        XCTAssertEqual(report.completed, 0)
        XCTAssertEqual(report.failedIndex, 0)
        XCTAssertNotNil(report.reason)
        let writes = await ax.writes
        XCTAssertEqual(writes.count, 1)
    }

    func testAXPressFallbackRequiresSeparateApproval() async {
        for allowed in [1, 2] {
            let ax = MockAX(.unsupportedPress, allowCount: allowed)
            let report = await ax.engine().act([ActStep(send)], in: app)
            let approvals = await ax.approvals
            XCTAssertEqual(approvals.count, 2)
            XCTAssertEqual(approvals.last?.kind, "click")
            let writes = await ax.writes
            XCTAssertEqual(writes.count, allowed)
            XCTAssertEqual(report.completed, allowed - 1)
            if allowed == 2 {
                guard case let .click(point, .left, 1) = writes.last else { return XCTFail("Expected fallback click") }
                XCTAssertEqual(point, CGPoint(x: 70, y: 20))
            }
        }
    }

    func testSingleClickPrefersAX() async throws {
        let ax = MockAX()
        let report = try await ax.engine().perform(.click(CGPoint(x: 70, y: 20)), in: app)
        XCTAssertEqual(report.completed, 1)
        let writes = await ax.writes
        guard case .press(.ref(let ref)) = writes.first else { return XCTFail("Expected AXPress") }
        XCTAssertEqual(ref.index, 1)
    }

    func testTargetMovesDuringConfirmation() async throws {
        let ax = MockAX()
        let engine = CUAEngine(backend: ax) { _ in
            await ax.moveButton()
            return true
        }
        let report = try await engine.perform(.click(CGPoint(x: 70, y: 20), button: .right), in: app)
        XCTAssertEqual(report.failedIndex, 0)
        let writes = await ax.writes
        XCTAssertTrue(writes.isEmpty)
    }

    func testTruncatedTreeCannotProveAbsenceOrUniqueness() async {
        let ax = MockAX(probeResult: true)
        await ax.truncate()
        let report = await ax.engine().act([ActStep(send)], in: app)
        XCTAssertEqual(report.failedIndex, 0)
        let step = ActStep(.pressKey("cmd+a"), expect: .gone(UISelector(identifier: "missing")), timeoutMs: 0)
        let second = await ax.engine().act([step], in: app)
        XCTAssertEqual(second.failedIndex, 0)
        XCTAssertEqual(second.timings.first?.probeCount, 1)
        XCTAssertEqual(second.timings.first?.fullReads, 1)
        let reads = await ax.reads
        XCTAssertEqual(reads, 3)
        let writes = await ax.writes
        XCTAssertEqual(writes.count, 1)
    }

    func testSuccessfulProbeNeedsOnlyInitialSnapshot() async {
        let ax = MockAX(probeResult: true)
        let report = await ax.engine().act([write()], in: app)
        XCTAssertEqual(report.completed, 1)
        let reads = await ax.reads
        let probes = await ax.probes
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(probes, [ElementRef(index: 0, stateVersion: 1)])
        XCTAssertEqual(report.timings.first?.fullReads, 0)
        let text = CUAToolSchema.reportText(report, total: 1)
        XCTAssertTrue(text.contains("probeCount=1"))
        XCTAssertTrue(text.contains("fullReads=0"))
        XCTAssertTrue(text.contains("verifyMs="))
    }

    func testNegativeProbeWaitsWithoutWalkingTree() async {
        let ax = MockAX(.notification, probeResult: true)
        let report = await ax.engine().act([write()], in: app)
        let reads = await ax.reads
        let probes = await ax.probes
        XCTAssertEqual(report.completed, 1)
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(probes.count, 3)
        XCTAssertEqual(report.timings.first?.probeCount, 3)
    }

    func testUnknownProbeReadsOnceAndReusesForDiff() async {
        let ax = MockAX()
        let report = await ax.engine().act([write()], in: app, includeDiff: true)
        let reads = await ax.reads
        let probes = await ax.probes
        XCTAssertEqual(report.completed, 1)
        XCTAssertEqual(probes.count, 1)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(report.timings.first?.fullReads, 1)
        XCTAssertFalse(report.diff.changed.isEmpty)
    }

    func testRefReuseRequiresCurrentMapping() async {
        for invalidated in [false, true] {
            let ax = MockAX(probeResult: true, invalidateAfterWrite: invalidated)
            let next = ActStep(.press(.ref(.init(index: 1, stateVersion: 1))))
            let report = await ax.engine().act([write(), next], in: app)
            let reads = await ax.reads
            let writes = await ax.writes
            XCTAssertEqual(reads, invalidated ? 2 : 1)
            XCTAssertEqual(writes.count, invalidated ? 1 : 2)
            XCTAssertEqual(report.completed, invalidated ? 1 : 2)
            if invalidated { XCTAssertTrue(report.reason?.contains("selector") == true) }
        }
    }

    func testProbeOnlyFailureReadsOnceForDiagnostics() async {
        let ax = MockAX(probeResult: false)
        let report = await ax.engine().act([write(timeout: 0)], in: app)
        let reads = await ax.reads
        XCTAssertEqual(report.completed, 0)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(report.timings.first?.fullReads, 1)
        XCTAssertFalse(report.diff.changed.isEmpty)
    }

    func testCancellationDuringPreflightPreventsDispatch() async {
        let ax = MockAX()
        let engine = CUAEngine(backend: ax) { _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        }
        let task = Task { await engine.act([ActStep(send)], in: app) }
        let report = await task.value
        XCTAssertEqual(report.failedIndex, 0)
        let writes = await ax.writes
        XCTAssertTrue(writes.isEmpty)
    }
}
