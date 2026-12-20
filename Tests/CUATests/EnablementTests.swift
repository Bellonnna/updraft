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
        LiveAXBackend(attributeWriter: self, idleTimeout: idle) { app, _ in
            let count = self.state.withLock {
                $0.walks += 1
                return warmup ? min(3, $0.walks - 1) : 3
            }
            return AppState(app: app, windowTitle: nil, stateVersion: 1,
                            elements: (0..<count).map { .init(index: $0, role: "AXButton") })
        }
    }
}

@MainActor
final class EnablementTests: XCTestCase {
    private let app = AppSummary(pid: 42, bundleID: "com.google.Chrome", name: "Example")
    private let enabled = ["read AXManualAccessibility", "read AXEnhancedUserInterface",
                           "AXManualAccessibility=true", "AXEnhancedUserInterface=true"]
    private let restored = ["AXEnhancedUserInterface=false", "AXManualAccessibility=false"]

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
        // Electron: only AXManualAccessibility (AXEnhancedUserInterface breaks window positioning there).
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
