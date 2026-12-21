import XCTest
import Synchronization
@testable import CUA

private final class FakeWriter: AXAttributeWriter {
    struct State {
        var identity: AXProcessIdentity
        var values: [String: Bool]
        var log = [String]()
        var walks = 0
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

    func write(_ attribute: String, value: Bool, pid: pid_t) {
        state.withLock {
            $0.log.append("\(attribute)=\(value)")
            $0.values[attribute] = value
        }
    }

    var log: [String] { state.withLock { $0.log } }

    func backend(idle: Duration = .seconds(60), warmup: Bool = false) -> LiveAXBackend {
        LiveAXBackend(attributeWriter: self, idleTimeout: idle, warmupTimeout: warmup ? .milliseconds(600) : .zero) { app, _ in
            let count = self.state.withLock {
                $0.walks += 1
                return warmup ? min(3, $0.walks - 1) : 3
            }
            return AppState(app: app, windowTitle: nil, stateVersion: 1, elements: (0..<count).map {
                .init(index: $0, role: warmup && $0 == 2 ? "AXWebArea" : "AXButton")
            })
        }
    }
}

@MainActor
final class EnablementTests: XCTestCase {
    private let app = AppSummary(pid: 42, bundleID: "com.google.Chrome", name: "Example")
    private let manual = ["read AXManualAccessibility", "AXManualAccessibility=true"]
    private var enabled: [String] { manual + ["read AXEnhancedUserInterface", "AXEnhancedUserInterface=true"] }
    private let restored = ["AXEnhancedUserInterface=false", "AXManualAccessibility=false"]

    func testBrowserWaitsForWebAreaEvenWhenToolbarIsPopulated() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = LiveAXBackend(attributeWriter: writer) { app, _ in
            let walk = writer.state.withLock { $0.walks += 1; return $0.walks }
            var rows = (0..<4).map { UIElementInfo(index: $0, role: "AXButton") }
            if walk == 2 { rows.append(.init(index: 4, role: "AXWebArea")) }
            return AppState(app: app, windowTitle: "Tab", stateVersion: 1, elements: rows)
        }
        let result = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(result.elements.last?.role, "AXWebArea")
        XCTAssertEqual(writer.log, manual)
        _ = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(writer.state.withLock { $0.walks }, 3)
        await backend.close()
        XCTAssertEqual(writer.log, manual + ["AXManualAccessibility=false"])
    }

    func testBrowserMissingWebAreaFallsBackOnceAndReturnsFreshTree() async throws {
        let writer = FakeWriter("com.google.Chrome")
        let backend = LiveAXBackend(attributeWriter: writer, warmupTimeout: .milliseconds(30)) { app, _ in
            let ready = writer.state.withLock { $0.walks += 1; return $0.values["AXEnhancedUserInterface"] == true }
            return AppState(app: app, windowTitle: "Tab", stateVersion: 1,
                            elements: [.init(index: 0, role: ready ? "AXWebArea" : "AXButton")])
        }
        let result = try await backend.read(app, maxElements: 1)
        XCTAssertEqual(result.elements.first?.role, "AXWebArea")
        XCTAssertGreaterThanOrEqual(writer.state.withLock { $0.walks }, 3)
        _ = try await backend.read(app, maxElements: 1)
        XCTAssertEqual(writer.log, enabled)
        await backend.close()
        XCTAssertEqual(writer.log, enabled + restored)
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
                                elements: [.init(index: 0, role: ready ? "AXWebArea" : "AXButton")])
            }
            let state = try await backend.read(app, maxElements: 1)
            XCTAssertEqual(state.elements.first?.role, "AXWebArea")
            XCTAssertEqual(writer.state.withLock { $0.walks }, 2)
            XCTAssertEqual(writer.log, enabled)
            await backend.close()
            XCTAssertEqual(writer.log, enabled + restored)
        }
    }

    func testWebAreaDepthFirstSearchAndBudget() {
        let tree = [0: [1, 4], 1: [2], 2: [0, 3]]
        var visited = [Int]()
        let result = WebAreaScan.search(from: 0, until: .now + .seconds(1)) { node, timeout in
            XCTAssertGreaterThan(timeout, 0)
            XCTAssertLessThanOrEqual(timeout, 0.05)
            visited.append(node)
            return (node == 3, tree[node] ?? [])
        }
        XCTAssertEqual(result, true)
        XCTAssertEqual(visited, [0, 1, 2, 3])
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
        XCTAssertEqual(writer.log, manual + ["AXManualAccessibility=false"])
    }

    func testFallbackDoesNotOwnEnhancedUIThatWasAlreadyEnabled() async throws {
        let writer = FakeWriter("com.google.Chrome")
        writer.state.withLock { $0.values["AXEnhancedUserInterface"] = true }
        let backend = writer.backend()
        _ = try await backend.read(app, maxElements: 300)
        await backend.close()
        XCTAssertEqual(writer.log, manual + ["read AXEnhancedUserInterface", "AXManualAccessibility=false"])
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
        let electronEnabled = ["read AXManualAccessibility", "AXManualAccessibility=true"]
        XCTAssertEqual(writer.log, electronEnabled)
        await engine.close()
        XCTAssertEqual(writer.log, electronEnabled + ["AXManualAccessibility=false"])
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
            XCTAssertEqual(writer.log, ["read AXManualAccessibility", "read AXEnhancedUserInterface",
                                        "AXEnhancedUserInterface=true", "AXEnhancedUserInterface=false"], id)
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
        XCTAssertEqual(writer.log, enabled)
        let deadline = ContinuousClock.now + .seconds(1)
        while writer.log.count < 6 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(writer.log, enabled + restored)
        _ = try await backend.read(app, maxElements: 300)
        XCTAssertEqual(writer.log, enabled + restored + enabled)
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
        XCTAssertEqual(writer.log, enabled)
    }
}
