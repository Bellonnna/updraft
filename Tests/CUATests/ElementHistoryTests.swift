import XCTest
@testable import CUA

private actor JitterBackend: AXBackend {
    private var history = ElementHistory<Int>()
    private var offset: CGFloat = 0
    private var siblingTitle = "Other"
    private let handles = [42, 43]
    private(set) var version: UInt64?
    private(set) var dispatched: [ElementRef] = []

    nonisolated func listApps() -> [AppSummary] {
        [AppSummary(pid: 77, bundleID: "test.jitter", name: "Editor")]
    }

    func read(_ app: AppSummary, maxElements: Int) -> AppState {
        let frame = CGRect(x: 10 + offset, y: 20 - offset, width: 80 + offset, height: 30 - offset)
        let rows = [UIElementInfo(index: 0, role: "AXTextField", frame: frame),
                    UIElementInfo(index: 1, role: "AXButton", title: siblingTitle)]
        let next = history.update(pid: app.pid, process: nil, window: 12, handles: handles, elements: rows)
        version = next
        return AppState(app: app, windowTitle: "Editor", stateVersion: next, elements: rows)
    }

    func readForModel(_ app: AppSummary, maxElements: Int) async throws -> AppState {
        let result = read(app, maxElements: maxElements)
        history.pin(result.stateVersion)
        return result
    }

    func refresh(offset: CGFloat, sibling: String = "Other") -> UInt64 {
        self.offset = offset
        siblingTitle = sibling
        return read(listApps()[0], maxElements: 300).stateVersion
    }

    func revalidatedIndex(_ ref: ElementRef, in state: AppState) async throws -> Int {
        try history.index(ref, in: state, process: nil, window: 12, handles: handles)
    }

    func dispatch(_ action: CUAAction, pid: pid_t) throws {
        guard case .focus(.ref(let ref)) = action, ref.stateVersion == version else { throw CUAError.stale }
        dispatched.append(ref)
    }

    func observe(pid: pid_t, ref: ElementRef?, notify: @escaping @Sendable () -> Void)
        -> @Sendable () async -> Void { {} }
    func hitTest(_ point: CGPoint, pid: pid_t) -> UIElementInfo? { nil }
    func textEquals(_ ref: ElementRef, pid: pid_t, text: String, selected: Bool) -> Bool { false }
}

@MainActor
final class ElementHistoryTests: XCTestCase {
    func testTenJitterReadsKeepMappingButCumulativeMovementInvalidatesIt() async throws {
        let ax = JitterBackend()
        let engine = CUAEngine(backend: ax) { _ in true }
        let original = try await engine.state(of: .pid(77)).ref(0)
        for i in 0..<10 {
            let current = await ax.refresh(offset: i.isMultiple(of: 2) ? -1 : 1)
            XCTAssertEqual(current, original.stateVersion)
        }
        let action = CUAAction.focus(.ref(original))
        let ok = try await engine.perform(action, in: .pid(77))
        XCTAssertEqual(ok.completed, 1)
        // The previous frame was +1, but the version's original frame was +0.
        let changed = await ax.refresh(offset: 1.5)
        XCTAssertNotEqual(changed, original.stateVersion)
        let failed = try await engine.perform(action, in: .pid(77))
        XCTAssertTrue(failed.reason?.contains("frame") == true)
    }

    func testModelVersionSurvivesTenUnrelatedChangesThenNewModelReadReplacesPin() async throws {
        let ax = JitterBackend()
        let engine = CUAEngine(backend: ax) { _ in true }
        let original = try await engine.state(of: .pid(77)).ref(0)
        for i in 0..<10 {
            _ = await ax.refresh(offset: i.isMultiple(of: 2) ? -1 : 1, sibling: "Button \(i)")
        }
        let ok = try await engine.perform(.focus(.ref(original)), in: .pid(77))
        XCTAssertEqual(ok.completed, 1)
        let newer = try await engine.state(of: .pid(77)).ref(0)
        XCTAssertNotEqual(original.stateVersion, newer.stateVersion)
        for i in 0..<10 { _ = await ax.refresh(offset: 0, sibling: "New \(i)") }
        let evicted = try await engine.perform(.focus(.ref(original)), in: .pid(77))
        XCTAssertEqual(evicted.completed, 0)
        let retained = try await engine.perform(.focus(.ref(newer)), in: .pid(77))
        XCTAssertEqual(retained.completed, 1)
    }

    func testRecentSuccessfulLookupSurvivesLRUEviction() throws {
        let app = AppSummary(pid: 77, bundleID: nil, name: "Editor")
        let field = UIElementInfo(index: 0, role: "AXTextField")
        var history = ElementHistory<Int>()
        func state(_ version: UInt64) -> AppState {
            AppState(app: app, windowTitle: "Test", stateVersion: version, elements: [field])
        }
        for i in 1...8 { history.archive(state(UInt64(i)), process: nil, window: 12, handles: [42]) }
        func resolve(_ version: UInt64) throws -> Int {
            try history.index(state(version).ref(0), in: state(10), process: nil, window: 12, handles: [42])
        }
        XCTAssertEqual(try resolve(1), 0)
        history.archive(state(9), process: nil, window: 12, handles: [42])
        XCTAssertEqual(try resolve(1), 0)
        XCTAssertThrowsError(try resolve(2))
    }
}
