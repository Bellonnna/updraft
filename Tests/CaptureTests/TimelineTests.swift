import XCTest
import UpdraftCore
@testable import Capture

@MainActor
private final class FakeWorkspace: WorkspaceReading {
    var bundle: String? = "secret"
    var requested: [pid_t] = []
    var change: (@MainActor () -> Void)?
    var pause: (@MainActor () -> Void)?
    func frontmost() -> (pid: pid_t, bundleID: String?)? { (bundle == "secret" ? 7 : 8, bundle) }
    func title(pid: pid_t) -> String? { requested.append(pid); return "Draft" }
    func clipboardTypes() -> [String] { ["public.png"] }
    func observe(change: @escaping @MainActor () -> Void, pause: @escaping @MainActor () -> Void) {
        self.change = change
        self.pause = pause
    }
    func stop() { change = nil; pause = nil }
}

@MainActor
final class TimelineTests: XCTestCase {
    func testDeniedTitleIsNeverRead() async {
        let source = FakeWorkspace()
        let monitor = TimelineMonitor(workspace: source)
        var events: [TimelineEvent] = []
        var paused = false
        monitor.start(excluding: ["secret"], event: { events.append($0) }, pause: { paused = true })
        source.change?()
        XCTAssertTrue(source.requested.isEmpty)
        XCTAssertEqual(events.map(\.detail), ["secret", "[已隐藏]", "public.png"])
        source.bundle = "editor"
        source.change?()
        XCTAssertEqual(source.requested, [8])
        XCTAssertEqual(events.last?.detail, "Draft")
        source.pause?()
        XCTAssertTrue(paused)
        monitor.stop()
        XCTAssertNil(source.change)
    }
}
