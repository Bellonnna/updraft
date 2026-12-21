import XCTest
import CoreGraphics
import UpdraftCore
@testable import CUA

private let location = CGPoint(x: -390, y: 240)
private let frame = CGRect(x: -400, y: 200, width: 340, height: 180)
private let editor = AppSummary(pid: 4242, bundleID: "test.editor", name: "Editor", isActive: false)

private func state(_ app: AppSummary = editor, number: CGWindowID? = 76) -> AppState {
    .init(app: app, windowTitle: "Document", stateVersion: 1, elements: [],
          windowNumber: number, windowFrame: frame)
}

private func target(_ s: AppState = state(), owner: pid_t = editor.pid, locked: Bool = false,
                    bounds: CGRect = frame) throws -> BackgroundClick {
    try .init(state: s, point: location, launch: .distantPast, owner: owner, bounds: bounds,
              hit: nil, locked: locked)
}

private actor FakeBackground: BackgroundClickBackend {
    private(set) var clicks = 0
    let app: AppSummary
    init(app: AppSummary = editor) { self.app = app }
    nonisolated func listApps() -> [AppSummary] { [app] }
    func isFrontmost(pid: pid_t) async -> Bool { false }
    func read(_ app: AppSummary, maxElements: Int) throws -> AppState { state(app) }
    func observe(pid: pid_t, ref: ElementRef?, notify: @escaping @Sendable () -> Void)
        -> @Sendable () async -> Void { {} }
    func dispatch(_ action: CUAAction, pid: pid_t) throws { XCTFail("Unexpected foreground dispatch") }
    func hitTest(_ point: CGPoint, pid: pid_t) throws -> UIElementInfo? {
        XCTFail("Unexpected foreground hit-test")
        return nil
    }
    func textEquals(_ ref: ElementRef, pid: pid_t, text: String, selected: Bool) -> Bool { false }
    func prepareBackgroundClick(at point: CGPoint, in state: AppState) throws -> BackgroundClick {
        try target(state)
    }
    func dispatchBackgroundClick(_ action: CUAAction, target: BackgroundClick) throws {
        clicks += 1
    }
}

final class BackgroundPointerTests: XCTestCase {
    func testSelfAndSiblingProcessesRejectedBeforeAnyAction() async {
        let actions: [CUAAction] = [.press(.selector(.init(role: "AXButton"))), .typeText("A"),
                                    .pressKey("return"), .click(location), .drag(from: location, to: location)]
        for app in [AppSummary(pid: getpid(), bundleID: nil, name: "Self"),
                    AppSummary(pid: editor.pid, bundleID: "dev.updraft.app", name: "Panel"),
                    AppSummary(pid: editor.pid, bundleID: nil, name: "Updraft")] {
            let engine = CUAEngine(backend: FakeBackground(app: app), options: .init(backgroundPointerClicks: true)) { _ in
                XCTFail("Self-targets should be rejected before authorization")
                return true
            }
            for action in actions {
                let result = await engine.act([.init(action)], in: .pid(app.pid))
                XCTAssertEqual(result.completed, 0)
                XCTAssertTrue(result.reason?.contains("Updraft") == true, "\(result)")
            }
        }
    }

    func testHUDHitCannotBeRoutedAsExternalClick() {
        XCTAssertThrowsError(try InputEvents.checkHitOwner(getpid(), target: editor.pid))
        XCTAssertThrowsError(try InputEvents.checkHitOwner(getpid(), target: getpid()))
        XCTAssertThrowsError(try InputEvents.checkHitOwner(editor.pid + 1, target: editor.pid))
        XCTAssertNoThrow(try InputEvents.checkHitOwner(editor.pid, target: editor.pid))
        XCTAssertThrowsError(try InputEvents.postKeyboard(.typeText("X"), pid: getpid(),
            windowReady: { _ in true }, secure: { false }, post: { _, _ in XCTFail() }))
    }

    func testRoutingIsOptInAndPreflightStillRequired() async {
        let backend = FakeBackground()
        let point = ActStep(.click(location))
        let disabled = CUAEngine(backend: backend) { _ in true }
        let off = await disabled.act([point], in: .pid(editor.pid))
        XCTAssertEqual(off.completed, 0)
        let options = CUAOptions(backgroundPointerClicks: true)
        let blocked = CUAEngine(backend: backend, options: options) { descriptor in
            XCTAssertEqual(descriptor.kind, "click")
            XCTAssertEqual(descriptor.appBundleID, editor.bundleID)
            return false
        }
        let denied = await blocked.act([point], in: .pid(editor.pid))
        XCTAssertTrue(denied.reason?.contains("preflight") == true)
        let enabled = CUAEngine(backend: backend, options: options) { _ in true }
        let dragged = await enabled.act([.init(.drag(from: location, to: location))], in: .pid(editor.pid))
        XCTAssertEqual(dragged.completed, 0)
        let scrolled = await enabled.act([.init(.scroll(dx: 1, dy: 2))], in: .pid(editor.pid))
        XCTAssertEqual(scrolled.completed, 0)
        let ok = await enabled.act([point], in: .pid(editor.pid))
        XCTAssertEqual(ok.completed, 1)
        let count = await backend.clicks
        XCTAssertEqual(count, 1)
    }

    func testRevokedLeaseBlocksClickAfterPreflight() async {
        let backend = FakeBackground()
        let options = CUAOptions(backgroundPointerClicks: true, pointerLeaseValid: { false })
        let engine = CUAEngine(backend: backend, options: options) { _ in true }
        let report = await engine.act([.init(.click(location))], in: .pid(editor.pid))
        XCTAssertTrue(report.reason?.contains("输入租约已失效") == true)
        let count = await backend.clicks
        XCTAssertEqual(count, 0)
    }

    func testOnlyKnownForeignWindowInUnlockedSession() {
        let own = AppSummary(pid: getpid(), bundleID: "test.editor", name: "Editor")
        XCTAssertThrowsError(try target(state(own), owner: getpid()))
        let app = AppSummary(pid: editor.pid, bundleID: "dev.updraft.app", name: "Other")
        XCTAssertThrowsError(try target(state(app)))
        let denied = AppSummary(pid: editor.pid, bundleID: "com.apple.keychainaccess", name: "Keychain")
        XCTAssertThrowsError(try target(state(denied)))
        XCTAssertThrowsError(try target(owner: getpid()))
        XCTAssertThrowsError(try target(locked: true))
        XCTAssertThrowsError(try target(state(number: nil)))
        XCTAssertThrowsError(try target(bounds: frame.offsetBy(dx: 4, dy: 0)))
        XCTAssertThrowsError(try target(bounds: .zero))
    }

    func testWindowFieldsLocalPointClickSequenceAndPublicPIDFallback() throws {
        var posted = [CGEvent]()
        var local = [CGPoint]()
        var validations = 0
        let poster = WindowPointerPoster(setLocal: { _, point in local.append(point) }, skyLight: nil,
                                         publicPost: { pid, event in
            XCTAssertEqual(pid, editor.pid)
            posted.append(event)
        })
        try poster.click(.click(location, button: .right, count: 2), target: target()) { validations += 1 }
        XCTAssertEqual(validations, 1)
        XCTAssertEqual(local, Array(repeating: CGPoint(x: 10, y: 40), count: 4))
        XCTAssertEqual(posted.map(\.type), [.rightMouseDown, .rightMouseUp, .rightMouseDown, .rightMouseUp])
        XCTAssertEqual(posted.map { $0.getIntegerValueField(.mouseEventClickState) }, [1, 1, 2, 2])
        let groupField = try XCTUnwrap(CGEventField(rawValue: 58))
        let group = try XCTUnwrap(posted.first).getIntegerValueField(groupField)
        XCTAssertNotEqual(group, 0)
        for event in posted {
            XCTAssertTrue(event.flags.isEmpty)
            XCTAssertEqual(event.getIntegerValueField(.eventTargetUnixProcessID), Int64(editor.pid))
            XCTAssertEqual(event.getIntegerValueField(groupField), group)
            for raw: UInt32 in [51, 91, 92] {
                XCTAssertEqual(event.getIntegerValueField(try XCTUnwrap(CGEventField(rawValue: raw))), 76)
            }
        }
    }

    func testTripleClickValidatesOnceImmediatelyBeforeDelivery() throws {
        var trace = [String]()
        let poster = WindowPointerPoster(setLocal: { _, _ in trace.append("build") },
                                         skyLight: { _, event in
            trace.append(event.type == .leftMouseDown ? "down" : "up")
        }, publicPost: { _, _ in XCTFail("Unexpected fallback") })
        try poster.click(.click(location, count: 3), target: target()) { trace.append("validate") }
        XCTAssertEqual(trace, Array(repeating: "build", count: 6) + ["validate", "down", "up", "down", "up", "down", "up"])
    }

    @MainActor
    func testCancellationDuringFirstDownReleasesAndStopsMultiClick() async {
        var sent = [CGEventType]()
        let task = Task { @MainActor in
            let poster = WindowPointerPoster(setLocal: { _, _ in }, skyLight: nil, publicPost: { _, event in
                sent.append(event.type)
                if event.type == .leftMouseDown { withUnsafeCurrentTask { $0?.cancel() } }
            })
            try poster.click(.click(location, count: 3), target: target()) {}
        }
        do {
            try await task.value
            XCTFail("Triple click ignored cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(sent, [.leftMouseDown, .leftMouseUp])
    }

    func testSkyLightPreferredAndNoUnsafeFallback() throws {
        let click = CUAAction.click(location)
        let current = try target()
        var sent = [CGEventType]()
        let poster = WindowPointerPoster(setLocal: { _, _ in }, skyLight: { _, event in sent.append(event.type) },
                                         publicPost: { _, _ in XCTFail("Should not post twice") })
        try poster.click(click, target: current) {}
        XCTAssertThrowsError(try poster.click(click, target: current) { throw CUAError.stale })
        let unsupported = WindowPointerPoster(setLocal: nil, skyLight: poster.skyLight,
                                              publicPost: poster.publicPost)
        XCTAssertThrowsError(try unsupported.click(click, target: current) {})
        XCTAssertEqual(sent, [.leftMouseDown, .leftMouseUp])
    }
}
