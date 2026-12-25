import XCTest
@testable import CUA

final class SystemKeysTests: XCTestCase {
    func testCombosNormalize() throws {
        XCTAssertEqual(try SystemKeys.canonical("⌘Space"), "cmd+space")
        XCTAssertEqual(try SystemKeys.canonical("control+up"), "ctrl+up")
        XCTAssertEqual(try SystemKeys.canonical("shift+cmd+5"), "cmd+shift+5")
        XCTAssertThrowsError(try SystemKeys.canonical("cmd+volumeup"))
    }

    /// Regression: "ctrl+cmd+q" canonicalizes to "cmd+ctrl+q"; the forbidden list must match every spelling.
    func testLockLogoutAndForceQuitAreForbiddenInAnySpelling() {
        for k in ["ctrl+cmd+q", "cmd+ctrl+q", "⌃⌘Q", "control+command+q", "cmd+shift+q", "shift+cmd+q",
                  "cmd+option+shift+q", "option+cmd+esc", "cmd+alt+escape"] {
            XCTAssertTrue(SystemKeys.isForbidden(k), k)
            XCTAssertThrowsError(try SystemKeys.press(k), k)   // refused before any event is created
        }
        XCTAssertFalse(SystemKeys.isForbidden("cmd+space"))
        XCTAssertFalse(SystemKeys.isForbidden("cmd+q"))
    }
}
