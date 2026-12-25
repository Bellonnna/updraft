import XCTest
import Synchronization
@testable import CUA

private final class FakeWriter: AXAttributeWriter {
    struct State {
        var identity: AXProcessIdentity
        var values: [String: Bool]
        var log = [String]()
        var walks = 0
        var active = false
        var failAfterMutation = false
    }
    let state: Mutex<State>

    init(_ bundle: String, url: URL? = nil, alreadyEnabled: Bool = false) {
        state = Mutex(State(identity: .init(bundleID: bundle, bundleURL: url, launchedAt: .distantPast),
                            values: ["AXManualAccessibility": alreadyEnabled, "AXEnhancedUserInterface": false]))
    }

    func identity(pid: pid_t) -> AXProcessIdentity? { state.withLock { $0.identity } }

    func read(_ attribute: String, pid: pid_t) -> Bool? {
        state.withLock {
            $0.log.append("read " + attribute)
            return $0.values[attribute]
        }
    }

    func write(_ attribute: String, value: Bool, pid: pid_t) throws {
        try state.withLock {
            $0.log.append("\(attribute)=\(value)")
            $0.values[attribute] = value
            if $0.failAfterMutation { throw CUAError.failure("notImplemented (-25208)") }
        }
    }

    var log: [String] { state.withLock { $0.log } }
    var writes: [String] { log.filter { $0.contains("=") } }

    func backend(idle: Duration = .seconds(60), warmup: Bool = false) -> LiveAXBackend {
        LiveAXBackend(attributeWriter: self, idleTimeout: idle, warmupTimeout: warmup ? .milliseconds(600) : .zero) { app, _ in
            let count = self.state.withLock {
                $0.walks += 1
                return warmup ? min(3, $0.walks - 1) : 3
            }
            return AppState(app: app, windowTitle: nil, stateVersion: 1, elements: (0..<count).map {
                .init(index: $0, role: warmup && $0 == 1 ? "AXWebArea" : "AXButton",
                      depth: warmup && $0 == 2 ? 1 : 0)
            })
        }
    }
}

@MainActor
final class EnablementTests: XCTestCase {
    func testReadbackExcludesOnlySamePIDDispatchAndReleasesOnCancellation() async throws {
        let backend = FakeWriter("test.editor").backend()
        let (started, signal) = AsyncStream<Void>.makeStream()
        let before = LiteralTyping.State(count: 1, selection: nil)
        let poll = Task {
            try await backend.verifyInsertion(pid: 42, before: before, read: { @Sendable in
                signal.yield(())
                return before
            })
        }
        for await _ in started { break }
        func busy(_ pid: pid_t) async -> Bool {
            // No snapshot was installed, so an unblocked dispatch stops at
            // process validation without ever sending a real event.
            do { try await backend.dispatch(.typeText("x"), pid: pid) }
            catch { return String(describing: error).contains("正在核实") }
            return false
        }
        let same = await busy(42), other = await busy(43)
        XCTAssertTrue(same)
        XCTAssertFalse(other)
        poll.cancel()
        _ = await poll.result
        let after = await busy(42)
        XCTAssertFalse(after)
        await backend.close()
    }

    private let app = AppSummary(pid: 42, bundleID: "com.google.Chrome", name: "Example")
    private let enabled = ["AXManualAccessibility=true", "AXEnhancedUserInterface=true"]
    private let restored = ["AXManualAccessibility=false", "AXEnhancedUserInterface=false"]

    func testFirstForegroundReadWaitsForDelayedWebTreeAfterEnablement() async throws {
        for bundle in ["com.google.Chrome", "com.todesktop.230313mzl4w4u92"] {
            let writer = FakeWriter(bundle)
            let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .zero,
                                        foregroundReadTimeout: .seconds(1), isActive: { _ in true }) { app, _ in
                let ready = writer.state.withLock { state in
                    guard state.values["AXEnhancedUserInterface"] == true else { return false }
                    state.walks += 1
                    return state.walks >= 3
                }
                var rows = [UIElementInfo(index: 0, role: "AXButton")]
                if ready {
                    rows += [.init(index: 1, role: "AXWebArea"), .init(index: 2, role: "AXLink", depth: 1)]
                }
                return AppState(app: app, windowTitle: "Tab", stateVersion: 1, elements: rows, windowVisible: true)
            }
            let state = try await backend.read(app, maxElements: 10)
            XCTAssertEqual(state.elements.last?.role, "AXLink")
            XCTAssertTrue(state.isWebProcess)
            XCTAssertFalse(state.isWebWindowHidden)
            XCTAssertFalse(state.isBackgroundWebProcess)
            XCTAssertEqual(writer.state.withLock { $0.walks }, 3)
            XCTAssertEqual(writer.writes, enabled)
            await backend.close()
            XCTAssertEqual(writer.writes, enabled + restored)
        }
    }

    func testForegroundDeadlineExpiresOnceAndVisibleBackgroundSkipsLongPoll() async throws {
        for active in [true, false] {
            let writer = FakeWriter("com.google.Chrome")
            let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .zero,
                                        foregroundReadTimeout: .milliseconds(50), isActive: { _ in active }) { app, _ in
                writer.state.withLock { $0.walks += 1 }
                return AppState(app: app, windowTitle: nil, stateVersion: 1, elements: [], windowVisible: true)
            }
            let start = ContinuousClock.now
            let state = try await backend.read(app, maxElements: 10)
            XCTAssertLessThan(start.duration(to: .now), .seconds(1))
            XCTAssertFalse(state.isWebWindowHidden)
            XCTAssertEqual(state.isBackgroundWebProcess, !active)
            let walks = writer.state.withLock { $0.walks }
            if active {
                XCTAssertGreaterThanOrEqual(start.duration(to: .now), .milliseconds(50))
            } else {
                XCTAssertEqual(walks, 3)
            }
            _ = try await backend.read(app, maxElements: 10)
            XCTAssertEqual(writer.state.withLock { $0.walks }, walks + 1)
            await backend.close()
        }
    }

    func testStageManagerSkipsFlagsReportsStatusAndRecovers() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let thumbnail = CGRect(x: -233, y: 490, width: 162, height: 145)
        let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .milliseconds(20),
                                    webWindow: { pid, id in
            XCTAssertEqual(pid, 42)
            XCTAssertEqual(id, 77)
            return WebWindow(onScreen: true, bounds: writer.state.withLock { $0.active } ? screen : thumbnail)
        }, isActive: { pid in
            XCTAssertEqual(pid, 42)
            return writer.state.withLock { $0.active }
        }) { app, _ in
            writer.state.withLock { $0.walks += 1; $0.active = app.isActive == true }
            var rows = [UIElementInfo(index: 0, role: "AXButton")]
            if app.isActive == true {
                rows += [.init(index: 1, role: "AXWebArea"), .init(index: 2, role: "AXLink", depth: 1)]
            }
            return AppState(app: app, windowTitle: "Tab", stateVersion: 1, elements: rows,
                            windowNumber: 77, windowFrame: screen, windowVisible: true, displayFrames: [screen])
        }
        let state = try await backend.read(app, maxElements: 300)
        XCTAssertGreaterThanOrEqual(writer.state.withLock { $0.walks }, 2)
        XCTAssertEqual(state.webContentUnavailable, "background_window")
        XCTAssertEqual(state.elements.first?.role, "AXButton")
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any]
        XCTAssertEqual(json?["web_content_unavailable"] as? String, "background_window")
        XCTAssertTrue(Outline.describe(state, since: nil).contains("缩略图"))
        XCTAssertFalse(Outline.describe(state, since: nil).contains("locate_on_screen"))
        let active = AppSummary(pid: app.pid, bundleID: app.bundleID, name: app.name, isActive: true)
        let restored = try await backend.read(active, maxElements: 300)
        XCTAssertNil(restored.webContentUnavailable)
        XCTAssertFalse(Outline.describe(restored, since: state).contains("台前调度"))
        let hidden = try await backend.read(app, maxElements: 300)
        XCTAssertTrue(Outline.describe(hidden, since: restored).contains("台前调度"))
        await backend.close()
        XCTAssertTrue(writer.log.isEmpty)
    }

    func testWindowGeometryAccountsForAdjacentDisplaysAndForegroundPopups() {
        let first = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let second = CGRect(x: -1200, y: 0, width: 1200, height: 800)
        let state = AppState(app: app, windowTitle: nil, stateVersion: 1, elements: [],
                             windowNumber: 77, windowFrame: first, displayFrames: [first, second])
        func background(_ rect: CGRect, active: Bool = false) -> Bool {
            WebWindow.isBackground(state, active: active, window: .init(onScreen: true, bounds: rect))
        }
        XCTAssertFalse(WebWindow.isBackground(state, active: false, window: .init(onScreen: false, bounds: first)))
        XCTAssertTrue(background(CGRect(x: 900, y: 0, width: 800, height: 600)))
        XCTAssertFalse(background(CGRect(x: -400, y: -150, width: 800, height: 600)))
        XCTAssertTrue(background(CGRect(x: 0, y: 0, width: 420, height: 300)))
        let popup = CGRect(x: 40, y: 50, width: 162, height: 145)
        XCTAssertTrue(background(popup))
        XCTAssertFalse(background(popup, active: true))
        XCTAssertFalse(WebWindow.isBackground(state, active: nil, window: .init(onScreen: true, bounds: popup)))
        let small = AppState(app: app, windowTitle: nil, stateVersion: 1, elements: [],
                             windowNumber: 77, windowFrame: popup, displayFrames: [first])
        XCTAssertFalse(WebWindow.isBackground(small, active: false, window: .init(onScreen: true, bounds: popup)))
        XCTAssertFalse(WebWindow.isBackground(state, active: false, window: nil))
        let hidden = AppState(app: app, windowTitle: nil, stateVersion: 2, elements: [],
                              windowNumber: 77, windowFrame: first, windowVisible: false, displayFrames: [first])
        XCTAssertTrue(WebWindow.isBackground(hidden, active: false, window: nil))
    }

    /// Regression: standby used close(), so after the next wake every quick_act failed with "CUA 已关闭".
    func testReleaseGivesBackEnablementButStaysUsable() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .zero,
                                    webWindow: { _, _ in WebWindow(onScreen: true, bounds: nil) },
                                    isActive: { _ in true }) { app, _ in
            AppState(app: app, windowTitle: nil, stateVersion: 1,
                     elements: [.init(index: 0, role: "AXWebArea")], windowNumber: 77, windowVisible: true)
        }
        let active = AppSummary(pid: app.pid, bundleID: app.bundleID, name: app.name, isActive: true)
        _ = try await backend.read(active, maxElements: 300)
        XCTAssertEqual(writer.writes, enabled)

        await backend.release()
        XCTAssertEqual(Array(writer.writes.suffix(restored.count)), restored, "standby hands the app back")
        // Next wake: reads (and re-enables) again instead of failing with "CUA 已关闭".
        _ = try await backend.read(active, maxElements: 300)
        XCTAssertEqual(Array(writer.writes.suffix(enabled.count)), enabled)

        await backend.close()
        do {
            _ = try await backend.read(active, maxElements: 300)
            XCTFail("close() is final")
        } catch {
            XCTAssertTrue(String(describing: error).contains("已关闭"))
        }
    }

    func testMinimizedEmptyWebAreaDefersEscalationUntilVisible() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .zero,
                                    webWindow: { _, _ in WebWindow(onScreen: true, bounds: nil) },
                                    isActive: { _ in false }) { app, _ in
            let visible = app.isActive == true
            return AppState(app: app, windowTitle: nil, stateVersion: 1,
                            elements: [.init(index: 0, role: "AXWebArea")], windowNumber: 77, windowVisible: visible)
        }
        let hidden = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(hidden.webContentUnavailable, "background_window")
        XCTAssertTrue(hidden.isWebWindowHidden)
        XCTAssertTrue(writer.log.isEmpty)
        let active = AppSummary(pid: app.pid, bundleID: app.bundleID, name: app.name, isActive: true)
        let visible = try await backend.read(active, maxElements: 300)
        XCTAssertNil(visible.webContentUnavailable)
        XCTAssertEqual(writer.writes, enabled)
        await backend.close()
    }

    func testMissingWindowPreservesWarmupWithoutBackgroundLabel() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .milliseconds(25),
                                    isActive: { _ in false }) { app, _ in
            let first = writer.state.withLock { $0.walks += 1; return $0.walks == 1 }
            return AppState(app: app, windowTitle: nil, stateVersion: 1, elements: [],
                            windowNumber: first ? nil : 77, windowVisible: !first)
        }
        let state = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(writer.state.withLock { $0.walks }, 1)
        XCTAssertNil(state.webContentUnavailable)
        XCTAssertTrue(writer.log.isEmpty)
        _ = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(writer.writes, enabled)
        await backend.close()
    }

    func testForegroundPageStillBuildingIsReportedAsLoading() async throws {
        let full = CGRect(x: 0, y: 0, width: 1200, height: 800)
        for active in [true, false] {
            let writer = FakeWriter("com.google.Chrome")
            let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .zero,
                                        foregroundReadTimeout: .milliseconds(30),
                                        webWindow: { _, _ in WebWindow(onScreen: true, bounds: full) },
                                        isActive: { _ in active }) { app, _ in
                AppState(app: app, windowTitle: "count 0", stateVersion: 1,
                         elements: [.init(index: 0, role: "AXWebArea")],
                         windowNumber: 77, windowFrame: full, windowVisible: true, displayFrames: [full])
            }
            let state = try await backend.read(app, maxElements: 300)
            XCTAssertEqual(state.webContentUnavailable == "loading", active)
            if active {
                XCTAssertTrue(Outline.describe(state, since: nil).contains("1–2 秒后再读一次"))
            }
            await backend.close()
        }
    }

    func testOtherSpaceAndStaleActivityDoNotSuppressFlags() async throws {
        let full = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let small = CGRect(x: 0, y: 0, width: 160, height: 140)
        let stale = AppSummary(pid: app.pid, bundleID: app.bundleID, name: app.name, isActive: false)
        for active in [false, true, nil] {
            let writer = FakeWriter("com.google.Chrome")
            let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .zero,
                                        webWindow: { _, _ in WebWindow(onScreen: false, bounds: active == false ? full : small) },
                                        isActive: { _ in active }) { app, _ in
                AppState(app: app, windowTitle: nil, stateVersion: 1, elements: [],
                         windowNumber: 77, windowFrame: full, windowVisible: true, displayFrames: [full])
            }
            let state = try await backend.read(stale, maxElements: 300)
            XCTAssertNil(state.webContentUnavailable)
            XCTAssertEqual(state.isBackgroundWebProcess, active == false)
            XCTAssertTrue(state.isWebWindowHidden)
            XCTAssertEqual(writer.writes, enabled)
            await backend.close()
        }
    }

    func testPopulatedWebAndNativeThumbnailFlagsUseLiveWindowAndActivity() async throws {
        let full = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let small = CGRect(x: -233, y: 490, width: 162, height: 145)
        let stale = AppSummary(pid: app.pid, bundleID: app.bundleID, name: app.name, isActive: true)
        for bundle in ["com.google.Chrome", "com.todesktop.230313mzl4w4u92", "com.apple.TextEdit"] {
            let writer = FakeWriter(bundle)
            let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .zero,
                                        webWindow: { _, _ in WebWindow(onScreen: true, bounds: small) },
                                        isActive: { _ in false }) { app, _ in
                let rows = [UIElementInfo(index: 0, role: "AXWebArea"), .init(index: 1, role: "AXLink", depth: 1)]
                return AppState(app: app, windowTitle: nil, stateVersion: 1, elements: rows,
                                windowNumber: 77, windowFrame: full, windowVisible: true, displayFrames: [full])
            }
            let state = try await backend.read(stale, maxElements: 300)
            XCTAssertTrue(state.isWindowThumbnail)
            XCTAssertEqual(state.isBackgroundWebProcess, bundle != "com.apple.TextEdit")
            XCTAssertEqual(state.isWebProcess, bundle != "com.apple.TextEdit")
            XCTAssertEqual(state.isWebWindowHidden, bundle != "com.apple.TextEdit")
            let decoded = try JSONDecoder().decode(AppState.self, from: JSONEncoder().encode(state))
            XCTAssertFalse(decoded.isWebProcess)
            XCTAssertFalse(decoded.isWebWindowHidden)
            XCTAssertNil(state.webContentUnavailable)
            let description = Outline.describe(state, since: nil)
            XCTAssertTrue(description.contains("缩略图"))
            XCTAssertEqual(description.contains("expect"), bundle != "com.apple.TextEdit")
            XCTAssertTrue(writer.log.isEmpty)
            await backend.close()
        }
    }

    func testEmptyVisibleChildrenOnFirstChromeWalk() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = LiveAXBackend(attributeWriter: writer) { app, _ in
            writer.state.withLock { $0.walks += 1 }
            let roles = ["AXGroup", "AXWebArea", "AXLink"]
            let all = [[1], [2], []]
            var rows = [UIElementInfo]()
            func visit(_ node: Int, depth: Int) {
                rows.append(.init(index: node, role: roles[node], depth: depth))
                for child in WebAreaScan.children(visible: [], all: all[node], webProcess: true) ?? [] {
                    visit(child, depth: depth + 1)
                }
            }
            visit(0, depth: 0)
            return AppState(app: app, windowTitle: nil, stateVersion: 1, elements: rows)
        }
        let state = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(state.elements.map(\.role), ["AXGroup", "AXWebArea", "AXLink"])
        XCTAssertEqual(writer.state.withLock { $0.walks }, 1)
        await backend.close()
        XCTAssertTrue(writer.log.isEmpty)
        XCTAssertEqual(WebAreaScan.children(visible: [], all: [1], webProcess: false), [])
        XCTAssertEqual(WebAreaScan.children(visible: [1], all: [1, 2], webProcess: true), [1])
    }

    func testFailedSetWithChangedReadbackRestoredOnEngineClose() async throws {
        let writer = FakeWriter("com.google.Chrome")
        writer.state.withLock { $0.failAfterMutation = true }
        let backend = writer.backend()
        let engine = CUAEngine(backend: backend) { _ in false }
        _ = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(writer.writes, enabled)
        XCTAssertEqual(writer.state.withLock { $0.values["AXEnhancedUserInterface"] }, true)
        await engine.close()
        XCTAssertEqual(writer.writes, enabled + restored)
        XCTAssertTrue(writer.state.withLock { $0.values.values.allSatisfy { !$0 } })
    }

    func testEmptyWebAreaWaitsForChildrenAndManualCanSuffice() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .milliseconds(20)) { app, _ in
            let manual = writer.state.withLock { state in
                state.walks += 1
                if state.walks <= 2 { XCTAssertTrue(state.log.isEmpty) }
                return state.values["AXManualAccessibility"] == true
            }
            var rows = [UIElementInfo(index: 0, role: "AXWebArea")]
            if manual { rows.append(.init(index: 1, role: "AXLink", depth: 1)) }
            return AppState(app: app, windowTitle: nil, stateVersion: 1, elements: rows)
        }
        let result = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(result.elements.last?.role, "AXLink")
        XCTAssertEqual(writer.writes, ["AXManualAccessibility=true"])
        await backend.close()
        XCTAssertEqual(writer.writes, ["AXManualAccessibility=true", "AXManualAccessibility=false"])
    }

    func testLateEnhancedChangeRestoredEvenWhenManualAloneExposedPage() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .zero) { app, _ in
            let ready = writer.state.withLock { $0.values["AXManualAccessibility"] == true }
            let rows: [UIElementInfo] = ready ? [.init(index: 0, role: "AXWebArea"),
                                                 .init(index: 1, role: "AXButton", depth: 1)] : []
            return AppState(app: app, windowTitle: nil, stateVersion: 1, elements: rows)
        }
        _ = try await backend.read(app, maxElements: 10)
        // Chromium may publish a side effect after the original setter returned.
        writer.state.withLock { $0.values["AXEnhancedUserInterface"] = true }
        await backend.close()
        XCTAssertEqual(writer.writes, ["AXManualAccessibility=true"] + restored)
    }

    func testBrowserWaitsForWebAreaEvenWhenToolbarIsPopulated() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = LiveAXBackend(attributeWriter: writer) { app, _ in
            let walk = writer.state.withLock { $0.walks += 1; return $0.walks }
            var rows = (0..<4).map { UIElementInfo(index: $0, role: "AXButton") }
            if walk >= 2 {
                rows.append(.init(index: 4, role: "AXWebArea"))
                rows.append(.init(index: 5, role: "AXLink", depth: 1))
            }
            return AppState(app: app, windowTitle: "Tab", stateVersion: 1, elements: rows)
        }
        let result = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(result.elements.last?.role, "AXLink")
        XCTAssertTrue(writer.log.isEmpty)
        _ = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(writer.state.withLock { $0.walks }, 3)
        await backend.close()
        XCTAssertTrue(writer.log.isEmpty)
    }

    func testBrowserMissingWebAreaFallsBackOnceAndReturnsFreshTree() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .milliseconds(30)) { app, _ in
            let ready = writer.state.withLock { $0.walks += 1; return $0.values["AXEnhancedUserInterface"] == true }
            return AppState(app: app, windowTitle: "Tab", stateVersion: 1,
                            elements: ready ? [.init(index: 0, role: "AXWebArea"), .init(index: 1, role: "AXLink", depth: 1)]
                                            : [.init(index: 0, role: "AXButton")])
        }
        let result = try await backend.read(app, maxElements: 2)
        XCTAssertEqual(result.elements.first?.role, "AXWebArea")
        XCTAssertGreaterThanOrEqual(writer.state.withLock { $0.walks }, 3)
        _ = try await backend.read(app, maxElements: 2)
        XCTAssertEqual(writer.writes, enabled)
        await backend.close()
        XCTAssertEqual(writer.writes, enabled + restored)
    }

    func testEnhancedWaitsForDelayedWebAreaOnBrowserAndElectron() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework"),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        for writer in [FakeWriter("com.google.Chrome"), FakeWriter("test.desktop", url: url)] {
            let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .milliseconds(55)) { app, _ in
                let ready = writer.state.withLock { state in
                    guard state.values["AXEnhancedUserInterface"] == true else { return false }
                    state.walks += 1
                    return state.walks > 1
                }
                return AppState(app: app, windowTitle: nil, stateVersion: 1,
                                elements: ready ? [.init(index: 0, role: "AXWebArea"), .init(index: 1, role: "AXLink", depth: 1)]
                                            : [.init(index: 0, role: "AXButton")])
            }
            let state = try await backend.read(app, maxElements: 2)
            XCTAssertEqual(state.elements.first?.role, "AXWebArea")
            XCTAssertEqual(writer.state.withLock { $0.walks }, 2)
            XCTAssertEqual(writer.writes, enabled)
            await backend.close()
            XCTAssertEqual(writer.writes, enabled + restored)
        }
    }

    func testWebAreaDepthFirstSearchAndBudget() {
        let tree = [0: [1, 4], 1: [2], 2: [0, 3], 3: [5]]
        var visited = [Int]()
        let result = WebAreaScan.search(from: 0, until: .now + .seconds(1)) { node, timeout in
            XCTAssertGreaterThan(timeout, 0)
            XCTAssertLessThanOrEqual(timeout, 0.05)
            visited.append(node)
            return (node == 3, tree[node] ?? [])
        }
        XCTAssertEqual(result, true)
        XCTAssertEqual(visited, [0, 1, 2, 3])
        XCTAssertEqual(WebAreaScan.search(from: 0, until: .now + .seconds(1)) { _, _ in (true, []) }, false)
        XCTAssertEqual(WebAreaScan.search(from: 0, until: .now + .seconds(1)) { node, _ in
            (false, tree[node] ?? [])
        }, false)
        XCTAssertNil(WebAreaScan.search(from: 0, until: .now + .seconds(1), limit: 3) { node, _ in
            (node == 3, tree[node] ?? [])
        })
        XCTAssertNil(WebAreaScan.search(from: 0, until: .now) { _, _ in
            XCTFail("Expired scan must make no calls")
            return nil
        })
    }

    func testBrowserIncompleteWindowDoesNotEscalate() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .zero) { app, _ in
            AppState(app: app, windowTitle: "Tab", stateVersion: 1, elements: [], truncated: true)
        }
        _ = try await backend.read(app, maxElements: 300)
        await backend.close()
        XCTAssertTrue(writer.log.isEmpty)
    }

    func testFallbackDoesNotOwnEnhancedUIThatWasAlreadyEnabled() async throws {
        let writer = FakeWriter("com.google.Chrome")
        writer.state.withLock { $0.values["AXEnhancedUserInterface"] = true }
        let backend = writer.backend()
        _ = try await backend.read(app, maxElements: 300)
        await backend.close()
        XCTAssertEqual(writer.writes, ["AXManualAccessibility=true", "AXManualAccessibility=false"])
        XCTAssertEqual(writer.state.withLock { $0.values["AXEnhancedUserInterface"] }, true)
    }

    func testElectronShellWarmsUpOnceAndEngineCloseRestores() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".app")
        let framework = url.appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
        try FileManager.default.createDirectory(at: framework, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = FakeWriter("test.desktop", url: url)
        let backend = writer.backend(warmup: true)
        let engine = CUAEngine(backend: backend) { _ in false }
        let result = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(result.elements.count, 3)
        XCTAssertEqual(writer.state.withLock { $0.walks }, 4)
        _ = try await backend.read(app, maxElements: 300)
        // Electron already exposed a web area. Do not disturb window positioning.
        XCTAssertTrue(writer.log.isEmpty)
        await engine.close()
        XCTAssertTrue(writer.log.isEmpty)
    }

    func testNativeProcessIgnoresClaimedBrowserID() async throws {
        let writer = FakeWriter("com.apple.TextEdit")
        let backend = writer.backend()
        _ = try await backend.read(app, maxElements: 300)
        await backend.close()
        XCTAssertEqual(writer.log, [])
    }

    func testBrowserAllowlistPreservesExistingTrue() async throws {
        for id in ["com.google.Chrome", "com.microsoft.edgemac", "com.brave.Browser",
                   "company.thebrowser.Browser", "org.chromium.Chromium"] {
            let writer = FakeWriter(id, alreadyEnabled: true)
            let backend = writer.backend()
            _ = try await backend.read(app, maxElements: 300)
            await backend.close()
            XCTAssertEqual(writer.writes, ["AXEnhancedUserInterface=true", "AXEnhancedUserInterface=false"], id)
            XCTAssertEqual(writer.state.withLock { $0.values["AXManualAccessibility"] }, true)
        }
    }

    func testIdleRestoresAndNextReadReacquires() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = writer.backend(idle: .milliseconds(80))
        _ = try await backend.read(app, maxElements: 300)
        try await Task.sleep(for: .milliseconds(50))
        _ = try await backend.read(app, maxElements: 300)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(writer.writes, enabled)
        let deadline = ContinuousClock.now + .seconds(1)
        while writer.writes.count < 4 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(writer.writes, enabled + restored)
        _ = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(writer.writes, enabled + restored + enabled)
        await backend.close()
    }

    func testPIDReuseNeverRestoresIntoNewProcess() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = writer.backend()
        _ = try await backend.read(app, maxElements: 300)
        writer.state.withLock {
            $0.identity = .init(bundleID: "com.google.Chrome", bundleURL: nil, launchedAt: .now)
        }
        await backend.close()
        XCTAssertEqual(writer.writes, enabled)
    }
}
