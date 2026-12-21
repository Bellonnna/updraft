import XCTest
import CoreGraphics
@testable import CUA

private actor RowBackend: AXBackend {
    private var history = ElementHistory<Int>()
    private var handles = [10]
    private var version: UInt64 = 1
    private var rows = [UIElementInfo(index: 0, role: "AXTextArea", title: "Editor", value: "old",
                                     frame: CGRect(x: 12, y: 10, width: 50, height: 40), focused: true)]
    private var notify: (@Sendable () -> Void)?
    private var signal = false
    private(set) var writes: [ElementRef] = []
    private(set) var checks = 0

    nonisolated func listApps() -> [AppSummary] {
        [42, 43].map { AppSummary(pid: $0, bundleID: "test.\($0)", name: "Test") }
    }

    // These scripted frames are already settled. Exercise wall-clock delays separately
    // in WindowSamplingTests so a busy CI machine doesn't consume the post-frame budget.
    nonisolated func engine(source: @escaping WindowSampler.Source) -> CUAEngine {
        CUAEngine(backend: self, snapshotSource: { _, _ in throw CUAError.failure("unexpected screenshot") },
                  sampler: WindowSampler(settleDelay: .zero, source: source)) { _ in true }
    }

    func read(_ app: AppSummary, maxElements: Int) -> AppState {
        AppState(app: app, windowTitle: "Draft", stateVersion: version, elements: rows, windowNumber: 91)
    }

    func replace(handle: Int = 10, role: String = "AXTextArea", title: String = "Editor", dx: CGFloat = 1) {
        history.archive(read(listApps()[0], maxElements: 300), process: nil, window: 91, handles: handles)
        version += 1
        handles = [20, handle]
        rows = [.init(index: 0, role: "AXButton", title: "Unrelated"),
                .init(index: 1, role: role, title: title, value: "typed",
                      frame: CGRect(x: 12 + dx, y: 10, width: 50, height: 40), focused: true)]
    }

    func revalidatedIndex(_ ref: ElementRef, in state: AppState) async throws -> Int {
        checks += 1
        return try history.index(ref, in: state, process: nil, window: 91, handles: handles)
    }

    func signalOnWrite(_ enabled: Bool) { signal = enabled }
    private var onDispatch: (@Sendable () -> Void)?
    func releaseOnDispatch(_ action: @escaping @Sendable () -> Void) { onDispatch = action }
    func probe(_ e: Expectation, pid: pid_t, hint: ElementRef?) async throws -> Bool? { true }
    func dispatch(_ action: CUAAction, pid: pid_t) throws {
        onDispatch?()
        if signal { notify?() }
        switch action {
        case .focus(.ref(let r)), .axAction(let r, _), .typeTextAt(.ref(let r), _):
            guard r.stateVersion == version else { throw CUAError.stale }
            writes.append(r)
        case .pressKey: break
        default: throw CUAError.failure("unexpected")
        }
    }
    func observe(pid: pid_t, ref: ElementRef?, notify: @escaping @Sendable () -> Void)
        -> @Sendable () async -> Void {
        self.notify = notify
        return {}
    }
    func hitTest(_ point: CGPoint, pid: pid_t) -> UIElementInfo? { nil }
    func textEquals(_ ref: ElementRef, pid: pid_t, text: String, selected: Bool) -> Bool { false }
}

private actor Frames {
    private var samples: [CGFloat?]
    private(set) var windows: [CGWindowID] = []
    init(_ samples: [CGFloat?]) { self.samples = samples }
    func image(_ window: CGWindowID) -> CGImage? {
        windows.append(window)
        guard !samples.isEmpty, let brightness = samples.removeFirst(),
              let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return nil }
        context.setFillColor(gray: brightness, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 32))
        return context.makeImage()
    }
}

@MainActor
final class ProgressAndIdentityTests: XCTestCase {
    func testOldHandleSurvivesReorderingTypingAndOnePointDrift() async throws {
        let ax = RowBackend()
        let engine = CUAEngine(backend: ax) { _ in true }
        let ref = try await engine.state(of: .pid(42)).ref(0)
        let first = try await engine.perform(.focus(.ref(ref)), in: .pid(42))
        XCTAssertEqual(first.completed, 1)
        let initialChecks = await ax.checks
        XCTAssertEqual(initialChecks, 0)
        await ax.replace()
        for action in [CUAAction.focus(.ref(ref)), .axAction(ref, name: "AXShowMenu"), .typeTextAt(.ref(ref), "x")] {
            let report = try await engine.perform(action, in: .pid(42))
            XCTAssertEqual(report.completed, 1, report.reason ?? "")
        }
        let writes = await ax.writes
        XCTAssertEqual(Array(writes.dropFirst()), Array(repeating: ElementRef(index: 1, stateVersion: 2), count: 3))
    }

    func testStaleReasonsNeverDispatch() async throws {
        for reason in ["gone", "process", "role", "label", "frame"] {
            let ax = RowBackend()
            let engine = CUAEngine(backend: ax) { _ in true }
            let ref = try await engine.state(of: .pid(42)).ref(0)
            await ax.replace(handle: reason == "gone" ? 11 : 10, role: reason == "role" ? "AXButton" : "AXTextArea",
                             title: reason == "label" ? "Other" : "Editor", dx: reason == "frame" ? 1.1 : 0)
            let result = try await engine.perform(.focus(.ref(ref)), in: .pid(reason == "process" ? 43 : 42))
            XCTAssertTrue(result.reason?.contains(reason) == true, result.reason ?? "")
            let writes = await ax.writes
            XCTAssertTrue(writes.isEmpty)
        }
    }

    func testPixelRatioAndPinnedBatchSampling() async throws {
        let frames = Frames([0, 1, nil])
        let engine = RowBackend().engine { _, id in await frames.image(id) }
        let report = await engine.act([ActStep(.pressKey("left")), ActStep(.pressKey("right"))], in: .pid(42))
        XCTAssertEqual(report.screenChanged, true)
        XCTAssertEqual(report.changedRatio, 0.5)
        XCTAssertTrue(CUAToolSchema.reportText(report, total: 2).contains("screen_changed: true"))
        let windows = await frames.windows
        XCTAssertEqual(windows, [91, 91])
        let missing = try await engine.perform(.pressKey("left"), in: .pid(42))
        XCTAssertNil(missing.screenChanged)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(missing), as: UTF8.self).contains("changed_ratio"))
    }

    func testPerAppStreakResetsOnNotificationOrChange() async throws {
        let frames = Frames(Array(repeating: 0, count: 16) + [0, 1, 0, 0])
        let ax = RowBackend()
        let engine = ax.engine { _, id in await frames.image(id) }
        for (i, pid) in [42, 42, 43, 42, 42, 42, 42, 42, 42, 42].enumerated() {
            await ax.signalOnWrite(i == 4)
            let report = try await engine.perform(.pressKey("left"), in: .pid(pid_t(pid)))
            XCTAssertEqual(report.screenChanged, i == 8)
            XCTAssertEqual(report.warning != nil, i == 3 || i == 7)
        }
    }

    func testUnknownFramesAndNonInputActionsLeaveStreakAlone() async throws {
        let frames = Frames([0, 0, 0, 0, nil, 0, 0, 0, 0])
        let engine = RowBackend().engine { _, id in await frames.image(id) }
        let press = CUAAction.pressKey("left")
        let focus = CUAAction.focus(.selector(.init(role: "AXTextArea")))
        for (index, action) in [press, press, press, focus, press].enumerated() {
            let result = try await engine.perform(action, in: .pid(42))
            XCTAssertEqual(result.completed, 1)
            XCTAssertEqual(result.screenChanged, index == 2 ? nil : false)
            XCTAssertEqual(result.warning != nil, index == 4)
        }
    }

    func testDispatchWhileBaselineIsPending() async throws {
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let ax = RowBackend()
        let frames = Frames([0, 1])
        let engine = ax.engine { _, id in
            for await _ in stream { break }
            return await frames.image(id)
        }
        await ax.releaseOnDispatch { gate.finish() }
        let result = try await engine.perform(.pressKey("left"), in: .pid(42))
        XCTAssertEqual(result.screenChanged, true)
    }

    func testSlowCaptureDoesNotBlockInputOrCreateBacklog() async throws {
        let engine = CUAEngine(backend: RowBackend(), progressSource: { _, _ in
            try await Task.sleep(for: .seconds(1))
            return nil
        }) { _ in true }
        let start = ContinuousClock.now
        let result = try await engine.perform(.pressKey("left"), in: .pid(42))
        XCTAssertEqual(result.completed, 1)
        XCTAssertNil(result.screenChanged)
        XCTAssertLessThan(start.duration(to: .now), .milliseconds(200))
    }

    func testVerifiedAXChangeResetsStreakAndDeniedActionNeverCaptures() async {
        let frames = Frames(Array(repeating: 0, count: 6))
        let ax = RowBackend()
        let source: WindowSampler.Source = { _, id in await frames.image(id) }
        let denied = CUAEngine(backend: ax, progressSource: source) { _ in false }
        let input = ActStep(.pressKey("left"))
        _ = await denied.act([input], in: .pid(42))
        let captures = await frames.windows
        XCTAssertTrue(captures.isEmpty)
        let engine = ax.engine(source: source)
        _ = await engine.act([input], in: .pid(42))
        _ = await engine.act([input], in: .pid(42))
        let effect = ActStep(.pressKey("return"), expect: .exists(UISelector(role: "AXSheet")))
        let report = await engine.act([effect], in: .pid(42))
        XCTAssertEqual(report.completed, 1)
        XCTAssertEqual(report.screenChanged, false)
        XCTAssertNil(report.warning)
    }
}
